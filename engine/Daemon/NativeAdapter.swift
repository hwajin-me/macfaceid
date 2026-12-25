import CoreGraphics
import Darwin
import Foundation
import IOKit
import Security

final class NativeDaemonCapture: DaemonCapture {
    private(set) var camera: Camera
    let engine: FaceEngine
    let policy: DaemonPolicy
    let privileged: Bool
    private var previous: FrameSignature?
    private var closed = false
    private var settled: (BGRImage, Float, TimeInterval, TimeInterval)?
    private var spoofFrame = 0
    private var previousScene: (thumbnail: Spoof.Thumbnail, face: CGRect)?
    init(policy: DaemonPolicy, privileged: Bool) throws {
        self.policy = policy
        self.privileged = privileged
        engine = try SharedFaceEngine.get(privileged: privileged)
        let index = privileged ? nil : Config.cameraIndex
        func startCamera(index: Int?, id: String?, checksDelivery: Bool) throws -> Camera {
            let candidate = try Camera.open(index: index, uniqueID: id, privileged: privileged)
            guard candidate.start(), !checksDelivery || candidate.waitForFrame(timeout: 0.25) else {
                candidate.stop()
                throw CoreError.invalid("camera did not deliver")
            }
            return candidate
        }
        do {
            let hasBackup = policy.backupCamera.map { !$0.isEmpty && $0 != policy.camera } ?? false
            camera = try startCamera(index: index, id: policy.camera, checksDelivery: hasBackup)
        } catch {
            guard let backup = policy.backupCamera, !backup.isEmpty, backup != policy.camera else { throw error }
            camera = try startCamera(index: nil, id: backup, checksDelivery: false)
        }
    }
    func switchToBackup() -> Bool {
        guard !closed, let id = policy.backupCamera, !id.isEmpty, id != camera.device.uniqueID,
              let next = try? Camera.open(index: nil, uniqueID: id, privileged: privileged) else { return false }
        guard !next.isVirtual, next.start(), next.waitForFrame(timeout: 0.35) else {
            next.stop()
            return false
        }
        camera.stop()
        camera = next
        previous = nil
        settled = nil
        previousScene = nil
        spoofFrame = 0
        return true
    }
    var requiresWarmup: Bool { !camera.reusedRunningSession }
    func next() throws -> DaemonObservation? { try next(warmingUp: false) }
    func next(warmingUp: Bool) throws -> DaemonObservation? {
        let image: BGRImage, brightness: Float, arrived: TimeInterval, timestamp: TimeInterval
        if !warmingUp, let kept = settled {
            // The frame that ended the warm-up is as good as the next one.
            (image, brightness, arrived, timestamp) = kept
            settled = nil
        } else {
            guard let (next, time, pts) = camera.readTimed(timeout: 0.05) else { return nil }
            // A real sensor never repeats a frame byte for byte: a frozen or replayed still stream
            // is dropped (no observation), so the scan times out instead of matching it.
            let signature = FrameSignature(next)
            defer { previous = signature }
            if let previous, previous == signature { return nil }
            (image, brightness, arrived, timestamp) = (next, signature.mean, time, pts)
        }
        settled = warmingUp ? (image, brightness, arrived, timestamp) : nil
        if warmingUp { return DaemonObservation(score: -1, brightness: brightness) }
        // Keep the original for replay, glare, motion, gaze and parallax checks.
        let input = LowLight.adjust(image, mean: brightness)
        let faces = engine.detect(input, threshold: privileged ? 0.7 : Config.detectConfidence)
        guard let face = FaceEngine.dominantFace(faces) else {
            (spoofFrame, previousScene) = (0, nil)   // the next face starts with a full check
            return DaemonObservation(
                score: -1, brightness: brightness, singleFace: false, anyFace: !faces.isEmpty)
        }
        guard min(face.values[2], face.values[3]) >= (privileged ? 80 : Config.minFaceSize) else {
            return DaemonObservation(score: -1, brightness: brightness, largeEnough: false)
        }
        let vector = engine.feature(input, face: face)
        let bucket = Robustness.lightingBucket(brightness)
        let score =
            vector.count == 128
            ? Robustness.match(vector, enrolled: policy.enrolled, bucket: bucket, adaptive: !privileged) : -1
        // Defer Vision until the daemon needs attention on this exact frame.
        return DaemonObservation(
            score: score, brightness: brightness,
            eyes: { [limits = policy.limits] in
                Facing.eyes(image, face, gaze: limits.gaze, strict: limits.gaze || limits.blink)
            }, vector: vector,
            occluded: Robustness.occlusionReason(face) != nil,
            parallax: Parallax.sample(image, face),
            spoof: spoofReading(image, face),
            learn: { Robustness.learn(vector, enrolled: self.policy.enrolled, bucket: bucket) },
            unlike: { Robustness.discourage(vector, enrolled: self.policy.enrolled) },
            photo: Config.photosEnabled ? { PhotoLog.add(image, face: face.rect, id: $0) } : nil,
            cheekChroma: { LowLight.chroma(image, face: face) }, arrived: arrived, presentationTime: timestamp)
    }
    /// Glare every frame (about 2 ms); rectangles on the first frame of a face, before it can
    /// match, then every third (Vision, about 10 ms).
    private func spoofReading(_ image: BGRImage, _ face: FaceRow) -> SpoofReading {
        spoofFrame += 1
        let box = face.rect
        var reading = SpoofReading(glare: Spoof.glare(image, face: box, eyes: Array(face.landmarks.prefix(2))),
                                   face: box)
        guard spoofFrame % 3 == 1 else { return reading }
        reading.rectangles = Spoof.rectangles(image, face: box)
        // Scene motion since the last check, leaving out where the face was and is now.
        let thumbnail = Spoof.thumbnail(image)
        if let previous = previousScene {
            reading.scene = Spoof.sceneMotion(from: previous.thumbnail, to: thumbnail,
                                              excluding: previous.face.union(box))
        } else {
            reading.scene = .unknown
        }
        previousScene = (thumbnail, box)
        return reading
    }
    /// Once: a second call must not stop a scan that has taken the camera over since.
    func close() {
        guard !closed else { return }
        closed = true
        camera.park()
    }
}

/// Failed scans, counted by MugshotHelper in a file only root writes. A copy in this user's folder
/// stands in while the helper cannot be reached, for example before it is allowed in System Settings.
private final class FailureReporter {
    private let own = LogicStorage.path("failures.json")
    private let shared = FailureRecord.path(getuid())
    /// Events on their way to the helper; whether it has taken every one so far. Under `lock`.
    private let lock = NSCondition()
    private var sending = 0, complete = true
    /// The last scans, and whether the helper has their start; nil until it answers.
    private var starts: [(scan: String, taken: Bool?)] = []
    private let files = DispatchQueue(label: "faceid.failures.file"), calls = DispatchQueue(label: "faceid.failures.helper")
    private var connection: NSXPCConnection?   // on `calls`

    func saved() -> FailureState? {
        let kept = Robustness.boundedRead(own.path, limit: FailureRecord.sizeLimit).flatMap { FailureRecord.decode($0.0) }
        guard let counted = FailureRecord.read(shared) else { return kept }
        guard let kept else { return counted }
        // The helper missed something that this account's engine counted before it was restarted.
        var both = counted.stricter(kept)
        both.open = counted.open ?? kept.open
        lock.withLock { complete = both == counted }
        return both
    }
    /// Asked before a success is answered. A scan that was stopped before its start was on record
    /// cannot have succeeded, so stopping one early gains nothing.
    func onRecord(_ scan: String) -> Bool {
        let limit = Date().addingTimeInterval(6)
        let taken = lock.withLock { () -> Bool in
            func start() -> Bool?? { starts.first { $0.scan == scan }?.taken }
            while start() == .some(nil), lock.wait(until: limit) {}
            return start() == true
        }
        // This account can unregister the helper. Where it has counted before, it has to.
        var info = stat()
        return taken || lstat(shared, &info) != 0
    }
    func current(_ mine: FailureState) -> FailureState {
        let (sending, complete) = lock.withLock { (self.sending, self.complete) }
        // Older than what this engine just did.
        guard sending == 0, let counted = FailureRecord.read(shared) else { return mine }
        return complete ? counted : counted.stricter(mine)
    }
    func record(_ event: FailureEvent, _ scan: String, _ state: FailureState) {
        let write = { [own] in
            guard let data = FailureRecord.encode(state) else { return }
            try? LogicStorage.atomic(data, to: own)
        }
        // Only a failure waits for the disk before the answer.
        if [.faceFailed, .shapeFailed].contains(event) { files.sync(execute: write) } else { files.async(execute: write) }
        let full = lock.withLock { () -> Bool in
            // The helper does not answer: this engine counts alone, and its successes are refused.
            let full = sending >= 32
            if full { complete = false } else { sending += 1 }
            if event == .began { starts = starts.suffix(15) + [(scan, full ? false : nil)] }
            return full
        }
        if full { return }
        let token = UUID().uuidString
        calls.async { [self] in
            // Once more when the connection broke: the helper may just have ended because it was
            // idle. Not after silence: it may still count this one.
            var taken = send(event, scan, token)
            if taken == nil { taken = send(event, scan, token) }
            let done = taken == true
            lock.withLock {
                sending -= 1
                if !done && complete { Log.log("failure count: MugshotHelper not reached") }
                // After a match nothing that was missed counts any more.
                complete = done && (complete || event == .faceMatched)
                if event == .began {
                    if let i = starts.firstIndex(where: { $0.scan == scan }) { starts[i].taken = done }
                    lock.broadcast()
                }
            }
        }
    }
    /// nil when the connection broke.
    private func send(_ event: FailureEvent, _ scan: String, _ token: String) -> Bool? {
        if connection == nil {
            let new = NSXPCConnection(machServiceName: "us.myong.mugshot.Helper", options: .privileged)
            new.remoteObjectInterface = NSXPCInterface(with: MugshotFailureProtocol.self)
            new.resume()
            connection = new
        }
        let done = DispatchSemaphore(value: 0), answer = Answer()
        let proxy = connection?.remoteObjectProxyWithErrorHandler { _ in answer.set(broken: true); done.signal() } as? MugshotFailureProtocol
        proxy?.record(event.rawValue, scan: scan, token: token) { answer.set(taken: $0); done.signal() }
        let answered = proxy != nil && done.wait(timeout: .now() + 5) == .success
        let (taken, broken) = answer.value
        if answered && !broken { return taken }
        connection?.invalidate()
        connection = nil
        return broken ? nil : false
    }
    /// Written by the connection, maybe after the wait was given up.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false, broken = false
        func set(taken: Bool = false, broken: Bool = false) { lock.withLock { (self.taken, self.broken) = (taken, broken) } }
        var value: (Bool, Bool) { lock.withLock { (taken, broken) } }
    }
}

extension Daemon {
    private static func protectedAssets() -> Bool {
        Config.paths.isProtectedInstall()
    }
    static func native() -> Daemon {
        let gate = PeerGate(), failures = FailureReporter()
        Camera.keepOn { (try? Seal().snapshot(required: true))?.camera }
        return Daemon(
            dependencies: DaemonDependencies(
                protectedInstall: { protectedAssets() },
                snapshot: {
                    let s = try Seal().snapshot(required: true)
                    return DaemonPolicy(
                        enrolled: s.enrolled, threshold: max(Config.defaultCosineThreshold, s.threshold), liveness: s.liveness,
                        peerRequired: s.peerRequired, peerKey: s.peerKey, camera: s.camera, backupCamera: s.backupCamera, limits: s.limits)
                },
                userPolicy: {
                    let rows = try NPY.read(Data(contentsOf: Config.embeddingsPath))
                    Log.log("\(rows.count) vecteurs enrôlés chargés.")
                    guard rows.allSatisfy({ $0.count == 128 && $0.allSatisfy(\.isFinite) }) else {
                        throw CoreError.invalid("enrollment")
                    }
                    return DaemonPolicy(
                        enrolled: rows, threshold: Config.cosineThreshold, liveness: Config.parallaxEnabled,
                        peerRequired: Config.flag("FACEID_PEER_REQUIRED", false),
                        camera: ProcessInfo.processInfo.environment["FACEID_CAMERA_ID"],
                        backupCamera: ProcessInfo.processInfo.environment["FACEID_BACKUP_CAMERA_ID"],
                        limits: (try? Seal().snapshot(required: false))?.limits ?? SealLimits())
                },
                capture: { try NativeDaemonCapture(policy: $0, privileged: $1) },
                turn: Parallax.turn,
                peer: { gate.approve(key: $0, purpose: $1, budget: $2) },
                helperDirectory: Config.paths.helpersDirectory,
                alreadyAuthorized: { PriorAuthentication.covers($0) },
                afterAnswer: { work in DispatchQueue.global(qos: .userInitiated).async(execute: work) },
                stuck: { exit(EX_SOFTWARE) },
                record: { ScanHistory.add($0) },
                atTheMac: { Presence.atTheMac(within: $0) },
                fingers: { FingerShapeReader(count: $0, drawn: $1) { FingerShapeSheetLock.isHeld(in: Config.appDirectory.path) } },
                savedFailures: failures.saved, recordFailure: failures.record, sharedFailures: failures.current,
                failuresOnRecord: failures.onRecord))
    }
}

enum PriorAuthentication {
    /// Asks authd, without any interaction, whether the original rule of this right already accepts
    /// this login session. This must run as the user: a root caller satisfies `allow-root` rules, so
    /// the plug-in cannot ask. An unknown right would be judged by the default rule, so it counts as no.
    static func covers(_ right: String) -> Bool {
        let original = "us.myong.mugshot.authorization.original." + right
        guard getuid() != 0, AuthorizationRightGet(original, nil) == errAuthorizationSuccess else { return false }
        final class Answer: @unchecked Sendable { var accepted = false }
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            answer.accepted = accepts(original)
            done.signal()
        }
        // authd answers in milliseconds; if it does not, scan as usual.
        return done.wait(timeout: .now() + 0.5) == .success && answer.accepted
    }

    private static func accepts(_ right: String) -> Bool {
        var session: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &session) == errAuthorizationSuccess, let session else { return false }
        defer { AuthorizationFree(session, []) }
        return right.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { items in
                var rights = AuthorizationRights(count: 1, items: items)
                return AuthorizationCopyRights(session, &rights, nil, [.extendRights], nil) == errAuthorizationSuccess
            }
        }
    }
}

enum Presence {
    static func atTheMac(within recent: TimeInterval) -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            session["kCGSSessionOnConsoleKey"] as? Bool == true,
            session["CGSSessionScreenIsLocked"] as? Bool != true, let idle = idleSeconds()
        else { return false }
        return idle < recent
    }
    /// From the HID driver, so a password field's secure input does not hide the key press.
    static func idleSeconds() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
        else { return nil }
        return TimeInterval(value.uint64Value) / 1_000_000_000
    }
}

/// One warmed FaceEngine for the daemon's lifetime: loading the four Core ML models and their
/// first predictions per request cost most of the lock-screen budget. A privileged request
/// only uses an engine whose models were loaded while the install was protected (root-owned).
enum SharedFaceEngine {
    private static let condition = NSCondition()
    private static var engine: FaceEngine?
    private static var loadedProtected = false
    private static var loading = false
    static func get(privileged: Bool) throws -> FaceEngine {
        condition.lock()
        while true {
            if let engine, !privileged || loadedProtected {
                condition.unlock()
                return engine
            }
            if loading { condition.wait(); continue }
            loading = true
            condition.unlock()
            do {
                let protected = Config.paths.isProtectedInstall()
                if privileged && !protected { throw CocoaError(.fileReadNoPermission) }
                let fresh = try FaceEngine(modelsDirectory: Config.paths.modelsDirectory)
                try? fresh.warmUp()
                condition.lock()
                loading = false
                if !privileged || protected {
                    engine = fresh
                    loadedProtected = protected
                }
                condition.broadcast()
                condition.unlock()
                return fresh
            } catch {
                condition.lock()
                loading = false
                condition.broadcast()
                condition.unlock()
                throw error
            }
        }
    }
    /// Called once when the daemon starts listening, off the accept loop.
    static func preload() {
        DispatchQueue.global(qos: .userInitiated).async {
            do { _ = try get(privileged: Config.paths.isProtectedInstall()) } catch {
                Log.log("préchargement du moteur impossible")
            }
        }
    }
}

/// Every 97th byte of a frame (about 9,500 samples at 640x480): enough to tell a live sensor's
/// noise from a repeated frame, and to estimate brightness, without touching every pixel.
struct FrameSignature: Equatable {
    let samples: [UInt8]
    init(_ image: BGRImage) {
        samples = image.pixels.withUnsafeBufferPointer { p in
            Swift.stride(from: 0, to: p.count, by: 97).map { p[$0] }
        }
    }
    var mean: Float {
        samples.isEmpty ? 0 : Float(samples.reduce(0) { $0 + Int($1) }) / Float(samples.count)
    }
}

enum LowLight {
    // Anchor each cheek between the eye and mouth on that side. Reject clipped,
    // noisy or poorly covered regions instead of borrowing pixels from the other cheek.
    static func chroma(_ image: BGRImage, face: FaceRow) -> ReflectedLight? {
        let box = face.rect
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let points = face.landmarks
        guard box.width >= 40, box.height >= 40, box.width <= bounds.width * 1.25,
              box.height <= bounds.height * 1.25,
              points.allSatisfy({ box.contains($0) && bounds.contains($0) }) else { return nil }
        func cheek(_ eye: CGPoint, _ mouth: CGPoint) -> CGPoint {
            CGPoint(x: eye.x * 0.65 + mouth.x * 0.35, y: eye.y * 0.48 + mouth.y * 0.52)
        }
        let l = cheek(points[0], points[3]), r = cheek(points[1], points[4])
        guard abs(l.x - r.x) >= box.width * 0.24, min(l.x, r.x) < points[2].x,
              max(l.x, r.x) > points[2].x else { return nil }
        func region(_ center: CGPoint) -> ReflectedLight.Chroma? {
            let rx = max(4, Int(box.width * 0.085)), ry = max(4, Int(box.height * 0.065))
            let x0 = Int(center.x), y0 = Int(center.y)
            guard x0 - rx >= 0, y0 - ry >= 0, x0 + rx < image.width, y0 + ry < image.height else { return nil }
            var colors = [ReflectedLight.Chroma]()
            let step = max(1, min(rx, ry) / 4)
            var total = 0
            for y in stride(from: y0 - ry, through: y0 + ry, by: step) {
                for x in stride(from: x0 - rx, through: x0 + rx, by: step) {
                    total += 1
                    let i = (y * image.width + x) * 3
                    let b = Float(image.pixels[i]), g = Float(image.pixels[i + 1]), r = Float(image.pixels[i + 2])
                    guard min(b, g, r) > 7, max(b, g, r) < 248, r + g + b >= 60 else { continue }
                    colors.append(.init((r - b) / (r + b), (2*g - r - b) / (2*g + r + b)))
                }
            }
            guard colors.count * 4 >= total * 3 else { return nil }
            return ReflectedLight.median(colors)
        }
        guard let left = region(l), let right = region(r) else { return nil }
        return ReflectedLight(left: left, right: right,
            background: region(CGPoint(x: box.minX - box.width * 0.24, y: box.midY)),
            otherBackground: region(CGPoint(x: box.maxX + box.width * 0.24, y: box.midY)))
    }

    // Lift shadows continuously below mean 60, preserving black and highlight detail.
    // The maximum gain is 2x. Avoid amplifying a nearly black sensor noise floor.
    static func adjust(_ image: BGRImage, mean: Float) -> BGRImage {
        guard mean >= 4 && mean < 60 else { return image }
        let strength = min(1, (60 - mean) / 36)
        let table = (0...255).map { i -> UInt8 in
            let x = Float(i)
            return UInt8(clamping: Int((x + strength * x * (1 - x / 255)).rounded()))
        }
        return BGRImage(width: image.width, height: image.height,
                        pixels: image.pixels.map { table[Int($0)] })
    }
}
