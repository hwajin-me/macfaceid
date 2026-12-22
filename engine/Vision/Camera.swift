import AVFoundation
import Accelerate
import CoreVideo
import Foundation

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let condition = NSCondition()
    // Only the newest camera buffer is kept; it is converted when a reader takes it, so the
    // capture queue does no pixel work for frames nobody reads.
    private var latest: CVPixelBuffer?
    private var closed = false
    private var delivered: TimeInterval = 0
    private let queue = DispatchQueue(label: "faceid.camera")
    let device: AVCaptureDevice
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
    /// The configured but stopped session of the last scan: looking up the device and building a
    /// session costs about 0.2 s. It holds no frame, and the camera and its light are off.
    private static let idleLock = NSLock()
    private static var idle: (key: String, camera: Camera)?
    /// A camera for one scan: the idle one when it is the same choice and still there.
    static func open(index: Int?, uniqueID: String?, privileged: Bool) throws -> Camera {
        let key = "\(privileged) \(index ?? -1) \(uniqueID ?? "")"
        let kept = idleLock.withLock { () -> Camera? in
            defer { idle = nil }
            guard let idle, idle.key == key, idle.camera.device.isConnected, !idle.camera.device.isSuspended
            else { return nil }
            return idle.camera
        }
        if let kept {
            kept.condition.withLock { (kept.latest, kept.closed) = (nil, false) }
            return kept
        }
        let camera = try Camera(index: index, uniqueID: uniqueID, privileged: privileged)
        // Without a fixed choice, another camera may be the right one next time.
        if uniqueID != nil || camera.device.deviceType == .builtInWideAngleCamera { camera.key = key }
        return camera
    }
    private var key: String?
    /// Stops the camera and keeps its session for the next scan, if it worked in this one: a
    /// session that failed or stopped delivering is built anew.
    func park() {
        let last = condition.withLock { delivered }
        let healthy = session.isRunning && ProcessInfo.processInfo.systemUptime - last < 0.5
        stop()
        condition.withLock { (latest, delivered) = (nil, 0) }
        if healthy, let key { Self.idleLock.withLock { Self.idle = (key, self) } }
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
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let input = try AVCaptureDeviceInput(device: d)
        guard session.canAddInput(input) else { throw CoreError.invalid("camera input") }
        session.addInput(input)
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        } else {
            let formats = d.formats.sorted {
                let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                return abs(Int(a.width) - 640) + abs(Int(a.height) - 480) < abs(Int(b.width) - 640)
                    + abs(Int(b.height) - 480)
            }
            if let f = formats.first {
                try d.lockForConfiguration()
                d.activeFormat = f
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
    func start() {
        let began = ProcessInfo.processInfo.systemUptime
        session.startRunning()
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
                format: "camera: %@ %dx%d %.0f fps %@ -> BGRA 640x480 (4:3 crop)%@ (start %.2fs)", d.localizedName,
                dimensions.width, dimensions.height, rate, fourCC, isVirtual ? " virtual" : "", took))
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
    func read(timeout: TimeInterval = 2) -> BGRImage? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        while latest == nil && !closed {
            if !condition.wait(until: deadline) {
                condition.unlock()
                return nil
            }
        }
        let buffer = latest
        latest = nil
        condition.unlock()
        return buffer.flatMap(Self.frame)  // converted outside the lock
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
        if !closed { (latest, delivered) = (buffer, ProcessInfo.processInfo.systemUptime) }
        condition.signal()
        condition.unlock()
    }
}
