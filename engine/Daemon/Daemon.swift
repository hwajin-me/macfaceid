import Darwin
import Foundation

struct BlinkCheck {
    private var reference: [Float] = []
    private var closedAt: TimeInterval?
    private var last: TimeInterval?
    private var lastArrival: TimeInterval?
    private var transitionStart: TimeInterval?
    private var recovery: (sensor: TimeInterval, arrival: TimeInterval)?
    private var usedRecovery = false
    private(set) var slowHint = false
    private(set) var done = false
    var started: Bool { !reference.isEmpty }

    func sameFace(_ v: [Float], threshold: Float) -> Bool {
        !started || Cosine.similarity(reference, v) >= threshold
    }

    // Compare elapsed microseconds, so the clock epoch cannot shift a millisecond boundary.
    private func micros(_ delta: TimeInterval) -> Double { (delta * 1_000_000).rounded() }

    // Only a completed blink can survive one missing measurement. No identity or
    // gaze evidence is awarded for it, and the very next frame must be a fresh open.
    mutating func skipAfterCompletion(vector: [Float], now: TimeInterval,
                                      presentationTime: TimeInterval?) -> Bool {
        let time = presentationTime ?? now
        guard done, !usedRecovery, let last, let lastArrival,
              sameFace(vector, threshold: 0.80),
              (1...150_000).contains(micros(time - last)),
              (1...150_000).contains(micros(now - lastArrival)) else { return false }
        recovery = (last, lastArrival)
        usedRecovery = true
        self.last = time
        self.lastArrival = now
        return true
    }

    mutating func update(_ eyes: Facing.Eyes, vector: [Float], now: TimeInterval,
                         presentationTime: TimeInterval? = nil) {
        let time = presentationTime ?? now
        guard time.isFinite, now.isFinite, !vector.isEmpty else { self = BlinkCheck(); return }
        if let last, let lastArrival {
            let dt = micros(time - last), arrival = micros(now - lastArrival)
            guard dt > 0, arrival > 0 else { self = BlinkCheck(); return }
            if max(dt, arrival) > 450_000 { self = BlinkCheck() }
            else if dt >= 55_000 { slowHint = true }
        }
        if let recovery {
            guard eyes == .open, sameFace(vector, threshold: 0.80),
                  micros(time - recovery.sensor) <= 150_000,
                  micros(now - recovery.arrival) <= 150_000 else { self = BlinkCheck(); return }
            self.recovery = nil
        }
        if eyes == .unknown || eyes == .unreadable {
            if !skipAfterCompletion(vector: vector, now: now, presentationTime: presentationTime) {
                self = BlinkCheck()
            }
            return
        }
        if let transitionStart {
            // Reopening is often slower than closing. Still require a measured
            // bilateral closure and stay inside the overall 800 ms limit.
            let limit: Double = closedAt == nil ? 160_000 : 280_000
            if micros(time - transitionStart) > limit { self = BlinkCheck() }
            else if eyes == .open && closedAt == nil { slowHint = true }
        }
        last = time
        lastArrival = now
        if eyes != .transition { transitionStart = nil }
        switch eyes {
        case .unknown, .unreadable: return
        case .transition:
            if started && transitionStart == nil { transitionStart = time }
        case .closed:
            if started && !done && closedAt == nil { closedAt = time }
        case .open:
            if let closedAt {
                done = (15_000...800_000).contains(micros(time - closedAt))
                if !done { slowHint = true }
                self.closedAt = nil
            }
            if !started { reference = vector }
        }
    }
}

struct DaemonPolicy: Equatable {
    var enrolled: [[Float]]
    var threshold: Float = Config.defaultCosineThreshold
    var liveness = true
    var peerRequired = false
    var peerKey: Data? = nil
    var camera: String? = nil
    var backupCamera: String? = nil
    var limits = SealLimits()
}
struct DaemonObservation {
    var score: Float
    var brightness: Float
    var singleFace = true
    var largeEnough = true
    /// Towards the camera with the eyes open (judged on frames that could match).
    var eyes: () -> Facing.Eyes = { .open }
    var vector: [Float] = []
    var occluded = false
    var parallax: ParallaxSample? = nil
    /// Passive presentation-attack cues for the matched face.
    var spoof: SpoofReading? = nil
    /// A face was detected at all (even several, or too small): not a "no face" frame.
    var anyFace = true
    var learn: (() -> Void)? = nil
    /// This face was someone else: whatever was learned close to it loses weight.
    var unlike: (() -> Void)? = nil
    /// Keeps this frame as the picture of the scan with that id.
    var photo: ((String) -> Void)? = nil
    var cheekChroma: (() -> ReflectedLight?)? = nil
    var arrived: TimeInterval? = nil
    var presentationTime: TimeInterval? = nil
}
protocol DaemonCapture: AnyObject {
    var requiresWarmup: Bool { get }
    func switchToBackup() -> Bool
    func next() throws -> DaemonObservation?
    func close()
    func next(warmingUp: Bool) throws -> DaemonObservation?
}
extension DaemonCapture {
    func switchToBackup() -> Bool { false }
    var requiresWarmup: Bool { true }
    func next(warmingUp: Bool) throws -> DaemonObservation? { try next() }
}

// Raw chromaticity only. x measures red versus blue, y green versus red and blue.
// Never persist these measurements or use them in place of a face match.
struct ReflectedLight {
    typealias Chroma = SIMD2<Float>
    let left: Chroma
    let right: Chroma
    let background: Chroma?
    var otherBackground: Chroma? = nil

    static func median(_ values: [Chroma]) -> Chroma {
        func middle(_ a: [Float]) -> Float {
            let s = a.sorted()
            return (s[(s.count - 1) / 2] + s[s.count / 2]) / 2
        }
        return Chroma(middle(values.map { $0.x }), middle(values.map { $0.y }))
    }

    static func stable(_ frames: [Self]) -> Self? {
        guard frames.count >= 3 else { return nil }
        func estimate(_ points: [Chroma]) -> Chroma? {
            guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            let center = median(points)
            let close = points.filter { abs($0.x - center.x) <= 0.018 && abs($0.y - center.y) <= 0.018 }
            return close.count >= max(3, (points.count * 3 + 3) / 4) ? center : nil
        }
        guard let a = estimate(frames.map { $0.left }), let b = estimate(frames.map { $0.right }) else { return nil }
        let bg = frames.compactMap { $0.background }
        let other = frames.compactMap { $0.otherBackground }
        return Self(left: a, right: b, background: bg.count >= 3 ? estimate(bg) : nil,
                    otherBackground: other.count >= 3 ? estimate(other) : nil)
    }
}

struct ColorResponse {
    enum Step: Equatable { case waiting, display(String), consistent, requireTurn }
    let order: [String]
    private var sent: TimeInterval
    private var lastSample: TimeInterval?
    private var firstSample: TimeInterval?
    private var lastPresentation: TimeInterval?
    private var samples = [ReflectedLight]()
    private var readings = [ReflectedLight]()
    private var reference = [Float]()

    init(start: TimeInterval, reference: [Float] = [], order: [String] = ["AMBER", "MINT", "SKY"].shuffled()) {
        sent = start
        self.reference = reference
        // Revisit the first color to distinguish a repeatable response from a drifting exposure.
        self.order = order + order.prefix(1)
    }

    func sameSubject(_ vector: [Float]) -> Bool {
        Cosine.similarity(reference, vector) >= 0.65
    }

    mutating func update(now: TimeInterval, displayed: (String, TimeInterval)?,
                         vector: [Float], chroma: ReflectedLight?, arrived: TimeInterval? = nil,
                         presentationTime: TimeInterval? = nil) -> Step {
        guard order.count == 4, readings.count < order.count, now >= sent, now - sent < 0.85,
              !vector.isEmpty else { return .requireTurn }
        if reference.isEmpty { reference = vector }
        guard sameSubject(vector) else { return .requireTurn }
        let tone = order[readings.count]
        let frame = arrived ?? now
        // The HUD acknowledges completion of the transition. Allow for sensor pipeline latency.
        guard let (name, at) = displayed, name == tone, at >= sent, frame <= now,
              frame - at >= 0.09, now - frame <= 0.20 else { return .waiting }
        // Media timestamps and host uptime need not share an epoch. Compare deltas only.
        let pts = presentationTime ?? frame
        guard pts.isFinite else { return .requireTurn }
        if let lastSample, let lastPresentation {
            let separation = pts - lastPresentation
            guard separation >= 0.025, frame - lastSample >= 0.025 else { return .waiting }
            guard abs(separation - (frame - lastSample)) <= 0.15 else { return .requireTurn }
        }
        guard let chroma else { return .waiting }
        firstSample = firstSample ?? frame
        lastSample = frame
        lastPresentation = pts
        samples.append(chroma)
        guard let firstSample, frame - firstSample >= 0.10, frame - at >= 0.30,
              samples.count >= 3 else { return .waiting }
        guard let estimate = ReflectedLight.stable(samples) else { return .requireTurn }
        readings.append(estimate)
        samples.removeAll(keepingCapacity: true)
        self.firstSample = nil
        sent = now
        if readings.count < order.count { return .display(order[readings.count]) }
        return consistent() ? .consistent : .requireTurn
    }

    private func consistent() -> Bool {
        guard let a = order.firstIndex(of: "AMBER"), let m = order.firstIndex(of: "MINT"),
              let s = order.firstIndex(of: "SKY") else { return false }
        // Provisional conservative gates. An uncertain reading always adds head motion.
        func amplitude(_ p: [ReflectedLight.Chroma]) -> ReflectedLight.Chroma? {
            let span = p[a].x - p[s].x
            let mint = p[m].y - (p[a].y + p[s].y) / 2
            guard span >= 0.025, p[a].x - p[m].x >= 0.006, p[m].x - p[s].x >= 0.006,
                  mint >= 0.006, abs(p[0].x - p[3].x) <= min(0.025, span * 0.35),
                  abs(p[0].y - p[3].y) <= min(0.018, mint * 0.65) else { return nil }
            return .init(span, mint)
        }
        guard let left = amplitude(readings.map { $0.left }), let right = amplitude(readings.map { $0.right }),
              min(left.x, right.x) >= 0.35 * max(left.x, right.x),
              min(left.y, right.y) >= 0.35 * max(left.y, right.y) else { return false }
        // Use the same side for the whole sequence. Missing or ambiguous background
        // is inconclusive, including in a completely dark room.
        var compared = false
        for points in [readings.compactMap({ $0.background }), readings.compactMap({ $0.otherBackground })] {
            guard points.count == 4 else { continue }
            let redBlue = points[a].x - points[s].x
            let green = points[m].y - (points[a].y + points[s].y) / 2
            guard redBlue < 0.70 * min(left.x, right.x), green < 0.70 * min(left.y, right.y) else { return false }
            compared = true
        }
        return compared
    }
}

struct CaptureWarmup {
    var limit = Config.cameraWarmupFrames
    var delta = Float(Config.warmupStableDelta)
    init(limit: Int = Config.cameraWarmupFrames, delta: Float = Float(Config.warmupStableDelta)) {
        self.limit = limit
        self.delta = delta
    }
    private var previous: Float?
    private var count = 0
    var finished: Bool { count >= max(0, limit) }
    mutating func consume(_ brightness: Float) -> Bool {
        count += 1
        // Settled, or already well exposed and only drifting: no reason to wait for the sensor.
        // The retained first frame still goes through every authentication check.
        if count == 1 && (105...155).contains(brightness) { count = max(count, limit) }
        let usable = (60...190).contains(brightness)
        if let previous, abs(previous - brightness) < (usable ? max(delta, 6) : delta) { count = max(count, limit) }
        previous = brightness
        return finished
    }
}
struct DaemonDependencies {
    var protectedInstall: () -> Bool
    var snapshot: () throws -> DaemonPolicy
    var userPolicy: () throws -> DaemonPolicy
    var capture: (DaemonPolicy, Bool) throws -> DaemonCapture
    var turn: (ParallaxSample, ParallaxSample) -> Int
    var helper: (String, [String], Double, RequestBudget) -> Helpers.Result? = Helpers.run
    var peer: (Data?, UInt8, RequestBudget) -> Bool
    var helperDirectory: URL
    var hud: (String, Bool, String?) -> DaemonHUDSession? = {
        DaemonHUD(path: $0, lockScreen: $1, context: $2)
    }
    /// Set by the app (FACEID_DIALOG_FACE=1) when it scans SecurityAgent dialogs itself.
    var dialogFace: () -> Bool = { ProcessInfo.processInfo.environment["FACEID_DIALOG_FACE"] == "1" }
    /// macOS would grant this right without asking, on an authentication that already happened
    /// (Touch ID a second ago). Only ever used to skip a scan, never to grant anything.
    var alreadyAuthorized: (String) -> Bool = { _ in false }
    /// Prompt order chosen in the settings: off, before the dialog (face-first) or with it.
    var dialogMode: () -> String = { ProcessInfo.processInfo.environment["FACEID_DIALOG_MODE"] ?? "together" }
    /// sudo prompt order: together, face-first, touchid-first or off. Order only, never access.
    var sudoMode: () -> String = { ProcessInfo.processInfo.environment["FACEID_SUDO_MODE"] ?? "together" }
    /// Work left once the answer is known (closing the camera, the HUD's last animation). The
    /// engine runs it off the request, so the answer leaves at once; in place by default.
    var afterAnswer: (@escaping () -> Void) -> Void = { $0() }
    /// The camera was not given back long after any request can last (a hung driver): only a new
    /// process helps. The engine exits and the app starts another.
    var stuck: () -> Void = {}
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Keeps the outcome of a scan for Settings › Face.
    var record: (ScanRecord) -> Void = { _ in }
    /// Someone is at this Mac: session on the console, unlocked, and the keyboard or mouse used
    /// within that many seconds.
    var atTheMac: (TimeInterval) -> Bool = { _ in true }
    /// The trackpad, opened only for a request that a sealed finger shape can answer.
    var fingers: (_ count: Int?, _ drawn: Bool) -> FingerShapeSource? = { _, _ in nil }
    /// Failures and pauses, kept so that a restarted engine does not start over.
    var savedFailures: () -> FailureState? = { nil }
    var saveFailures: (FailureState) -> Void = { _ in }
}

/// Consecutive scans that saw someone else (or a picture): after a few, Face ID pauses and only the
/// password or Touch ID is left, as Apple does. A match clears it. How many and how long: SealLimits.
struct FailureLimit: Codable, Equatable {
    static let window: TimeInterval = 600
    private var count = 0
    /// The same scans, not forgotten by a pause and counted even when none is set.
    private var doubts = 0
    private var last: TimeInterval = 0
    private var until: TimeInterval = 0
    func paused(_ now: TimeInterval) -> Bool { now < until }
    /// As saved by an engine before this one: no longer than the longest pause, whatever the file says.
    func restored(_ now: TimeInterval) -> FailureLimit {
        var kept = self
        (kept.count, kept.doubts) = (max(0, min(count, 20)), max(0, min(doubts, 20)))
        kept.last = min(last, now)
        kept.until = min(until, now + TimeInterval(SealLimits.pauseRange.upperBound * 60))
        return kept
    }
    /// Someone else was seen, more than once since the last match: the next one has to prove more.
    var doubtful: Bool { doubts >= 2 }
    /// Not clearly someone else, but close to the bar for a whole scan: no pause, only doubt.
    mutating func hovered() { doubts += 1 }
    mutating func matched() { self = FailureLimit() }
    mutating func failed(_ now: TimeInterval, _ limits: SealLimits) {
        if now - last > Self.window { count = 0 }
        (count, doubts, last) = (count + 1, doubts + 1, now)
        if limits.failures > 0 && count >= limits.failures {
            until = now + TimeInterval(limits.pauseMinutes * 60)
            count = 0
        }
    }
}
struct FailureState: Codable, Equatable {
    var face = FailureLimit(), shape = FailureLimit()
    var shapePauses = 0
}
final class Daemon {
    let dependencies: DaemonDependencies
    private let verification = DispatchSemaphore(value: 1)
    private let holderLock = NSLock()
    private var heldSince: TimeInterval?
    private var limit = FailureLimit() { didSet { saveFailures() } }
    /// Wrong finger shapes, apart from faces: they only pause the shape.
    private var shapeLimit = FailureLimit() { didSet { saveFailures() } }
    /// Pauses since the last right shape: each lasts twice as long as the one before.
    private var shapePauses = 0 { didSet { saveFailures() } }
    private var savedState = FailureState()
    /// Wrong shapes one request takes, and how long it waits for one without a camera.
    static let shapeTries = 3
    static let shapeWait: TimeInterval = 4
    private struct QuickMatch {
        let scope: String
        let policy: DaemonPolicy
        let vector: [Float]
        let time: ContinuousClock.Instant
    }
    private let quickClock = ContinuousClock()
    private var quickMatch: QuickMatch?
    private var quickGeneration: UInt64 = 0
    /// 8 s of scan, 35 s for a paired Mac, and margin.
    static let longestHold: TimeInterval = 60
    /// This far above the bar a frame is a clear match: two of them authenticate.
    static let quickMinimumFrames = 3
    static let clearMargin: Float = 0.08

    private func hold() { holderLock.withLock { heldSince = dependencies.now() } }
    private func release() {
        holderLock.withLock { heldSince = nil }
        verification.signal()
    }
    init(dependencies: DaemonDependencies) {
        self.dependencies = dependencies
        if let saved = dependencies.savedFailures() {
            let now = dependencies.now()
            (limit, shapeLimit) = (saved.face.restored(now), saved.shape.restored(now))
            shapePauses = max(0, min(saved.shapePauses, 6))
            savedState = FailureState(face: limit, shape: shapeLimit, shapePauses: shapePauses)
        }
    }
    /// Under `holderLock`, like every change of these. A match with nothing to forget writes nothing.
    private func saveFailures() {
        let state = FailureState(face: limit, shape: shapeLimit, shapePauses: shapePauses)
        guard state != savedState else { return }
        savedState = state
        dependencies.saveFailures(state)
    }
    func handle(_ command: String, euid: uid_t, clientFD: Int32? = nil, disconnected: @escaping () -> Bool = { false }) -> String {
        guard euid == 0 || euid == getuid() else {
            Log.log("connexion refusée")
            return "ERR forbidden"
        }
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        var verb = (parts.first ?? "").uppercased()
        let diagnostic = verb == "DIAGNOSE"
        if diagnostic {
            guard euid == getuid(), euid != 0 else { return "ERR forbidden" }
            guard parts.count == 2 else { return "ERR bad-command" }
            switch parts[1] {
            case "face": verb = "VERIFY"
            case "lock": verb = "VERIFY_LOCK"
            case "keychain", "system": verb = "VERIFY_DIALOG"
            case "token": verb = "VERIFY_TOKEN"
            default: return "ERR bad-command"
            }
        }
        guard ["PING", "SUDO_MODE", "VERIFY", "VERIFY_LOCK", "VERIFY_SUDO", "VERIFY_AUTHZ", "VERIFY_DIALOG", "VERIFY_TOKEN"].contains(verb) else {
            return "ERR unknown"
        }
        // The app scans for the SecurityAgent dialog itself and types the stored login password
        // into it on a match (Face ID, Touch ID and the password all at once, Apple still checks the
        // password). The plug-in's own sequential scan then steps aside so the dialog opens at once.
        if verb == "SUDO_MODE" {
            let mode = dependencies.sudoMode()
            return "MODE " + (["together", "face-first", "touchid-first", "off"].contains(mode) ? mode : "together")
        }
        if verb == "VERIFY_AUTHZ" && euid == 0 && dependencies.dialogMode() == "off" {
            Log.log("authorization: Face ID is off for dialogs")
            return "FAIL disabled"
        }
        // Face ID replaces an authentication, so it never follows one: the original rule accepts.
        if verb == "VERIFY_AUTHZ" && euid == 0 && parts.count > 1,
            case let right = parts[1].components(separatedBy: "\t")[0], dependencies.alreadyAuthorized(right)
        {
            Log.log("authorization: already authenticated, no scan")
            return "FAIL already-authorized"
        }
        if verb == "VERIFY_AUTHZ" && euid == 0 && dependencies.dialogFace() {
            Log.log("authorization: deferred to the dialog scan")
            // Tells the app that the SecurityAgent window about to open is this administrator
            // dialog, for when its Accessibility tree shows nothing.
            PeerGate.line("AUTHZ_DEFERRED")
            return "FAIL deferred"
        }
        // Only this user's own app asks on behalf of a dialog; root never does.
        // Likewise the token extension (ctktoken/), once per signature, under the sealed policy.
        if (verb == "VERIFY_DIALOG" || verb == "VERIFY_TOKEN") && euid != getuid() { return "ERR forbidden" }
        // And only the root modules ask for sudo and administrator rights.
        if (verb == "VERIFY_SUDO" || verb == "VERIFY_AUTHZ") && euid != 0 { return "ERR forbidden" }
        let dialogKind = verb != "VERIFY_DIALOG" || parts.count < 2 ? "admin"
            : parts[1].hasPrefix("keychain") ? "keychain" : parts[1].hasPrefix("system") ? "system" : "admin"
        if verb == "PING" && euid != 0 { return "PONG" }
        let privileged = euid == 0 || verb != "VERIFY"
        var policy: DaemonPolicy
        if privileged {
            guard dependencies.protectedInstall() else {
                Log.log("refusé: untrusted-install (\(verb))")
                return "ERR untrusted-install"
            }
            do { policy = try dependencies.snapshot() } catch {
                Log.log("refusé: unsealed (\(verb))")
                return "ERR unsealed"
            }
        } else {
            do { policy = try dependencies.userPolicy() } catch { return "ERR no-enrollment" }
        }
        if verb == "PING" { return "PONG" }
        guard !policy.enrolled.isEmpty else { return "ERR no-enrollment" }
        // A signature can be asked for by anything that reaches the token (`sudo -S`, SSH, the lock
        // screen), past the checks pam_faceid makes on who is asking.
        if verb == "VERIFY_TOKEN" {
            guard dependencies.atTheMac(TimeInterval(policy.limits.tokenIdle)) else {
                Log.log("refusé: nobody at the Mac (VERIFY_TOKEN)")
                return "FAIL not-at-the-mac"
            }
            policy.liveness = policy.liveness || policy.limits.tokenLiveness
        }
        if policy.limits.adminTurn && (["VERIFY_SUDO", "VERIFY_AUTHZ", "VERIFY_TOKEN"].contains(verb) || (verb == "VERIFY_DIALOG" && dialogKind != "system")) {
            policy.liveness = true
        }
        // Turning the pause off also ends one that is running.
        if privileged && policy.limits.failures > 0 && holderLock.withLock({ limit.paused(dependencies.now()) }) {
            Log.log("refusé: too many failed scans (\(verb))")
            return "FAIL paused"
        }
        if privileged && policy.limits.stepUp && holderLock.withLock({ limit.doubtful }) {
            policy.liveness = true
        }
        // A shape can be watched and copied: only for sudo, administrator and system password dialogs
        // with this session open, and for the lock screen when that was chosen too. Never for a signature, the smart card's PIN
        // sheet or a keychain, whose contents would be shown.
        let shapeAsked = verb == "VERIFY_SUDO" || verb == "VERIFY_AUTHZ"
            || (verb == "VERIFY_DIALOG" && parts.count > 1 && ["admin", "system"].contains(parts[1]))
        // The lock screen only when that was chosen as well; the session is locked then, of course.
        let forLock = verb == "VERIFY_LOCK" && policy.limits.patternUnlock
        let patterns = !diagnostic && (forLock || (shapeAsked && dependencies.atTheMac(.infinity)))
            ? PatternSet(shape: policy.limits.shape, path: policy.limits.path) : PatternSet()
        let budget = RequestBudget(
            seconds: verb == "VERIFY_LOCK" ? Config.lockTimeoutS : privileged ? 8 : Config.verifyTimeoutS + 2,
            disconnected: disconnected)
        let asked = dependencies.now(), scanID = UUID().uuidString
        var resultReason = "no-scan"
        var resultOK = false
        var photo: ((String) -> Void)?
        defer {
            let entry = ScanRecord(id: scanID, verb: diagnostic ? "DIAGNOSE" : verb, dialog: diagnostic ? parts[1] : (verb == "VERIFY_DIALOG" ? dialogKind : nil), ok: resultOK,
                                   reason: resultReason, seconds: dependencies.now() - asked)
            Log.log("verify -> \(resultOK ? "OK" : "FAIL") (\(entry.outcome))")
            // Nothing was scanned, and a dialog asks again until the camera is free: only logged,
            // so that it does not push real scans out of the history.
            if !["camera-busy", "paused"].contains(resultReason) {
                dependencies.afterAnswer { [dependencies, photo] in
                    dependencies.record(entry)
                    photo?(scanID)   // belongs to the record: never before it
                }
            }
        }
        // Face ID replaces the password or Touch ID step, it never adds one: no chooser. The scan
        // starts at once with the HUD; any miss, cancel or timeout answers FAIL and macOS goes on
        // with its own prompt (password, Touch ID) exactly as without Mugshot.
        // A sealed peer requirement adds a human step: give it its own time, even on the lock screen.
        let peerStep: ((DaemonHUDSession?) -> Bool)? =
            policy.peerRequired && privileged
            ? { hud in
                let purpose: UInt8 = verb == "VERIFY_AUTHZ" || verb == "VERIFY_DIALOG" ? 3 : verb == "VERIFY_LOCK" ? 2 : 1
                budget.extend(atLeast: 35)
                // A click on the notch ends the wait here and the question on the other Mac.
                budget.alsoCancelled(when: { hud?.cancelled == true })
                // Only for this step: the answer afterwards is still "cancelled", not "failed".
                defer { budget.alsoCancelled(when: { false }) }
                return self.dependencies.peer(policy.peerKey, purpose, budget)
            } : nil
        if budget.cancelled { return "FAIL" }
        var finishScan: ((Bool) -> ((String) -> Void)?)?
        var releaseScan: (() -> Void)?
        let reply = scan(
            policy, privileged: privileged, lockScreen: verb == "VERIFY_LOCK", budget: budget,
            reason: &resultReason, finishScan: &finishScan, releaseScan: &releaseScan, clientFD: clientFD, peer: peerStep,
            patterns: patterns, diagnostic: diagnostic, scanID: scanID, quickScope: !diagnostic && ["VERIFY", "VERIFY_LOCK"].contains(verb) ? "\(euid):\(verb)" : nil,
            context: verb == "VERIFY_AUTHZ"
                ? Self.authorizationSubtitle(parts.count > 1 ? parts[1] : "")
                : verb == "VERIFY_DIALOG" ? (dialogKind == "keychain" ? "Keychain" : dialogKind == "system" ? "Password" : "Administrator")
                : verb == "VERIFY_SUDO" ? "sudo" : verb == "VERIFY_TOKEN" ? "Mugshot Face ID" : nil)
        let answer = budget.cancelled ? "FAIL" : reply
        resultOK = answer == "OK"
        photo = finishScan?(resultOK) ?? nil
        releaseScan?()
        // Scans in Settings never produce an authorization response or export a score.
        if diagnostic {
            if resultOK { return "MATCH" }
            if answer == "CANCEL" || budget.disconnected() { return "CANCEL" }
            if answer == "FAIL" {
                return "FAIL " + ScanRecord(verb: "VERIFY", dialog: nil, ok: false,
                                             reason: resultReason, seconds: 0).outcome
            }
        }
        return answer
    }
    private func scan(
        _ policy: DaemonPolicy, privileged: Bool, lockScreen: Bool, budget: RequestBudget,
        reason: inout String, finishScan: inout ((Bool) -> ((String) -> Void)?)?, releaseScan: inout (() -> Void)?, clientFD: Int32?, peer: ((DaemonHUDSession?) -> Bool)? = nil,
        patterns: PatternSet = PatternSet(), diagnostic: Bool = false, scanID: String = "", quickScope: String? = nil, context: String? = nil
    )
        -> String
    {
        let scanEnd = min(
            budget.deadline, ProcessInfo.processInfo.systemUptime + (privileged ? 8 : Config.verifyTimeoutS))
        guard
            verification.wait(
                timeout: .now()
                    + min(lockScreen ? 0.5 : 5, max(0, scanEnd - ProcessInfo.processInfo.systemUptime)))
                == .success
        else {
            reason = "camera-busy"
            if holderLock.withLock({ heldSince.map { dependencies.now() - $0 > Self.longestHold } ?? false }) {
                Log.log("the camera has not been released for over \(Int(Self.longestHold)) s; restarting the engine")
                dependencies.stuck()
            }
            return "ERR camera-busy"
        }
        hold()
        var cameraReleased = false
        var openCamera: DaemonCapture?
        // The answer never waits for this: stopping the camera takes a few hundred milliseconds
        // and the HUD about a second, enough to push a late match past its deadline.
        defer {
            let camera = openCamera, held = !cameraReleased
            // Publish the accepted result before another scan takes the camera slot.
            releaseScan = { [self] in
                if let camera {
                    dependencies.afterAnswer { [self] in
                        camera.close()
                        if held { release() }
                    }
                } else if held {
                    release()
                }
            }
        }
        guard !budget.cancelled else { reason = "cancelled-before-camera"; return "FAIL" }
        // Asked again now that the turn has come: the scan this one waited for may have started a
        // pause, or raised a doubt that asks for a head turn.
        var policy = policy
        if privileged {
            let (paused, doubtful) = holderLock.withLock { (limit.paused(dependencies.now()), limit.doubtful) }
            if policy.limits.failures > 0 && paused {
                Log.log("refusé: too many failed scans (while waiting)")
                reason = "paused"
                return "FAIL paused"
            }
            if policy.limits.stepUp && doubtful { policy.liveness = true }
        }
        let quickAllowed = quickScope != nil && policy.limits.quickWindow > 0
            && !policy.liveness && !policy.peerRequired && !policy.limits.blink && !policy.limits.gaze
        let (previousMatch, generation) = holderLock.withLock { () -> (QuickMatch?, UInt64) in
            if diagnostic { return (nil, quickGeneration) }
            defer { quickMatch = nil }
            quickGeneration &+= 1
            return (quickMatch, quickGeneration)
        }
        let reference = previousMatch.flatMap { match in
            quickAllowed && match.scope == quickScope && match.policy == policy ? match : nil
        }
        var fullMatch: QuickMatch?
        let hud =
            (privileged || Config.hudEnabled)
            ? dependencies.hud(
                dependencies.helperDirectory.appendingPathComponent("faceid-hud").path, lockScreen, context)
            : nil
        // The caller may finish via Touch ID or password while camera startup blocks.
        let disconnectWatch = clientFD.flatMap { fd in
            (hud as? DaemonHUD)?.watchDisconnect(fd)
        }
        var finalPrompt = "FAIL"
        var learning: (() -> Void)?, picture: ((String) -> Void)?
        defer {
            // Decided now: the request's socket is closed by the time this runs.
            disconnectWatch?.cancel()
            let gone = budget.disconnected()
            if gone && !reason.hasPrefix("cancelled") { reason = "cancelled " + reason }
            let quiet = gone || hud?.cancelled == true
            finishScan = { [self, finalPrompt, learning, picture, fullMatch] accepted in
                if accepted && !quiet, let fullMatch {
                    holderLock.withLock {
                        if generation == quickGeneration { quickMatch = fullMatch }
                    }
                }
                let last = quiet || (["SUCCESS", "SHAPE_OK"].contains(finalPrompt) && !accepted) ? "QUIT" : finalPrompt
                let learn = accepted && !quiet ? learning : nil
                let photo = accepted && !quiet ? picture : nil
                if hud != nil || learn != nil {
                    dependencies.afterAnswer {
                        hud?.finish(last)
                        learn?()
                    }
                }
                return photo
            }
        }
        // Read next to the camera; whichever answers first.
        // Asked here, once the turn has come: requests that waited do not outlive a pause.
        let fingers = patterns.isEmpty ? nil : { () -> FingerShapeSource? in
            if shapePaused() {
                Log.log("patterns paused")
                return nil
            }
            return dependencies.fingers(patterns.shape?.points.count, patterns.path != nil)
        }()
        // The HUD follows the fingers itself: only what to look for is said, never what is right.
        if fingers != nil {
            hud?.prompt("PATTERNS " + (patterns.shape == nil ? "" : "S") + (patterns.path == nil ? "" : "P"))
        }
        defer { fingers?.close() }
        var wrongShapes = 0
        func shapeHeld() -> Bool {
            guard let fingers else { return false }
            while wrongShapes < Self.shapeTries, let entry = fingers.next() {
                guard let right = patterns.judge(entry) else { continue }
                if right { return true }
                wrongShapes += 1
                if shapeFailed(policy.limits) { wrongShapes = Self.shapeTries }
                hud?.prompt("SHAPE_WRONG")
                if wrongShapes >= Self.shapeTries { fingers.close() }
            }
            return false
        }
        func shapePending() -> Bool { fingers?.touching == true && wrongShapes < Self.shapeTries }
        // Always asked for (strict), or only once something in this scan looks wrong (step-up).
        var turning = policy.liveness
        // Establish a frontal reference before asking the person to move.
        if turning { hud?.prompt("LOOK") }
        let capture: DaemonCapture
        let began = ProcessInfo.processInfo.systemUptime
        do { capture = try dependencies.capture(policy, privileged) } catch {
            // No camera (a closed lid): the shape alone, for a moment.
            // Not when the engine itself was refused rather than the camera.
            let wait = min(scanEnd, ProcessInfo.processInfo.systemUptime + Self.shapeWait)
            if fingers != nil && dependencies.protectedInstall() {
                hud?.prompt("SHAPE")
                while wrongShapes < Self.shapeTries, !budget.cancelled, hud?.cancelled != true,
                      ProcessInfo.processInfo.systemUptime < (shapePending() ? scanEnd : wait) {
                    if shapeHeld() {
                        fingers?.close()
                        return approveShape(budget: budget, hud: hud, peer: peer, reason: &reason, prompt: &finalPrompt, lockScreen: lockScreen) {
                            cameraReleased = true
                            release()
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            if hud?.cancelled == true { reason = "cancelled"; return "CANCEL" }
            reason = "camera-unavailable"
            return "ERR camera-unavailable"
        }
        openCamera = capture
        let opened = ProcessInfo.processInfo.systemUptime
        var start = opened
        var warmFrames = 0
        func timing() -> String { String(format: " open=%.2fs warm=%.2fs/%d", opened - began, start - opened, warmFrames) }
        let end = scanEnd
        var baseline: ParallaxSample?
        let bar = max(privileged ? Config.defaultCosineThreshold : Config.cosineThreshold, policy.threshold)
        var averted = 0, looked = false
        var unreadable = 0
        var streak = 0
        var direction = 0
        var below = 0
        var best: Float = -1
        var spoof = Spoof.Tracker()
        var darkMisses = 0
        var requestedFill = false
        var fillStarted: TimeInterval?
        var response: ColorResponse?
        var checkedLight = false
        var displayIndex = 0
        var triedBackup = false
        var maximumBrightness: Float = 0
        var gaveUp = false
        var matches = 0
        var quickFrames = 0
        var frames = 0
        var faces = 0
        var warmup = CaptureWarmup(limit: capture.requiresWarmup ? Config.cameraWarmupFrames : 0)
        var occluded = false
        var occlusionSeen = false
        var strangerFrames = 0, ownerFrames = 0   // below and above the bar
        var unlike: (() -> Void)?   // the last face nowhere near the enrolled one
        var spoofed = false
        var matched = false, shapeMatched = false
        // Given up by a person or the program that asked, not by the clock.
        func abandoned() -> Bool { budget.disconnected() || hud?.cancelled == true }
        // Counted even when the request was cancelled: stopping early must not hide a failure.
        defer {
            // The owner's shape says nothing about the faces seen, for or against.
            if privileged && !shapeMatched {
                if matched && !diagnostic { holderLock.withLock { limit.matched() } }
                // Asked to turn because of an outline, and never did: a picture, unless
                // someone gave up first.
                let still = turning && spoof.framed && ownerFrames >= 2 && !abandoned()
                let stranger = strangerFrames >= 8 && strangerFrames > ownerFrames * 2
                if !matched && (spoofed || stranger || still) {
                    holderLock.withLock { limit.failed(dependencies.now(), policy.limits) }
                    if stranger, !spoofed, !diagnostic, let unlike { dependencies.afterAnswer(unlike) }
                } else if !matched && strangerFrames >= 8 {
                    holderLock.withLock { limit.hovered() }
                }
            }
        }
        let strictEyes = policy.limits.blink || policy.limits.gaze
        var blink = BlinkCheck()
        var sawFace = false
        var lastUsable: TimeInterval = 0
        var lastFrame = ProcessInfo.processInfo.systemUptime
        let maxFrames = privileged ? 300 : Config.verifyMaxFrames
        while !budget.cancelled && ProcessInfo.processInfo.systemUptime < end && frames < maxFrames {
            if hud?.cancelled == true { reason = "cancelled"; return "CANCEL" }
            if shapeHeld() {
                fingers?.close()
                let reply = approveShape(budget: budget, hud: hud, peer: peer, reason: &reason, prompt: &finalPrompt, lockScreen: lockScreen) {
                    capture.close()
                    cameraReleased = true
                    release()
                }
                shapeMatched = reply == "OK"
                return reply
            }
            // Nobody there, or nobody close enough or alone: hand back to macOS early.
            if warmup.finished && !shapePending()
                && ProcessInfo.processInfo.systemUptime - max(start, lastUsable)
                    > Config.verifyNoFaceAbortS
            {
                gaveUp = true
                break
            }
            let observation: DaemonObservation?
            do { observation = try capture.next(warmingUp: !warmup.finished) } catch {
                reason = "camera-unavailable"
                return "ERR camera-unavailable"
            }
            guard let row = observation else {
                // A closed lid, a camera another app holds, or a stalled device delivers nothing:
                // hand back to the macOS prompt quickly instead of waiting out the budget.
                // With a shape to give, as long as without a camera.
                let patience = fingers != nil && wrongShapes < Self.shapeTries ? Self.shapeWait : 2
                if ProcessInfo.processInfo.systemUptime - lastFrame > patience && !shapePending() {
                    reason = "camera-no-frames"
                    return "ERR camera-unavailable"
                }
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            lastFrame = ProcessInfo.processInfo.systemUptime
            if !warmup.finished {
                _ = warmup.consume(row.brightness)
                warmFrames += 1
                start = ProcessInfo.processInfo.systemUptime
                continue
            }
            frames += 1
            maximumBrightness = max(maximumBrightness, row.brightness)
            best = max(best, row.score)
            sawFace = sawFace || row.anyFace
            // After exposure settles, require consecutive distinct frames with no detection.
            darkMisses = row.brightness < 35 && !row.anyFace && !row.singleFace ? darkMisses + 1 : 0
            if darkMisses >= 3 && !requestedFill && !budget.cancelled && lastFrame < end && hud?.cancelled != true {
                requestedFill = true
                if hud?.colorCheckEnabled == true {
                    fillStarted = lastFrame
                    hud?.prompt("FILL")
                }
            }
            // Rotate only during acquisition. Once any face has appeared, stay on that pair.
            if let began = fillStarted, !sawFace, !row.singleFace, lastFrame - began >= 0.72,
               let hud, hud.illuminationCount > 0, !budget.cancelled, !hud.cancelled, lastFrame < end {
                if displayIndex + 1 < hud.illuminationCount {
                    displayIndex += 1
                    fillStarted = lastFrame
                    hud.prompt("DISPLAY \(displayIndex)")
                } else if !triedBackup, policy.backupCamera != nil, end - lastFrame > 1.8 {
                    triedBackup = true
                    if capture.switchToBackup() {
                        if hud.cancelled { reason = "cancelled"; return "CANCEL" }
                        guard !budget.cancelled, ProcessInfo.processInfo.systemUptime < end else { break }
                        displayIndex = 0
                        warmup = CaptureWarmup(limit: capture.requiresWarmup ? Config.cameraWarmupFrames : 0)
                        lastFrame = ProcessInfo.processInfo.systemUptime
                        fillStarted = lastFrame
                        hud.prompt("DISPLAY 0")
                    }
                }
            }
            if response != nil && (!row.singleFace || !row.largeEnough || !(row.score >= bar)) {
                // Never combine reflections across a gap or identity change.
                response = nil
                checkedLight = true
                turning = true
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                blink = BlinkCheck()
                hud?.prompt("NEUTRAL")
                hud?.prompt("LOOK")
            }
            guard row.singleFace && row.largeEnough else {
                blink = BlinkCheck()
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                continue
            }
            faces += 1
            if policy.limits.blink && (!(row.score >= bar) || !blink.sameFace(row.vector, threshold: bar)) {
                let retain = baseline == nil && row.score.isFinite && row.score >= 0 &&
                    blink.sameFace(row.vector, threshold: bar) &&
                    blink.skipAfterCompletion(vector: row.vector, now: row.arrived ?? lastFrame,
                                              presentationTime: row.presentationTime)
                if !retain { blink = BlinkCheck() }
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
            }
            lastUsable = ProcessInfo.processInfo.systemUptime
            if row.score >= bar { ownerFrames += 1 } else { strangerFrames += 1 }
            if row.score < 0.2 { unlike = row.unlike }
            // A screen, print or held device in front of the camera refuses the whole scan.
            if let reading = row.spoof {
                spoof.add(reading)
                if let why = spoof.verdict {
                    reason = "spoof-\(why)"
                    spoofed = true
                    return "FAIL"
                }
                if policy.limits.stepUp && spoof.suspicious && !turning {
                    turning = true
                    baseline = nil
                    matches = 0
                    streak = 0
                    direction = 0
                    hud?.prompt("LOOK")
                }
            }
            if let beganFill = fillStarted, !checkedLight {
                guard !budget.cancelled, lastFrame < end else { break }
                if hud?.cancelled == true { reason = "cancelled"; return "CANCEL" }
                // Start after the reveal and a recognizable face. Keep evaluating raw spoof cues above.
                guard lastFrame - beganFill >= 0.46 else { continue }
                // Someone else, lit: said and recorded as in ordinary light.
                guard row.score >= bar else { finalPrompt = "MISMATCH"; continue }
                finalPrompt = "FAIL"
                // The helper removes its light after four seconds. Never score during fade-out.
                if lastFrame - beganFill >= 3.90 {
                    response = nil
                    checkedLight = true
                    turning = true
                    hud?.prompt("NEUTRAL")
                    hud?.prompt("LOOK")
                    continue
                }
                if response == nil {
                    response = ColorResponse(start: lastFrame, reference: row.vector)
                    if let first = response?.order.first { hud?.prompt(first) }
                    continue
                }
                let step = response?.update(now: lastFrame, displayed: hud?.displayedTone,
                                            vector: row.vector, chroma: row.cheekChroma?(), arrived: row.arrived,
                                            presentationTime: row.presentationTime)
                switch step {
                case .display(let tone): hud?.prompt(tone); continue
                case .waiting, nil: continue
                case .requireTurn:
                    response = nil
                    turning = true
                case .consistent: break
                }
                checkedLight = true
                hud?.prompt("NEUTRAL")
                if turning { hud?.prompt("LOOK") }
                continue
            }
            if checkedLight && !turning && response?.sameSubject(row.vector) != true {
                turning = true
                matches = 0
                blink = BlinkCheck()
                hud?.prompt("LOOK")
            }
            // Judge occlusion on the current frame only.
            occluded = row.occluded
            occlusionSeen = occlusionSeen || row.occluded
            // A blink can briefly disturb the nose/eye geometry. Observe it before
            // demanding a reliable parallax baseline, still requiring both checks.
            var blinkEyes: Facing.Eyes?
            if policy.limits.blink, baseline == nil, row.score >= bar {
                let eyes = row.eyes()
                blinkEyes = eyes
                blink.update(eyes, vector: row.vector, now: row.arrived ?? lastFrame,
                             presentationTime: row.presentationTime)
                if !blink.done {
                    matches = 0
                    finalPrompt = "ATTENTION"
                    let prompt = blink.slowHint ? "BLINK_SLOW" : "BLINK"
                    hud?.prompt(blink.started ? prompt : "LOOK")
                    looked = true
                    continue
                }
            }
            // Mid-turn the landmarks or the light can be unreadable for a moment: not a new start.
            if turning && row.parallax == nil && baseline != nil && unreadable < 10 {
                unreadable += 1
                continue
            }
            if turning && row.parallax == nil {
                finalPrompt = "DARK"
                hud?.prompt("LIGHT")
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                continue
            }
            unreadable = 0
            if turning, let base = baseline, let sample = row.parallax {
                let turn = dependencies.turn(base, sample)
                if turn == 0 {
                    streak = 0
                    direction = 0
                    hud?.prompt("TURN")
                    continue
                }
                if direction != 0 && turn != direction { matches = 0 }  // jitter is not a turn
                streak = turn == direction ? streak + 1 : 1
                direction = turn
            }
            guard row.score >= bar else {
                finalPrompt = "MISMATCH"
                below += 1
                matches = 0
                streak = 0
                direction = 0
                if below > 3 { baseline = nil }
                continue
            }
            below = 0
            // Not during the turn itself. A blink or a glance away only skips its frames.
            var reliableAttention = false
            if (policy.limits.attention || strictEyes) && baseline == nil {
                let eyes = blinkEyes ?? row.eyes()
                reliableAttention = eyes == .open
                if eyes != .open && (strictEyes || eyes != .unreadable) {
                    finalPrompt = "ATTENTION"
                    averted += 1
                    if averted == 6 || strictEyes { hud?.prompt("LOOK"); looked = true }
                    continue
                }
            }
            if looked && !turning { hud?.prompt("SCAN") }
            (averted, looked) = (0, false)
            finalPrompt = "FAIL"
            matches += 1
            if turning && baseline == nil {
                baseline = row.parallax
                streak = 0
                direction = 0
                hud?.prompt("TURN")
                continue
            }
            if turning && streak < 3 { continue }
            // Two clear frames are enough; a match close to the bar has to hold for four.
            let clear = turning || row.score >= bar + Self.clearMargin
            let required = (privileged ? 2 : Config.verifyRequiredMatches) + (clear ? 0 : 2) + (occluded ? 1 : 0)
            let freshReference = reference.flatMap { candidate in
                candidate.time.duration(to: quickClock.now) < .seconds(policy.limits.quickWindow) ? candidate : nil
            }
            // Require consecutive fresh frames. The frame count includes observations skipped
            // for lighting, attention or identity, so they break the quick sequence.
            if let freshReference, frames == quickFrames + 1, !turning, !occluded, !spoof.suspicious,
               reliableAttention, row.spoof?.glare != nil,
               row.score >= max(0.65, bar + Self.clearMargin),
               Cosine.similarity(row.vector, freshReference.vector) >= 0.8 {
                quickFrames += 1
            }
            let repeatMatch = freshReference != nil && quickFrames >= Self.quickMinimumFrames
            let minimum = freshReference == nil ? required : max(required, Self.quickMinimumFrames)
            if repeatMatch || matches >= minimum {
                if hud?.cancelled == true { reason = "cancelled"; return "CANCEL" }
                guard !budget.cancelled && ProcessInfo.processInfo.systemUptime < end else { break }
                if let peer {
                    // The match is done: free the camera (and its LED) while a person decides elsewhere.
                    capture.close()
                    cameraReleased = true
                    release()
                    hud?.prompt("PEER")
                    guard peer(hud) else {
                        reason = "peer-denied"
                        return hud?.cancelled == true ? "CANCEL" : "FAIL"
                    }
                    // A cancel in the HUD while the other Mac was deciding still wins.
                    if hud?.cancelled == true {
                        reason = "cancelled-during-peer"
                        return "CANCEL"
                    }
                }
                guard !budget.cancelled else { reason = "cancelled"; return "FAIL" }
                if fillStarted == nil && !diagnostic && !occluded { learning = row.learn }
                if privileged && !diagnostic { picture = row.photo }
                if fillStarted == nil, !repeatMatch, quickAllowed, reliableAttention, !turning, !occluded,
                   !spoof.suspicious, row.score >= max(0.65, bar + Self.clearMargin), !row.vector.isEmpty,
                   let quickScope {
                    fullMatch = QuickMatch(scope: quickScope, policy: policy, vector: row.vector,
                                           time: quickClock.now)
                }
                reason =
                    String(
                        format: "score=%.3f frames=%d faces=%d bright=%.0f t=%.1fs",
                        row.score, frames, faces, maximumBrightness,
                        ProcessInfo.processInfo.systemUptime - start)
                    + timing()
                    + (repeatMatch ? " quick-repeat" : "")
                    + (turning ? " head-turn" : "") + (occluded ? " possible-lower-face-occlusion" : "")
                finalPrompt = "SUCCESS"
                matched = true
                return "OK"
            }
        }
        let failure =
            finalPrompt == "MISMATCH"
            ? "mismatch "
            : turning && finalPrompt == "FAIL" && ownerFrames >= 2 ? "turn "
            : finalPrompt == "DARK"
                ? "lighting "
                : finalPrompt == "ATTENTION" ? "attention " : ""
        reason =
            failure
            + String(
                format: "best=%.3f frames=%d faces=%d bright=%.0f t=%.1fs",
                best, frames, faces, maximumBrightness, ProcessInfo.processInfo.systemUptime - start)
            + timing() + (gaveUp ? (sawFace && faces == 0 ? " unclear-face" : faces == 0 ? " no-face" : " face-left") : "") + (occlusionSeen ? " possible-lower-face-occlusion" : "")
        if abandoned() { reason = "cancelled " + reason }
        return hud?.cancelled == true ? "CANCEL" : "FAIL"
    }
    private func shapePaused() -> Bool { holderLock.withLock { shapeLimit.paused(dependencies.now()) } }
    /// Counts a wrong shape; true when that starts a pause. Never more than five, even when faces
    /// have more or never pause.
    private func shapeFailed(_ limits: SealLimits) -> Bool {
        holderLock.withLock {
            var own = limits
            own.failures = limits.failures == 0 ? 5 : min(limits.failures, 5)
            own.pauseMinutes = min(60, limits.pauseMinutes << min(shapePauses, 6))
            shapeLimit.failed(dependencies.now(), own)
            guard shapeLimit.paused(dependencies.now()) else { return false }
            shapePauses += 1
            return true
        }
    }
    /// The shape was right: the other Mac is still asked, and a cancel still wins.
    private func approveShape(
        budget: RequestBudget, hud: DaemonHUDSession?, peer: ((DaemonHUDSession?) -> Bool)?, reason: inout String,
        prompt: inout String, lockScreen: Bool, freeCamera: () -> Void
    ) -> String {
        prompt = "FAIL"
        if hud?.cancelled == true { reason = "cancelled"; return "CANCEL" }
        guard !budget.cancelled else { reason = "cancelled"; return "FAIL" }
        if let peer {
            freeCamera()
            hud?.prompt("PEER")
            guard peer(hud) else {
                reason = "peer-denied"
                return hud?.cancelled == true ? "CANCEL" : "FAIL"
            }
            if hud?.cancelled == true { reason = "cancelled-during-peer"; return "CANCEL" }
        }
        guard !budget.cancelled else { reason = "cancelled"; return "FAIL" }
        // The screen may have been locked during the scan or while the other Mac was deciding.
        guard lockScreen || dependencies.atTheMac(.infinity) else { reason = "cancelled session"; return "FAIL" }
        holderLock.withLock { shapeLimit.matched(); shapePauses = 0 }
        Log.log("pattern matched")
        reason = "finger-shape"
        prompt = "SHAPE_OK"
        return "OK"
    }
    static func authorizationSubtitle(_ context: String) -> String {
        let fields = context.split(separator: "\t", omittingEmptySubsequences: false).map {
            String(
                $0.filter {
                    !$0.isNewline
                        && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                }.prefix(120))
        }
        let fallback = Config.t("engine.authz.subtitle", fallback: "macOS wants to verify your identity")
        guard fields.count == 2, !fields[1].isEmpty else { return fallback }
        let actions: [String: (String, String)] = [
            "system.preferences": ("preferences", "unlock System Settings"),
            "system.preferences.datetime": ("datetime", "change Date & Time settings"),
            "system.preferences.energysaver": ("energysaver", "change Battery settings"),
            "system.preferences.network": ("network", "change Network settings"),
            "system.preferences.printing": ("printing", "change Printers & Scanners settings"),
            "system.preferences.sharing": ("sharing", "change Sharing settings"),
            "system.preferences.softwareupdate": ("softwareupdate", "change Software Update settings"),
            "system.preferences.startupdisk": ("startupdisk", "change the startup disk"),
            "system.preferences.timemachine": ("timemachine", "change Time Machine settings"),
            "system.privilege.admin": ("admin", "make changes as an administrator"),
            "system.install.software": ("software", "install software"),
        ]
        guard let action = actions[fields[0]] else { return fallback }
        return Config.t("engine.authz.context", fallback: "“{app}” wants to {action}").replacingOccurrences(
            of: "{app}", with: fields[1]
        ).replacingOccurrences(
            of: "{action}", with: Config.t("engine.authz.action." + action.0, fallback: action.1))
    }
}
