import CoreGraphics
import CryptoKit
import Darwin
import Foundation

private final class FakeCapture: DaemonCapture {
    var closed = false
    func next() throws -> DaemonObservation? { DaemonObservation(score: 0.9, brightness: 100) }
    func close() { closed = true }
}
private final class CancelHUD: DaemonHUDSession {
    var cancelled: Bool { true }
    func prompt(_ value: String) {}
    func finish(_ value: String) {}
}
private final class SequenceCapture: DaemonCapture {
    var interval: TimeInterval = 0
    var rows: [DaemonObservation]
    init(_ rows: [DaemonObservation]) { self.rows = rows }
    func next() throws -> DaemonObservation? {
        if interval > 0 { Thread.sleep(forTimeInterval: interval) }
        return rows.isEmpty ? nil : rows.removeFirst()
    }
    func close() {}
}
private final class PromptHUD: DaemonHUDSession {
    var seen = [String]()
    var cancelled: Bool { false }
    func prompt(_ value: String) { if seen.last != value { seen.append(value) } }
    func finish(_ value: String) {}
}
@main struct DaemonTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let capture = FakeCapture()
        var deps = DaemonDependencies(
            protectedInstall: { true }, snapshot: { DaemonPolicy(enrolled: [[1]], liveness: false) },
            userPolicy: { DaemonPolicy(enrolled: [[1]], liveness: false) }, capture: { _, _ in capture },
            turn: { _, _ in 1 }, helper: { _, _, _, _ in Helpers.Result(status: 0, output: "face") },
            peer: { _, _, _ in true }, helperDirectory: URL(fileURLWithPath: "/nonexistent"),
            hud: { _, _, _ in nil })
        let daemon = Daemon(dependencies: deps)
        check(daemon.handle("PING", euid: getuid()) == "PONG", "PING")
        check(daemon.handle("WRONG", euid: getuid()) == "ERR unknown", "unknown")
        for verb in ["VERIFY_SUDO", "VERIFY_AUTHZ system.preferences\tSettings"] {
            check(daemon.handle(verb, euid: getuid()) == "ERR forbidden", "only root modules ask: \(verb)")
        }
        for verb in ["VERIFY", "VERIFY_LOCK", "VERIFY_SUDO", "VERIFY_AUTHZ system.preferences\tSettings"] {
            check(daemon.handle(verb, euid: 0) == "OK", verb)
        }
        check(capture.closed, "camera closed")
        // A shared device can open successfully and then stop delivering mid-scan.
        var shared = deps
        let interrupted = SequenceCapture([DaemonObservation(score: 0.9, brightness: 100)])
        var attempts = 0
        shared.capture = { _, _ in
            attempts += 1
            if attempts == 1 { throw CoreError.invalid("camera in use") }
            if attempts == 2 { return interrupted }
            return FakeCapture()
        }
        let recovering = Daemon(dependencies: shared)
        check(recovering.handle("VERIFY_LOCK", euid: 0) == "ERR camera-unavailable", "camera open refused")
        check(recovering.handle("VERIFY_LOCK", euid: 0) == "ERR camera-unavailable", "shared camera stalled")
        check(recovering.handle("VERIFY_LOCK", euid: 0) == "OK", "slot released after camera interruption")
        // The answer leaves before the camera and the HUD are put away; until the camera is, the
        // next scan has to wait for it.
        let slow = FakeCapture()
        var pending: [() -> Void] = []
        var lateDeps = deps
        lateDeps.capture = { _, _ in slow }
        lateDeps.afterAnswer = { pending.append($0) }
        let late = Daemon(dependencies: lateDeps)
        check(late.handle("VERIFY_LOCK", euid: 0) == "OK" && !slow.closed && !pending.isEmpty, "answer before cleanup")
        check(late.handle("VERIFY_LOCK", euid: 0) == "ERR camera-busy", "camera still held")
        pending.forEach { $0() }
        pending = []
        check(slow.closed && late.handle("VERIFY_LOCK", euid: 0) == "OK", "camera released after cleanup")
        pending.forEach { $0() }
        pending = []
        var clock: TimeInterval = 1000
        var restarts = 0
        lateDeps.now = { clock }
        lateDeps.stuck = { restarts += 1 }
        let hung = Daemon(dependencies: lateDeps)
        _ = hung.handle("VERIFY_LOCK", euid: 0)
        clock += 50
        check(hung.handle("VERIFY_LOCK", euid: 0) == "ERR camera-busy" && restarts == 0, "busy is not stuck")
        clock += 20
        check(hung.handle("VERIFY_LOCK", euid: 0) == "ERR camera-busy" && restarts == 1, "a camera never given back restarts the engine")
        pending.forEach { $0() }
        pending = []
        check(late.handle("VERIFY_TOKEN", euid: 0) == "ERR forbidden", "only the user's own token extension asks")
        check(late.handle("VERIFY_TOKEN", euid: getuid()) == "OK", "a token signature is one sealed scan")
        pending.forEach { $0() }   // the last answer's cleanup, before the daemon goes away
        var awayDeps = deps
        awayDeps.atTheMac = { $0 > 30 }
        let away = Daemon(dependencies: awayDeps)
        check(away.handle("VERIFY_TOKEN", euid: getuid()) == "FAIL not-at-the-mac", "no signature with nobody at the Mac")
        check(away.handle("VERIFY_LOCK", euid: 0) == "OK", "only the token needs recent input")
        var patient = SealLimits()
        patient.tokenIdle = 60
        awayDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: patient) }
        check(Daemon(dependencies: awayDeps).handle("VERIFY_TOKEN", euid: getuid()) == "OK", "sealed idle time")
        patient.tokenLiveness = true
        check(Daemon(dependencies: awayDeps).handle("VERIFY_TOKEN", euid: getuid()) != "OK"
            && Daemon(dependencies: awayDeps).handle("VERIFY_LOCK", euid: 0) == "OK", "sealed head turn for the token only")
        // Five scans of someone else pause Face ID for two minutes; "nobody there" never counts.
        var limitDeps = deps
        var limitClock: TimeInterval = 5000
        var rows = [DaemonObservation]()
        let stranger = [DaemonObservation](repeating: DaemonObservation(score: 0.1, brightness: 100), count: 320)
        let owner = [DaemonObservation](repeating: DaemonObservation(score: 0.9, brightness: 100), count: 20)
        limitDeps.now = { limitClock }
        var counting = SealLimits()
        counting.stepUp = false   // the head turn after two failures has its own check below
        limitDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: counting) }
        limitDeps.capture = { _, _ in SequenceCapture(rows) }
        let limited = Daemon(dependencies: limitDeps)
        func scans(_ kind: [DaemonObservation], _ count: Int) -> [String] {
            rows = kind
            return (0..<count).map { _ in limited.handle("VERIFY_DIALOG admin", euid: getuid()) }
        }
        check(scans(stranger, 4) == Array(repeating: "FAIL", count: 4) && scans(owner, 1) == ["OK"], "a match after four failures")
        check(scans(stranger, 5).last == "FAIL" && scans(owner, 1) == ["FAIL paused"], "five failures pause Face ID")
        limitClock += 121
        check(scans(owner, 1) == ["OK"], "the pause ends")
        check(scans(stranger, 4).last == "FAIL", "four more")
        limitClock += 601
        check(scans(stranger, 1) == ["FAIL"] && scans(owner, 1) == ["OK"], "old failures are forgotten")
        var custom = counting
        (custom.failures, custom.pauseMinutes) = (3, 5)
        limitDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: custom) }
        let strict = Daemon(dependencies: limitDeps)
        func strictScan(_ kind: [DaemonObservation]) -> String { rows = kind; return strict.handle("VERIFY_DIALOG admin", euid: getuid()) }
        for _ in 0..<3 { check(strictScan(stranger) == "FAIL", "counted") }
        limitClock += 299
        check(strictScan(owner) == "FAIL paused", "sealed count and pause")
        custom.failures = 0
        check(strictScan(owner) == "OK", "no limit")
        // Face ID by default: a frontal face authenticates at once; more is asked only when needed.
        var quickDeps = deps
        var records = [ScanRecord]()
        var frames = [DaemonObservation](), last: SequenceCapture?
        let prompts = PromptHUD()
        quickDeps.hud = { _, _, _ in prompts }
        quickDeps.record = { records.append($0) }
        quickDeps.capture = { _, _ in last = SequenceCapture(frames); return last! }
        quickDeps.turn = { a, b in b.nose.x > a.nose.x ? 1 : 0 }
        func quick(_ rows: [DaemonObservation], _ limits: SealLimits = SealLimits()) -> String {
            var d = quickDeps
            d.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: limits) }
            prompts.seen = []
            let warm = DaemonObservation(score: -1, brightness: 100)
            frames = [warm, warm] + rows
            return Daemon(dependencies: d).handle("VERIFY_LOCK", euid: 0)
        }
        func seen(_ score: Float, facing: Bool = true, framed: Bool = false, nose: CGFloat = 0) -> DaemonObservation {
            let face = CGRect(x: 200, y: 150, width: 150, height: 150)
            var row = DaemonObservation(score: score, brightness: 100)
            row.eyes = { facing ? .open : .unknown }
            row.vector = [1, 0]
            row.parallax = ParallaxSample(hull: [], nose: CGPoint(x: nose, y: 0), brightness: 100)
            row.spoof = SpoofReading(glare: 0, rectangles: framed ? [face.insetBy(dx: -30, dy: -30)] : [], face: face,
                                     scene: .shift(.zero))
            return row
        }
        // A face arriving after the old 2.5-second cutoff still needs two clear matches.
        if Config.verifyNoFaceAbortS >= 4 && Config.lockTimeoutS >= 5 {
            var delayed = quickDeps
            var empty = DaemonObservation(score: -1, brightness: 100)
            empty.singleFace = false
            let camera = SequenceCapture(Array(repeating: empty, count: 32) + [seen(0.8), seen(0.8)])
            camera.interval = 0.1
            delayed.capture = { _, _ in camera }
            delayed.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false) }
            check(Daemon(dependencies: delayed).handle("VERIFY_LOCK", euid: 0) == "OK" && camera.rows.isEmpty,
                  "late face accepted only after both matches")
        }
        check(quick([seen(0.8), seen(0.8), seen(0.8)]) == "OK" && last?.rows.count == 1 && prompts.seen.isEmpty,
              "two clear frontal frames, no gesture asked")
        check(records.last?.outcome == "ok" && records.last?.kind == "lock" && records.last?.score == 0.8, "scan recorded")
        check(quick([DaemonObservation](repeating: seen(0.38), count: 6)) == "OK" && last?.rows.count == 2, "a close match holds four frames")
        let turnedAway = [DaemonObservation](repeating: seen(0.8, facing: false), count: 20)
        check(quick(turnedAway) != "OK" && prompts.seen == ["LOOK"], "eyes shut or averted: no match")
        check(quick([seen(0.8), seen(0.8, facing: false), seen(0.8)]) == "OK", "a blink only skips its frame")
        var repeatLimits = SealLimits()
        repeatLimits.quickWindow = 3
        check(SealLimits(repeatLimits.dictionary) == repeatLimits, "quick time is sealed")
        var badQuick = repeatLimits.dictionary
        badQuick["quickWindow"] = 11
        check(SealLimits(badQuick) == nil, "quick time out of range")
        var repeatDeps = quickDeps
        repeatDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: repeatLimits) }
        let repeatDaemon = Daemon(dependencies: repeatDeps)
        let warm = DaemonObservation(score: -1, brightness: 100)
        let strong = seen(0.84)
        func repeatScan(_ candidates: [DaemonObservation], command: String = "VERIFY_LOCK") -> String {
            frames = [warm, warm] + candidates
            return repeatDaemon.handle(command, euid: command == "VERIFY_LOCK" ? 0 : getuid())
        }
        check(repeatScan([strong, strong]) == "OK", "full scan primes quick recognition")
        check(repeatScan([strong, strong, strong, strong]) == "OK" && records.last?.reason.contains("quick-repeat") == true
              && last?.rows.count == 1, "quick recognition consumes exactly three fresh strong frames")
        check(repeatScan([strong, strong]) == "OK" && records.last?.reason.contains("quick-repeat") == false,
              "a quick match never renews the window")
        var unreadableEyes = strong
        unreadableEyes.eyes = { .unreadable }
        check(repeatScan([unreadableEyes, strong, strong]) == "OK" && records.last?.reason.contains("quick-repeat") == false,
              "unreadable attention cannot use quick recognition")
        check(repeatScan([strong, strong], command: "VERIFY_DIALOG admin") == "OK"
              && records.last?.reason.contains("quick-repeat") == false, "admin does not use quick recognition")
        repeatLimits.quickWindow = 1
        check(repeatScan([strong, strong]) == "OK", "short window primed")
        Thread.sleep(forTimeInterval: 1.05)
        check(repeatScan([strong, strong]) == "OK" && records.last?.reason.contains("quick-repeat") == false,
              "quick recognition expires")
        repeatLimits.quickWindow = 2
        check(repeatScan([strong, strong]) == "OK" && records.last?.reason.contains("quick-repeat") == false,
              "policy changes invalidate the reference")
        var eyeLimits = SealLimits()
        eyeLimits.blink = true
        eyeLimits.gaze = true
        check(SealLimits(eyeLimits.dictionary) == eyeLimits && SealLimits().dictionary["blink"] == nil, "legacy and strict seal")
        var invalid = eyeLimits.dictionary
        invalid["gaze"] = 2
        check(SealLimits(invalid) == nil, "invalid gaze flag")
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 20, y: 0)]
        check(Facing.central(corners, CGPoint(x: 10, y: 1)) && !Facing.central(corners, nil)
            && !Facing.central(corners, CGPoint(x: 2, y: 0)), "pupil center, missing and averted")
        var blink = BlinkCheck()
        blink.update(.open, vector: [1,0], now: 0)
        blink.update(.closed, vector: [1,0], now: 0.1)
        check(!blink.sameFace([0,1], threshold: 0.4), "identity continuity")
        blink.update(.unknown, vector: [1,0], now: 0.15)
        blink.update(.open, vector: [1,0], now: 0.2)
        check(!blink.done, "unknown is never a blink")
        blink.update(.closed, vector: [1,0], now: 0.3)
        blink.update(.open, vector: [1,0], now: 1.4)
        check(!blink.done, "stale closure")
        blink.update(.closed, vector: [1,0], now: 1.5)
        blink.update(.open, vector: [1,0], now: 1.6)
        check(blink.done, "open shut open")
        check(quick(Array(repeating: seen(0.8), count: 300), eyeLimits) != "OK" && prompts.seen.contains("BLINK"), "still eyes cannot satisfy blink")
        var blinkDeps = quickDeps
        var shut = seen(0.8)
        shut.eyes = { .closed }
        let open = seen(0.8)
        let blinkCamera = SequenceCapture([open, open, open, shut, open, open])
        blinkCamera.interval = 0.04
        blinkDeps.capture = { _, _ in blinkCamera }
        blinkDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: eyeLimits) }
        check(Daemon(dependencies: blinkDeps).handle("VERIFY_LOCK", euid: 0) == "OK", "blink plus gaze")
        var lax = SealLimits()
        lax.attention = false
        check(quick(turnedAway, lax) == "OK", "attention is a setting")
        check(quick([DaemonObservation](repeating: seen(0.8, framed: true), count: 60)) != "OK" && prompts.seen.prefix(2) == ["LOOK", "TURN"],
              "a face inside a frame has to turn")
        let still = [DaemonObservation](repeating: seen(0.8, framed: true), count: 2)
        let turnedHead = [DaemonObservation](repeating: seen(0.8, framed: true, nose: 1), count: 4)
        check(quick(still + turnedHead) == "OK", "and passes once it does")
        var eyeChecks = 0
        let countedFrames = (still + turnedHead).map { frame in
            var row = frame
            row.eyes = { eyeChecks += 1; return .open }
            return row
        }
        check(quick(countedFrames) == "OK" && eyeChecks > 0 && eyeChecks <= still.count,
              "attention runs before the turn and skips mid-turn frames")
        var blurred = seen(0.8, framed: true)
        blurred.parallax = nil
        check(quick(still + [blurred, blurred] + turnedHead) == "OK", "unreadable frames mid-turn do not start over")
        let hiding = [seen(0.8, framed: true)] + [DaemonObservation](repeating: seen(0.8), count: 60)
        check(quick(hiding) != "OK", "hiding the frame later does not end the question")
        lax.stepUp = false
        check(quick([DaemonObservation](repeating: seen(0.8, framed: true), count: 3), lax) == "OK", "step-up is a setting")
        check(ScanRecord(verb: "VERIFY", dialog: nil, ok: false, reason: "cancelled mismatch best=0.1", seconds: 1).outcome == "cancelled"
            && ScanRecord(verb: "VERIFY", dialog: nil, ok: false, reason: "best=-1.000 frames=70 unclear-face", seconds: 1).outcome == "crowd",
              "outcome names")
        var admin = SealLimits()
        admin.adminTurn = true
        check(quick([seen(0.8), seen(0.8), seen(0.8)], admin) == "OK", "the lock screen stays fast")
        var adminDeps = quickDeps
        adminDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: admin) }
        adminDeps.capture = { _, _ in SequenceCapture([DaemonObservation](repeating: seen(0.8), count: 310)) }
        for (verb, uid) in [("VERIFY_SUDO", uid_t(0)), ("VERIFY_AUTHZ system.privilege.admin\tX", 0), ("VERIFY_TOKEN", getuid()),
                            ("VERIFY_DIALOG admin", getuid())] {
            prompts.seen = []
            check(Daemon(dependencies: adminDeps).handle(verb, euid: uid) == "FAIL" && prompts.seen == ["LOOK", "TURN"] && records.last?.outcome == "turn",
                  "administrator rights ask for a turn")
        }
        check(Daemon(dependencies: adminDeps).handle("VERIFY_DIALOG keychain", euid: getuid()) != "OK", "a keychain dialog too")
        // Two scans of someone else: the next one asks for the turn as well.
        var doubtRows = stranger
        var doubtDeps = quickDeps
        doubtDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false) }
        doubtDeps.capture = { _, _ in SequenceCapture(doubtRows) }
        let doubting = Daemon(dependencies: doubtDeps)
        for _ in 0..<2 { check(doubting.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL", "stranger") }
        doubtRows = [DaemonObservation](repeating: seen(0.8), count: 310)
        prompts.seen = []
        check(doubting.handle("VERIFY_DIALOG admin", euid: getuid()) != "OK" && prompts.seen.contains("TURN"), "doubt asks for a turn")
        // Bad light during that turn does not hide someone else from the count.
        var hidden = doubtDeps
        hidden.now = { 9000 }
        let counted = Daemon(dependencies: hidden)
        doubtRows = stranger
        for _ in 0..<5 { _ = counted.handle("VERIFY_DIALOG admin", euid: getuid()) }
        check(counted.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL paused", "strangers count while a turn is asked")
        // Without a pause the doubt still counts.
        var endless = SealLimits()
        endless.failures = 0
        hidden.now = { 15000 }
        hidden.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: endless) }
        let never = Daemon(dependencies: hidden)
        doubtRows = stranger
        for _ in 0..<6 { check(never.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL", "never paused") }
        doubtRows = [DaemonObservation](repeating: seen(0.8), count: 310)
        prompts.seen = []
        check(never.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL" && prompts.seen.contains("TURN"), "but doubted")
        // A framed picture that never turns counts, unless step-up is off.
        for (stepUp, expected) in [(true, "FAIL paused"), (false, "OK")] {
            var framed = SealLimits()
            framed.stepUp = stepUp
            hidden.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: framed) }
            let picture = Daemon(dependencies: hidden)
            doubtRows = [DaemonObservation](repeating: seen(0.8, facing: stepUp, framed: true), count: 310)
            for _ in 0..<5 { check(picture.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL", "picture") }
            doubtRows = [DaemonObservation](repeating: seen(0.8), count: 5)
            check(picture.handle("VERIFY_DIALOG admin", euid: getuid()) == expected, "pictures and the pause")
        }
        // Running out of time counts as a picture; giving up first, or glare alone, does not.
        final class EndlessCapture: DaemonCapture {
            let row: DaemonObservation
            init(_ row: DaemonObservation) { self.row = row }
            func next() throws -> DaemonObservation? { Thread.sleep(forTimeInterval: 0.033); return row }
            func close() {}
        }
        var once = SealLimits()
        once.failures = 1
        hidden.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: once) }
        var glaring = seen(0.8)
        glaring.spoof?.glare = 0.2
        let started = Date()
        for (row, leaves, counted) in [(seen(0.8, framed: true), false, true), (seen(0.8, framed: true), true, false), (glaring, false, false)] {
            hidden.capture = { _, _ in EndlessCapture(row) }
            let clocked = Daemon(dependencies: hidden)
            let begin = Date()
            check(clocked.handle("VERIFY_LOCK", euid: 0, disconnected: { leaves && Date().timeIntervalSince(begin) > 1 }) == "FAIL", "no turn")
            check((clocked.handle("VERIFY_LOCK", euid: 0, disconnected: { true }) == "FAIL paused") == counted, "what counts as a picture")
        }
        check(Date().timeIntervalSince(started) > 9, "the clock ended two of them")
        // A pause ends, the doubt does not.
        var later: TimeInterval = 30000
        hidden.now = { later }
        hidden.capture = doubtDeps.capture
        hidden.snapshot = doubtDeps.snapshot
        let patientDaemon = Daemon(dependencies: hidden)
        doubtRows = stranger
        for _ in 0..<5 { _ = patientDaemon.handle("VERIFY_DIALOG admin", euid: getuid()) }
        later += 121
        doubtRows = [DaemonObservation](repeating: seen(0.8), count: 310)
        prompts.seen = []
        check(patientDaemon.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL" && prompts.seen.contains("TURN"), "doubt outlives the pause")
        // One lucky frame does not hide the others from the count.
        hidden.now = { 20000 }
        let lucky = Daemon(dependencies: hidden)
        doubtRows = [seen(0.45)] + stranger
        for _ in 0..<5 { _ = lucky.handle("VERIFY_DIALOG admin", euid: getuid()) }
        check(lucky.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL paused", "a lucky frame still counts as someone else")
        // Hovering around the bar is no pause, but the next match has to prove more, however late.
        var hoverClock: TimeInterval = 30000
        hidden.now = { hoverClock }
        let hovering = Daemon(dependencies: hidden)
        doubtRows = (0..<310).map { seen($0 % 2 == 0 ? 0.45 : 0.1) }
        for _ in 0..<6 { check(hovering.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL", "hovering never pauses") }
        hoverClock += 100_000
        doubtRows = [DaemonObservation](repeating: seen(0.8), count: 310)
        prompts.seen = []
        check(hovering.handle("VERIFY_DIALOG admin", euid: getuid()) == "FAIL" && prompts.seen.contains("TURN"), "hovering is remembered")
        // Exposure that only drifts does not hold the first match back.
        var warmup = CaptureWarmup(limit: 8, delta: 1.5)
        _ = warmup.consume(110)
        check(warmup.consume(114) && warmup.finished, "well exposed after two frames")
        warmup = CaptureWarmup(limit: 8, delta: 1.5)
        _ = warmup.consume(10)
        check(!warmup.consume(14), "still dark")
        deps.snapshot = { throw CoreError.invalid("unsealed") }
        check(Daemon(dependencies: deps).handle("VERIFY_LOCK", euid: 0) == "ERR unsealed", "seal required")
        deps.protectedInstall = { false }
        check(
            Daemon(dependencies: deps).handle("VERIFY_SUDO", euid: 0) == "ERR untrusted-install",
            "protected installation")
        deps.protectedInstall = { true }
        deps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false) }
        deps.hud = { _, _, _ in CancelHUD() }
        check(Daemon(dependencies: deps).handle("VERIFY_LOCK", euid: 0) == "CANCEL", "HUD cancellation")
        deps.hud = { _, _, _ in nil }
        let base = ParallaxSample(hull: [], nose: .zero, brightness: 100)
        let turned = ParallaxSample(hull: [], nose: CGPoint(x: 1, y: 0), brightness: 100)
        let baseline = DaemonObservation(score: 0.9, brightness: 100, parallax: base)
        let low = DaemonObservation(score: 0.1, brightness: 100, parallax: turned)
        let high = DaemonObservation(score: 0.9, brightness: 100, parallax: turned)
        // Two warm-up frames are consumed (and never scored) before matching starts.
        let sequence = SequenceCapture([baseline, baseline, baseline, baseline, low, low, low, high, high, high])
        deps.capture = { _, _ in sequence }
        deps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: true) }
        deps.turn = { a, b in b.nose.x > a.nose.x ? 1 : 0 }
        check(
            Daemon(dependencies: deps).handle("VERIFY_LOCK", euid: 0) == "OK",
            "three-frame turn and baseline survives three low scores")
        check(
            Daemon(dependencies: deps).handle("VERIFY_SUDO", euid: 0, disconnected: { true }) == "FAIL",
            "disconnect")
        let expired = RequestBudget(seconds: 0)
        check(expired.cancelled && expired.remaining == 0, "deadline")
        check(
            Helpers.run("/bin/sleep", ["2"], timeout: 0.02, budget: RequestBudget(seconds: 1)) == nil,
            "helper timeout and reap")
        check(
            VerifyClient.timeout(["--lock"]) == (VerifyClient.sealRequiresPeer() ? 45 : 7)
                && VerifyClient.timeout(["--authorization"]) == (VerifyClient.sealRequiresPeer() ? 50 : 12)
                && VerifyClient.timeout(["--sudo"]) == VerifyClient.timeout(["--authorization"])
                && VerifyClient.timeout([]) == 115,
            "client deadlines")
        let approver = Curve25519.Signing.PrivateKey()
        let requester = Curve25519.Signing.PrivateKey()
        let nonce = Data(repeating: 1, count: 32)
        let salt = Data(repeating: 2, count: 32)
        func packet(purpose: UInt8 = 1, expiry: Double = Date().timeIntervalSince1970 + 30) throws -> (
            Data, Data
        ) {
            var timestamp = UInt64(expiry).bigEndian
            let body =
                Data(SHA256.hash(data: nonce + salt)) + approver.publicKey.rawRepresentation
                + requester.publicKey.rawRepresentation + Data([purpose])
                + withUnsafeBytes(of: &timestamp) { Data($0) } + Data(repeating: 0, count: 64)
            let packet = body + (try requester.signature(for: Data("Mugshot.request.v2".utf8) + body))
            return (packet, try approver.signature(for: Data("Mugshot.approve.v2".utf8) + packet))
        }
        let gate = PeerGate(requesterKey: { requester.publicKey.rawRepresentation })
        let valid = try packet()
        func approve(_ gate: PeerGate, _ p: (Data, Data), key: Data? = nil, purpose: UInt8 = 1) -> Bool {
            gate.validate(
                nonce: nonce, salt: salt, packet: p.0, signature: p.1,
                key: key ?? approver.publicKey.rawRepresentation, purpose: purpose)
        }
        check(!approve(gate, valid, key: requester.publicKey.rawRepresentation), "wrong sealed key")
        check(!approve(gate, valid, purpose: 2), "wrong purpose")
        let old = try packet(expiry: Date().timeIntervalSince1970 - 60)
        check(!approve(gate, old), "expired")
        check(!approve(PeerGate(requesterKey: { approver.publicKey.rawRepresentation }), valid), "wrong requester")
        check(!approve(PeerGate(requesterKey: { nil }), valid), "missing requester pin")
        check(approve(gate, valid), "valid approval")
        check(!approve(gate, valid), "replay")
        var corrupt = valid.0
        corrupt[232] ^= 1
        check(!approve(PeerGate(requesterKey: { requester.publicKey.rawRepresentation }), (corrupt, valid.1)), "request signature")
        // Occupy all eight workers with incomplete commands, then check admission control.
        let server = DaemonServer(daemon: daemon)
        var clients = [Int32]()
        for _ in 0..<8 {
            var pair: [Int32] = [0, 0]
            check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "socketpair")
            clients.append(pair[0])
            server.handle(pair[1])
        }
        var ninth: [Int32] = [0, 0]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &ninth) == 0, "ninth socketpair")
        server.handle(ninth[1])
        check(UnixSocket.line(ninth[0], seconds: 1) == "ERR busy", "eight slot limit")
        close(ninth[0])
        clients.forEach { close($0) }
        var pair: [Int32] = [0, 0]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "read deadline socketpair")
        let start = ProcessInfo.processInfo.systemUptime
        check(UnixSocket.line(pair[0], seconds: 0.03) == nil, "read timeout")
        check(ProcessInfo.processInfo.systemUptime - start < 0.2, "read deadline bounded")
        close(pair[0])
        close(pair[1])
        // A closed request must dismiss even when no more camera frames arrive.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: dir) }
            let stub = dir.appendingPathComponent("test-hud")
            let result = dir.appendingPathComponent("test-hud.result")
            try """
            #!/bin/sh
            IFS= read -r event && echo "$event" > "$0.result"
            """.write(to: stub, atomically: true, encoding: .utf8)
            check(chmod(stub.path, 0o700) == 0, "test HUD executable")
            guard let live = DaemonHUD(path: stub.path, lockScreen: false) else { fatalError("stub HUD") }
            var sockets: [Int32] = [-1, -1]
            check(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0, "HUD socketpair")
            let watch = live.watchDisconnect(sockets[1])
            let began = ProcessInfo.processInfo.systemUptime
            close(sockets[0])
            while ProcessInfo.processInfo.systemUptime - began < 0.75 {
                if (try? String(contentsOf: result, encoding: .utf8)) == "QUIT\n" { break }
                Thread.sleep(forTimeInterval: 0.005)
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            check((try? String(contentsOf: result, encoding: .utf8)) == "QUIT\n", "QUIT before camera cleanup")
            print("PASS early HUD dismissal in \(Int(elapsed * 1000)) ms")
            watch?.cancel()
            close(sockets[1])
            live.finish("FAIL")
        }
        // No chooser: the HUD opens at once and names what is asking.
        var contexts = [String?]()
        var helperRuns = 0
        var contextDeps = DaemonDependencies(
            protectedInstall: { true }, snapshot: { DaemonPolicy(enrolled: [[1]], liveness: false) },
            userPolicy: { DaemonPolicy(enrolled: [[1]], liveness: false) }, capture: { _, _ in FakeCapture() },
            turn: { _, _ in 1 }, peer: { _, _, _ in true }, helperDirectory: URL(fileURLWithPath: "/nonexistent"))
        contextDeps.helper = { _, _, _, _ in
            helperRuns += 1
            return Helpers.Result(status: 0, output: "password")
        }
        contextDeps.hud = { _, _, context in
            contexts.append(context)
            return nil
        }
        let contextDaemon = Daemon(dependencies: contextDeps)
        check(contextDaemon.handle("VERIFY_SUDO", euid: 0) == "OK", "sudo scans without a chooser")
        check(contextDaemon.handle("VERIFY_AUTHZ system.preferences\tSettings", euid: 0) == "OK", "authz scans")
        check(helperRuns == 0, "no chooser or Touch ID helper runs")
        check(contexts.count == 2 && contexts[0] == "sudo", "sudo HUD context")
        check(contexts[1]?.contains("Settings") == true, "authorization HUD names the app")
        var authenticated = contextDeps
        var askedRight = ""
        authenticated.alreadyAuthorized = { askedRight = $0; return true }
        authenticated.dialogFace = { true }
        check(Daemon(dependencies: authenticated).handle("VERIFY_AUTHZ system.preferences\tSettings", euid: 0)
                == "FAIL already-authorized" && askedRight == "system.preferences", "no scan after an authentication")
        check(Daemon(dependencies: authenticated).handle("VERIFY_SUDO", euid: 0) == "OK", "sudo is not affected")
        // Sealed peer requirement: runs inside the scan, before SUCCESS, with its own time even on the lock path.
        final class RecordingHUD: DaemonHUDSession {
            var prompts = [String]()
            var finished = ""
            var cancelled: Bool { false }
            func prompt(_ value: String) { prompts.append(value) }
            func finish(_ value: String) { finished = value }
        }
        var peerDeps = DaemonDependencies(
            protectedInstall: { true },
            snapshot: { DaemonPolicy(enrolled: [[1]], liveness: false, peerRequired: true, peerKey: Data(count: 32)) },
            userPolicy: { DaemonPolicy(enrolled: [[1]], liveness: false) }, capture: { _, _ in FakeCapture() },
            turn: { _, _ in 1 }, helper: { _, _, _, _ in Helpers.Result(status: 0, output: "face") },
            peer: { _, _, _ in true }, helperDirectory: URL(fileURLWithPath: "/nonexistent"), hud: { _, _, _ in nil })
        var purposes = [UInt8]()
        var lockRemaining = 0.0
        let hud = RecordingHUD()
        peerDeps.hud = { _, _, _ in hud }
        peerDeps.peer = { _, purpose, budget in
            purposes.append(purpose)
            if purpose == 2 { lockRemaining = budget.remaining }
            return true
        }
        check(Daemon(dependencies: peerDeps).handle("VERIFY_LOCK", euid: 0) == "OK", "peer lock OK")
        check(purposes == [2], "lock peer purpose")
        check(lockRemaining > 30, "lock budget extended for the peer step")
        check(hud.prompts.last == "PEER" && hud.finished == "SUCCESS", "HUD waits for peer before success")
        check(Daemon(dependencies: peerDeps).handle("VERIFY_SUDO", euid: 0) == "OK" && purposes.last == 1, "sudo purpose")
        peerDeps.peer = { _, _, _ in false }
        let denied = RecordingHUD()
        peerDeps.hud = { _, _, _ in denied }
        check(Daemon(dependencies: peerDeps).handle("VERIFY_AUTHZ system.preferences\tSettings", euid: 0) == "FAIL", "peer denial fails")
        check(denied.finished == "FAIL", "a real peer denial keeps its failure prompt")
        for command in ["VERIFY_LOCK", "VERIFY_SUDO", "VERIFY_AUTHZ system.preferences", "VERIFY_DIALOG admin"] {
            let dismissed = RecordingHUD()
            var gone = false
            var external = peerDeps
            external.hud = { _, _, _ in dismissed }
            external.peer = { _, _, _ in gone = true; return false }
            let uid = command.hasPrefix("VERIFY_DIALOG") ? getuid() : 0
            let reply = Daemon(dependencies: external).handle(command, euid: uid, disconnected: { gone })
            check(reply == "FAIL" && dismissed.finished == "QUIT", "external completion silently dismisses " + command)
        }
        check(Daemon(dependencies: peerDeps).handle("VERIFY", euid: getuid()) == "OK", "non-privileged VERIFY skips peer")
        if ProcessInfo.processInfo.environment["FACEID_TEST_HOME"] != nil {
            let log = try String(contentsOf: Config.paths.log, encoding: .utf8)
            check(log.contains("verify -> OK") && log.contains("verify -> FAIL"), "diagnostic outcomes")
            for field in ["score=", "best=", "system.preferences", "euid=", Config.paths.home.path] {
                check(!log.contains(field), "daemon log excludes private fields")
            }
        }
        print("daemon_tests OK")
    }
}
