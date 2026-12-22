import CoreGraphics
import Darwin
import Foundation
import IOKit
import Security

final class NativeDaemonCapture: DaemonCapture {
    let camera: Camera
    let engine: FaceEngine
    let policy: DaemonPolicy
    let privileged: Bool
    private var previous: FrameSignature?
    private var closed = false
    private var settled: (BGRImage, Float)?
    private var spoofFrame = 0
    private var previousScene: (thumbnail: Spoof.Thumbnail, face: CGRect)?
    init(policy: DaemonPolicy, privileged: Bool) throws {
        self.policy = policy
        self.privileged = privileged
        engine = try SharedFaceEngine.get(privileged: privileged)
        camera = try Camera.open(
            index: privileged ? nil : Config.cameraIndex, uniqueID: policy.camera, privileged: privileged)
        camera.start()
    }
    func next() throws -> DaemonObservation? { try next(warmingUp: false) }
    func next(warmingUp: Bool) throws -> DaemonObservation? {
        let image: BGRImage, brightness: Float
        if !warmingUp, let kept = settled {
            // The frame that ended the warm-up is as good as the next one.
            (image, brightness) = kept
            settled = nil
        } else {
            guard let next = camera.read(timeout: 0.05) else { return nil }
            // A real sensor never repeats a frame byte for byte: a frozen or replayed still stream
            // is dropped (no observation), so the scan times out instead of matching it.
            let signature = FrameSignature(next)
            defer { previous = signature }
            if let previous, previous == signature { return nil }
            (image, brightness) = (next, signature.mean)
        }
        settled = warmingUp ? (image, brightness) : nil
        if warmingUp { return DaemonObservation(score: -1, brightness: brightness) }
        let faces = engine.detect(image, threshold: privileged ? 0.7 : Config.detectConfidence)
        guard let face = FaceEngine.dominantFace(faces) else {
            (spoofFrame, previousScene) = (0, nil)   // the next face starts with a full check
            return DaemonObservation(
                score: -1, brightness: brightness, singleFace: false, anyFace: !faces.isEmpty)
        }
        guard min(face.values[2], face.values[3]) >= (privileged ? 80 : Config.minFaceSize) else {
            return DaemonObservation(score: -1, brightness: brightness, largeEnough: false)
        }
        let vector = engine.feature(image, face: face)
        let bucket = Robustness.lightingBucket(brightness)
        let score =
            vector.count == 128
            ? Robustness.match(vector, enrolled: policy.enrolled, bucket: bucket, adaptive: !privileged) : -1
        // The eyes (Vision, a few milliseconds) only matter on a frame that could match.
        let facing = !policy.limits.attention || score < policy.threshold ? true
            : Facing.frontal(face) && Facing.eyesOpen(image, face)
        return DaemonObservation(
            score: score, brightness: brightness,
            attentive: privileged || !Config.gazeEnabled ? true : Attention.attentive(image, face),
            facing: facing,
            occluded: Robustness.occlusionReason(face) != nil,
            parallax: Parallax.sample(image, face),
            spoof: spoofReading(image, face),
            learn: { Robustness.learn(vector, enrolled: self.policy.enrolled, bucket: bucket) })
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

extension Daemon {
    private static func protectedAssets() -> Bool {
        guard Config.paths.isProtectedInstall() else { return false }
        let roots = [Config.paths.helpersDirectory, Config.paths.modelsDirectory, Config.paths.i18nDirectory]
        for root in roots {
            guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
                return false
            }
            for case let path as URL in items {
                var info = stat()
                guard lstat(path.path, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
                    info.st_mode & S_IFMT != S_IFLNK
                else { return false }
            }
        }
        return true
    }
    static func native() -> Daemon {
        let gate = PeerGate()
        return Daemon(
            dependencies: DaemonDependencies(
                protectedInstall: { protectedAssets() },
                snapshot: {
                    let s = try Seal().snapshot(required: true)
                    return DaemonPolicy(
                        enrolled: s.enrolled, threshold: max(Config.defaultCosineThreshold, s.threshold), liveness: s.liveness,
                        peerRequired: s.peerRequired, peerKey: s.peerKey, camera: s.camera, limits: s.limits)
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
                atTheMac: { Presence.atTheMac(within: $0) }))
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
/// first predictions per request cost most of the 4.5 s lock-screen budget. A privileged request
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
                let fresh = try FaceEngine(modelsDirectory: Config.paths.modelsDirectory)
                try? fresh.warmUp()
                if privileged && !protected { throw CocoaError(.fileReadNoPermission) }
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
                Log.log("préchargement du moteur impossible: \(error)")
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
