import Darwin
import Foundation

struct DaemonPolicy {
    var enrolled: [[Float]]
    var threshold: Float = Config.defaultCosineThreshold
    var liveness = true
    var peerRequired = false
    var peerKey: Data? = nil
    var camera: String? = nil
    var limits = SealLimits()
}
struct DaemonObservation {
    var score: Float
    var brightness: Float
    var singleFace = true
    var largeEnough = true
    var attentive = true
    var occluded = false
    var parallax: ParallaxSample? = nil
    /// Passive presentation-attack cues for the matched face (liveness policies only).
    var spoof: SpoofReading? = nil
    /// A face was detected at all (even several, or too small): not a "no face" frame.
    var anyFace = true
    var learn: (() -> Void)? = nil
}
protocol DaemonCapture: AnyObject {
    func next() throws -> DaemonObservation?
    func close()
    func next(warmingUp: Bool) throws -> DaemonObservation?
}
extension DaemonCapture {
    func next(warmingUp: Bool) throws -> DaemonObservation? { try next() }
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
        if let previous, abs(previous - brightness) < delta { count = max(count, limit) }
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
    /// Someone is at this Mac: session on the console, unlocked, and the keyboard or mouse used
    /// within that many seconds.
    var atTheMac: (TimeInterval) -> Bool = { _ in true }
}

/// Consecutive scans that saw someone else (or a picture): after a few, Face ID pauses and only the
/// password or Touch ID is left, as Apple does. A match clears it. How many and how long: SealLimits.
struct FailureLimit {
    static let window: TimeInterval = 600
    private var count = 0
    private var last: TimeInterval = 0
    private var until: TimeInterval = 0
    func paused(_ now: TimeInterval) -> Bool { now < until }
    mutating func matched() { self = FailureLimit() }
    mutating func failed(_ now: TimeInterval, _ limits: SealLimits) {
        guard limits.failures > 0 else { return }
        count = now - last > Self.window ? 1 : count + 1
        last = now
        if count >= limits.failures {
            until = now + TimeInterval(limits.pauseMinutes * 60)
            count = 0
        }
    }
}
final class Daemon {
    let dependencies: DaemonDependencies
    private let verification = DispatchSemaphore(value: 1)
    private let holderLock = NSLock()
    private var heldSince: TimeInterval?
    private var limit = FailureLimit()
    /// 8 s of scan, 35 s for a paired Mac, and margin.
    static let longestHold: TimeInterval = 60

    private func hold() { holderLock.withLock { heldSince = dependencies.now() } }
    private func release() {
        holderLock.withLock { heldSince = nil }
        verification.signal()
    }
    init(dependencies: DaemonDependencies) { self.dependencies = dependencies }
    func handle(_ command: String, euid: uid_t, disconnected: @escaping () -> Bool = { false }) -> String {
        guard euid == 0 || euid == getuid() else {
            Log.log("connexion refusée (euid=\(euid))")
            return "ERR forbidden"
        }
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = (parts.first ?? "").uppercased()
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
            Log.log("authorization: already authenticated, no scan (\(right))")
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
        // Turning the pause off also ends one that is running.
        if privileged && policy.limits.failures > 0 && holderLock.withLock({ limit.paused(dependencies.now()) }) {
            Log.log("refusé: too many failed scans (\(verb))")
            return "FAIL paused"
        }
        let budget = RequestBudget(
            seconds: verb == "VERIFY_LOCK" ? 4.5 : privileged ? 8 : Config.verifyTimeoutS + 2,
            disconnected: disconnected)
        var resultReason = "no-scan"
        var resultOK = false
        defer {
            let prefix = verb == "VERIFY_AUTHZ" ? "[authorization] " : verb == "VERIFY_DIALOG" ? "[dialog \(dialogKind)] " : ""
            Log.log("verify -> \(resultOK ? "OK" : "FAIL") (\(prefix)\(resultReason))")
        }
        if verb == "VERIFY_AUTHZ" {
            Log.log(
                "authorization right: \(parts.count > 1 ? parts[1].components(separatedBy: "\t")[0] : "")")
        }
        // Face ID replaces the password or Touch ID step, it never adds one: no chooser. The scan
        // starts at once with the HUD; any miss, cancel or timeout answers FAIL and macOS goes on
        // with its own prompt (password, Touch ID) exactly as without Mugshot.
        // A sealed peer requirement adds a human step: give it its own time, even on the lock screen.
        let peerStep: (() -> Bool)? =
            policy.peerRequired && privileged
            ? {
                let purpose: UInt8 = verb == "VERIFY_AUTHZ" || verb == "VERIFY_DIALOG" ? 3 : verb == "VERIFY_LOCK" ? 2 : 1
                budget.extend(atLeast: 35)
                return self.dependencies.peer(policy.peerKey, purpose, budget)
            } : nil
        if budget.cancelled { return "FAIL" }
        let reply = scan(
            policy, privileged: privileged, lockScreen: verb == "VERIFY_LOCK", budget: budget,
            reason: &resultReason, peer: peerStep,
            context: verb == "VERIFY_AUTHZ"
                ? Self.authorizationSubtitle(parts.count > 1 ? parts[1] : "")
                : verb == "VERIFY_DIALOG" ? (dialogKind == "keychain" ? "Keychain" : dialogKind == "system" ? "Password" : "Administrator")
                : verb == "VERIFY_SUDO" ? "sudo" : verb == "VERIFY_TOKEN" ? "Mugshot Face ID" : nil)
        resultOK = !budget.cancelled && reply == "OK"
        return budget.cancelled ? "FAIL" : reply
    }
    private func scan(
        _ policy: DaemonPolicy, privileged: Bool, lockScreen: Bool, budget: RequestBudget,
        reason: inout String, peer: (() -> Bool)? = nil, context: String? = nil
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
            if camera == nil {
                if held { release() }
            } else {
                dependencies.afterAnswer { [self] in
                    camera?.close()
                    if held { release() }
                }
            }
        }
        let hud =
            (privileged || Config.hudEnabled)
            ? dependencies.hud(
                dependencies.helperDirectory.appendingPathComponent("faceid-hud").path, lockScreen, context)
            : nil
        var finalPrompt = "FAIL"
        var learning: (() -> Void)?
        defer {
            // Decided now: the request's socket is closed by the time this runs.
            let last = finalPrompt, learn = !privileged && !budget.cancelled ? learning : nil
            if hud != nil || learn != nil {
                dependencies.afterAnswer {
                    hud?.finish(last)
                    learn?()
                }
            }
        }
        if policy.liveness { hud?.prompt("TURN") }
        let capture: DaemonCapture
        do { capture = try dependencies.capture(policy, privileged) } catch {
            reason = "camera-unavailable"
            return "ERR camera-unavailable"
        }
        openCamera = capture
        var start = ProcessInfo.processInfo.systemUptime
        let end = scanEnd
        var baseline: ParallaxSample?
        var streak = 0
        var direction = 0
        var below = 0
        var best: Float = -1
        var spoof = Spoof.Tracker()
        var maximumBrightness: Float = 0
        var gaveUp = false
        var matches = 0
        var frames = 0
        var faces = 0
        var warmup = CaptureWarmup()
        var occluded = false
        var occlusionSeen = false
        var strangerFrames = 0
        var spoofed = false
        var matched = false
        // Counted even when the request was cancelled: stopping early must not hide a failure.
        defer {
            if privileged {
                if matched { holderLock.withLock { limit.matched() } }
                else if spoofed || (finalPrompt == "MISMATCH" && strangerFrames >= 8) {
                    holderLock.withLock { limit.failed(dependencies.now(), policy.limits) }
                }
            }
        }
        var sawFace = false
        var lastFrame = ProcessInfo.processInfo.systemUptime
        let maxFrames = privileged ? 300 : Config.verifyMaxFrames
        while !budget.cancelled && ProcessInfo.processInfo.systemUptime < end && frames < maxFrames {
            if hud?.cancelled == true { return "CANCEL" }
            if warmup.finished && !sawFace
                && ProcessInfo.processInfo.systemUptime - start
                    > (privileged ? 2.5 : Config.verifyNoFaceAbortS)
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
                if ProcessInfo.processInfo.systemUptime - lastFrame > 2 {
                    reason = "camera-no-frames"
                    return "ERR camera-unavailable"
                }
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            lastFrame = ProcessInfo.processInfo.systemUptime
            if !warmup.finished {
                _ = warmup.consume(row.brightness)
                start = ProcessInfo.processInfo.systemUptime
                continue
            }
            frames += 1
            maximumBrightness = max(maximumBrightness, row.brightness)
            best = max(best, row.score)
            sawFace = sawFace || row.anyFace
            guard row.singleFace && row.largeEnough else {
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                continue
            }
            faces += 1
            // A screen, print or held device in front of the camera refuses the whole scan.
            if let reading = row.spoof {
                spoof.add(reading)
                if let why = spoof.verdict {
                    reason = "spoof-\(why)"
                    spoofed = true
                    return "FAIL"
                }
            }
            // Judged on the current frame: one noisy landmark frame must not raise the bar for the
            // rest of the scan.
            occluded = row.occluded
            occlusionSeen = occlusionSeen || row.occluded
            if policy.liveness && row.parallax == nil {
                finalPrompt = "DARK"
                hud?.prompt("LIGHT")
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                continue
            }
            if policy.liveness, let base = baseline, let sample = row.parallax {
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
            guard row.score >= max(privileged ? Config.defaultCosineThreshold : Config.cosineThreshold, policy.threshold) else {
                finalPrompt = "MISMATCH"
                below += 1
                strangerFrames += 1
                matches = 0
                streak = 0
                direction = 0
                if below > 3 { baseline = nil }
                continue
            }
            below = 0
            guard row.attentive else {
                finalPrompt = "ATTENTION"
                hud?.prompt("LOOK")
                baseline = nil
                matches = 0
                streak = 0
                direction = 0
                continue
            }
            finalPrompt = "FAIL"
            matches += 1
            if policy.liveness && baseline == nil {
                baseline = row.parallax
                streak = 0
                direction = 0
                hud?.prompt("TURN")
                continue
            }
            if policy.liveness && streak < 3 { continue }
            if matches >= (privileged ? 2 : Config.verifyRequiredMatches) + (occluded ? 1 : 0) {
                if hud?.cancelled == true { return "CANCEL" }
                guard !budget.cancelled && ProcessInfo.processInfo.systemUptime < end else { break }
                if let peer {
                    // The match is done: free the camera (and its LED) while a person decides elsewhere.
                    capture.close()
                    cameraReleased = true
                    release()
                    hud?.prompt("PEER")
                    guard peer() else {
                        reason = "peer-denied"
                        return hud?.cancelled == true ? "CANCEL" : "FAIL"
                    }
                    // A cancel in the HUD while the other Mac was deciding still wins.
                    if hud?.cancelled == true {
                        reason = "cancelled-during-peer"
                        return "CANCEL"
                    }
                }
                if !privileged && !occluded { learning = row.learn }
                reason =
                    String(
                        format: "score=%.3f frames=%d faces=%d bright=%.0f t=%.1fs",
                        row.score, frames, faces, maximumBrightness,
                        ProcessInfo.processInfo.systemUptime - start)
                    + (occluded ? " possible-lower-face-occlusion" : "")
                finalPrompt = "SUCCESS"
                matched = true
                return "OK"
            }
        }
        let failure =
            finalPrompt == "MISMATCH"
            ? "mismatch "
            : finalPrompt == "DARK"
                ? "lighting "
                : finalPrompt == "ATTENTION" ? "attention " : ""
        reason =
            failure
            + String(
                format: "best=%.3f frames=%d faces=%d bright=%.0f t=%.1fs",
                best, frames, faces, maximumBrightness, ProcessInfo.processInfo.systemUptime - start)
            + (gaveUp ? " no-face" : "") + (occlusionSeen ? " possible-lower-face-occlusion" : "")
        return hud?.cancelled == true ? "CANCEL" : "FAIL"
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
