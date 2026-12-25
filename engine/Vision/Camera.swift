import AVFoundation
import Accelerate
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.ps

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let condition = NSCondition()
    // Only the newest camera buffer is kept; it is converted when a reader takes it, so the
    // capture queue does no pixel work for frames nobody reads.
    private var latest: CVPixelBuffer?
    private var presentationTime: TimeInterval = .nan
    private var acceptingFrames = true
    private var closed = false
    private var delivered: TimeInterval = 0
    private let queue = DispatchQueue(label: "faceid.camera")
    let device: AVCaptureDevice
    private(set) var reusedRunningSession = false
    /// Started beside another app's stream, in its format: not kept on once the scan is over,
    /// so that standby starts afresh in its own format when the camera is free.
    private var joined = false
    /// The format this session got. Another one later means another app has set the camera up.
    private var started: (Int32, Int32)?
    var isVirtual: Bool {
        if device.transportType == 0x7669_7274 { return true }  // 'virt'
        if device.deviceType == .builtInWideAngleCamera || device.deviceType == .external { return false }
        if device.deviceType == .continuityCamera { return false }
        return true
    }
    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }
    /// Another process is using this device. AVCaptureDevice's own flag does not cover every way
    /// of sharing a Mac camera, so a device streaming while this session is off counts too.
    private var inUseElsewhere: Bool {
        device.isInUseByAnotherApplication || (!session.isRunning && Self.isStreaming(device.uniqueID))
    }
    private static func isStreaming(_ uniqueID: String) -> Bool {
        func address(_ selector: Int) -> CMIOObjectPropertyAddress {
            CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                      mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                      mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        }
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var list = address(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &list, 0, nil, &size) == 0, size > 0 else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(system, &list, 0, nil, size, &used, &ids) == 0 else { return false }
        for id in ids {
            var property = address(kCMIODevicePropertyDeviceUID)
            var uid: Unmanaged<CFString>?
            let width = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard CMIOObjectGetPropertyData(id, &property, 0, nil, width, &used, &uid) == 0,
                  uid?.takeRetainedValue() as String? == uniqueID else { continue }
            property = address(kCMIODevicePropertyDeviceIsRunningSomewhere)
            var running: UInt32 = 0
            return CMIOObjectGetPropertyData(id, &property, 0, nil, 4, &used, &running) == 0 && running != 0
        }
        return false
    }
    /// The last configured session, exclusively owned here between scans.
    private static let idleLock = NSLock()
    private static var idle: (key: String, camera: Camera)?
    private static var powerMonitor: DispatchSourceTimer?
    private static let filters: [CameraStandby.Filter] = {
        guard let raw = ProcessInfo.processInfo.environment["FACEID_CAMERA_STANDBY"],
              let data = Data(base64Encoded: raw) else { return [] }
        return (try? JSONDecoder().decode([CameraStandby.Filter].self, from: data)) ?? []
    }()

    private var shouldStayOn: Bool {
        guard !Self.filters.isEmpty, !isVirtual, device.deviceType != .continuityCamera,
              !device.modelID.contains("iPhone"), !device.modelID.contains("iPad") else { return false }
        var external: Bool?
        var charging = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let power = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() {
            if power as String == kIOPSACPowerValue { external = true }
            if power as String == kIOPSBatteryPowerValue { external = false }
            if external == true, Self.filters.contains(where: { $0.power == .charging }),
               let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
                charging = sources.contains { source in
                    guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                          details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { return false }
                    return details[kIOPSIsChargingKey] as? Bool == true
                }
            }
        }
        return Self.filters.contains {
            $0.matches(builtIn: device.deviceType == .builtInWideAngleCamera, id: device.uniqueID,
                       label: device.localizedName, external: external, charging: charging)
        }
    }

    /// A camera for one scan: the idle one when it is the same choice and still there.
    static func open(index: Int?, uniqueID: String?, privileged: Bool) throws -> Camera {
        // The keeper may be starting this very camera: waiting takes no longer than starting it here.
        try starting.withLock {
            let camera = try take(index: index, uniqueID: uniqueID, privileged: privileged)
            idleLock.withLock { scanning.add(camera) }
            return camera
        }
    }
    /// The same device this choice would open, so a test, a dialog and sudo share the warm one.
    private func suits(index: Int?, uniqueID: String?, privileged: Bool) -> Bool {
        if let uniqueID { return device.uniqueID == uniqueID && !(privileged && isVirtual) }
        return (privileged || index == nil) && device.deviceType == .builtInWideAngleCamera
    }
    private static let starting = NSLock()
    /// Handed to a scan and not given back yet, started or not. Under `idleLock`.
    private static let scanning = NSHashTable<Camera>.weakObjects()
    private static var keeper: DispatchSourceTimer?
    /// Keeps the camera on from now, when the settings say so. `choice`: the camera privileged scans use.
    static func keepOn(choice: @escaping () -> String?) {
        guard keeper == nil, filters.contains(where: { $0.resident == true }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "faceid.camera.keeper", qos: .utility))
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(200))
        var retry: TimeInterval = 0
        timer.setEventHandler {
            guard ProcessInfo.processInfo.systemUptime >= retry else { return }
            // A camera that does not start, or stops again, is left alone for a while: its light must not blink.
            retry = ProcessInfo.processInfo.systemUptime + resume(choice)
        }
        keeper = timer
        timer.resume()
    }
    /// Seconds to leave it alone.
    private static func resume(_ choice: () -> String?) -> TimeInterval {
        starting.withLock {
            let busy = idleLock.withLock { !scanning.allObjects.isEmpty || idle?.camera.session.isRunning == true }
            // Never the one to ask for permission.
            guard !busy, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return 0 }
            guard let camera = (try? take(index: nil, uniqueID: choice(), privileged: true))
                ?? (try? take(index: Config.cameraIndex, uniqueID: ProcessInfo.processInfo.environment["FACEID_CAMERA_ID"], privileged: false))
            else { return 15 }
            // Not a fixed choice: it could not be kept.
            guard let key = camera.key else { return 15 }
            // A closed lid: asked again later, not rebuilt at every tick.
            guard !camera.device.isSuspended else {
                idleLock.withLock { idle = (key, camera) }
                return 15
            }
            guard camera.shouldStayOn, !camera.inUseElsewhere else {
                // Configured, but off, until it is free.
                idleLock.withLock { idle = (key, camera) }
                return 0
            }
            guard camera.start(), camera.waitForFrame(timeout: 3) else {
                camera.stop()
                Log.log("camera: could not be kept on")
                return 15
            }
            camera.park()
            return 5
        }
    }
    private static func take(index: Int?, uniqueID: String?, privileged: Bool) throws -> Camera {
        let key = "\(privileged) \(index ?? -1) \(uniqueID ?? "")"
        let kept = idleLock.withLock { () -> Camera? in
            guard let idle, idle.key == key || idle.camera.suits(index: index, uniqueID: uniqueID, privileged: privileged),
                  idle.camera.device.isConnected,
                  !idle.camera.device.isSuspended else { return nil }
            Self.idle = nil
            powerMonitor?.cancel()
            powerMonitor = nil
            return idle.camera
        }
        if let kept {
            if kept.session.isRunning && (!kept.shouldStayOn || !kept.recentlyDelivered) { kept.stop() }
            kept.reusedRunningSession = kept.session.isRunning
            kept.condition.withLock { (kept.latest, kept.closed, kept.acceptingFrames) = (nil, false, true) }
            return kept
        }
        // Keep the parked backup if the requested primary cannot be configured.
        let camera = try Camera(index: index, uniqueID: uniqueID, privileged: privileged)
        let replaced = idleLock.withLock { () -> Camera? in
            defer { idle = nil }
            powerMonitor?.cancel()
            powerMonitor = nil
            return idle?.camera
        }
        if let replaced, replaced.session.isRunning { replaced.stop() }
        // Without a fixed choice, another camera may be the right one next time.
        if uniqueID != nil || camera.device.deviceType == .builtInWideAngleCamera { camera.key = key }
        return camera
    }
    private var key: String?
    private var dimensionsNow: (Int32, Int32) {
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        return (size.width, size.height)
    }
    private var reconfigured: Bool { started.map { $0 != dimensionsNow } ?? false }
    private var recentlyDelivered: Bool {
        let last = condition.withLock { delivered }
        return ProcessInfo.processInfo.systemUptime - last < 0.5
    }
    /// Keeps a healthy configured session. Only a matching rule can keep the last used device running.
    func park() {
        defer { Self.idleLock.withLock { Self.scanning.remove(self) } }
        let healthy = session.isRunning && recentlyDelivered
        guard healthy, let key else { stop(); return }
        let keepRunning = shouldStayOn && !joined && !device.isInUseByAnotherApplication
        if !keepRunning { stop() }
        condition.withLock { (latest, acceptingFrames) = (nil, false) }
        Self.idleLock.withLock {
            Self.idle = (key, self)
            guard keepRunning else { return }
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // Yield a parked session to other apps, even if AVFoundation still
                // reports it running after delivery has stalled.
                Self.idleLock.withLock {
                    guard Self.idle?.camera === self, Self.powerMonitor != nil else { return }
                    guard !self.shouldStayOn || !self.device.isConnected || self.device.isSuspended
                        || self.device.isInUseByAnotherApplication || !self.recentlyDelivered
                        || self.reconfigured else { return }
                    // Finish stopping before a new scan can reopen this device.
                    self.stop()
                    Self.idle = nil
                    Self.powerMonitor?.cancel()
                    Self.powerMonitor = nil
                }
            }
            Self.powerMonitor = timer
            timer.resume()
        }
    }
    init(index: Int? = Config.cameraIndex, uniqueID: String? = nil, privileged: Bool = false) throws {
        let all = Self.devices
        let selected: AVCaptureDevice?
        if let id = uniqueID {
            selected = all.first { $0.uniqueID == id }
        } else if privileged {
            // Sudo, lock screen and admin prompts: the built-in camera, or the camera the user chose
            // and sealed (uniqueID above). An unsealed external device (capture dongle, software
            // camera) never feeds a privileged check.
            selected = all.first { $0.deviceType == .builtInWideAngleCamera }
        } else if let i = index {
            selected = all.indices.contains(i) ? all[i] : nil
        } else {
            selected =
                all.first { $0.deviceType == .builtInWideAngleCamera } ?? all.first {
                    $0.deviceType != .continuityCamera
                } ?? all.first
        }
        guard let d = selected else { throw CoreError.invalid("camera unavailable") }
        device = d
        super.init()
        if privileged && isVirtual { throw CoreError.invalid("virtual camera") }
        // Another app's picture is shared as it is: holding the device keeps its format.
        let held = inUseElsewhere && (try? d.lockForConfiguration()) != nil
        defer { if held { d.unlockForConfiguration() } }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let input = try AVCaptureDeviceInput(device: d)
        guard session.canAddInput(input) else { throw CoreError.invalid("camera input") }
        session.addInput(input)
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        } else if !inUseElsewhere {
            // Changing the hardware format can disrupt another application's stream.
            let format = d.formats.min {
                let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                return abs(Int(a.width) - 640) + abs(Int(a.height) - 480) < abs(Int(b.width) - 640)
                    + abs(Int(b.height) - 480)
            }
            if let f = format {
                try d.lockForConfiguration()
                if !inUseElsewhere { d.activeFormat = f }
                d.unlockForConfiguration()
            }
        }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CoreError.invalid("camera output") }
        session.addOutput(output)
    }
    @discardableResult func start() -> Bool {
        guard !session.isRunning else { return true }
        let began = ProcessInfo.processInfo.systemUptime
        // The preset would change the format under an app already streaming; a held device keeps it.
        joined = inUseElsewhere
        let held = joined && (try? device.lockForConfiguration()) != nil
        if joined && !held { Log.log("camera: shared, but its format could not be held") }
        session.startRunning()
        if held { device.unlockForConfiguration() }
        started = dimensionsNow
        let took = ProcessInfo.processInfo.systemUptime - began
        // After commitConfiguration: the preset has picked the real device format by now.
        let d = device
        let dimensions = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        let rate = d.activeVideoMinFrameDuration.seconds > 0 ? 1 / d.activeVideoMinFrameDuration.seconds : 0
        let subtype = CMFormatDescriptionGetMediaSubType(d.activeFormat.formatDescription)
        let fourCC =
            String(bytes: [24, 16, 8, 0].map { UInt8((subtype >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
        Log.log(
            String(
                format: "camera: %dx%d %.0f fps %@ -> BGRA 640x480 (4:3 crop)%@ (start %.2fs)",
                dimensions.width, dimensions.height, rate, fourCC, isVirtual ? " virtual" : "", took))
        return session.isRunning
    }
    func stop() {
        session.stopRunning()
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
        queue.sync {}   // the last callback is over before anyone reopens this camera
    }
    deinit { session.stopRunning() }
    /// Checks that a started capture is delivering before committing to it. Leaves the
    /// first buffer available to the regular reader and does no pixel conversion.
    func waitForFrame(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while latest == nil && !closed {
            if !condition.wait(until: deadline) { return false }
        }
        return latest != nil && !closed
    }
    func read(timeout: TimeInterval = 2) -> BGRImage? { readTimed(timeout: timeout)?.0 }
    func readTimed(timeout: TimeInterval) -> (BGRImage, TimeInterval, TimeInterval)? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        while latest == nil && !closed {
            if !condition.wait(until: deadline) {
                condition.unlock()
                return nil
            }
        }
        let buffer = latest
        let arrived = delivered, timestamp = presentationTime
        latest = nil
        condition.unlock()
        guard let frame = buffer.flatMap(Self.frame) else { return nil }
        return (frame, arrived, timestamp)
    }
    /// Centre 4:3 crop, scale to 640x480 and BGRA to BGR with vImage; other formats take the
    /// portable path in BGRImage.
    static func frame(_ buffer: CVPixelBuffer) -> BGRImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            return (try? BGRImage(pixelBuffer: buffer))?.croppedTo4x3().resized(width: 640, height: 480)
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let cropWidth = min(width, height * 4 / 3)
        let cropHeight = min(height, width * 3 / 4)
        guard cropWidth > 0, cropHeight > 0 else { return nil }
        let x0 = (width - cropWidth) / 2
        let y0 = (height - cropHeight) / 2
        var source = vImage_Buffer(
            data: base.advanced(by: y0 * rowBytes + x0 * 4), height: vImagePixelCount(cropHeight),
            width: vImagePixelCount(cropWidth), rowBytes: rowBytes)
        // vImage writes every byte, so skip the zero fill; the scale buffer only when scaling.
        let needsScale = cropWidth != 640 || cropHeight != 480
        var scaled = [UInt8](unsafeUninitializedCapacity: needsScale ? 640 * 480 * 4 : 0) { _, count in
            count = needsScale ? 640 * 480 * 4 : 0
        }
        var out = [UInt8](unsafeUninitializedCapacity: 640 * 480 * 3) { _, count in count = 640 * 480 * 3 }
        let ok: Bool = scaled.withUnsafeMutableBytes { scaledBytes in
            out.withUnsafeMutableBytes { outBytes in
                var bgra = source
                var target = vImage_Buffer(
                    data: scaledBytes.baseAddress, height: 480, width: 640, rowBytes: 640 * 4)
                if needsScale {
                    guard
                        vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageNoFlags))
                            == kvImageNoError
                    else { return false }
                    bgra = target
                }
                var bgr = vImage_Buffer(
                    data: outBytes.baseAddress, height: 480, width: 640, rowBytes: 640 * 3)
                // BGRA to BGR keeps the byte order and drops alpha.
                return vImageConvert_RGBA8888toRGB888(&bgra, &bgr, vImage_Flags(kvImageNoFlags))
                    == kvImageNoError
            }
        }
        return ok ? BGRImage(width: 640, height: 480, pixels: out) : nil
    }
    func warmUp(fixed: Bool = false) {
        var previous: Double?
        for _ in 0..<max(0, Config.cameraWarmupFrames) {
            guard let image = read() else { break }
            let mean = image.pixels.reduce(0.0) { $0 + Double($1) } / Double(image.pixels.count)
            if !fixed, let p = previous, abs(p - mean) < Config.warmupStableDelta { break }
            previous = mean
        }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        condition.lock()
        // A frame still on its way when the camera stopped belongs to no scan.
        if !closed {
            delivered = ProcessInfo.processInfo.systemUptime
            if acceptingFrames {
                latest = buffer
                presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                condition.signal()
            }
        }
        condition.unlock()
    }
}
