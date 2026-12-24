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
    /// Frames arrive evenly, however late a busy machine wakes this thread.
    var even = false
    private var clock: TimeInterval?
    var switches = 0
    func switchToBackup() -> Bool { switches += 1; return true }
    var rows: [DaemonObservation]
    /// Decides the frame from what happened so far, once `rows` are gone: no counting of frames
    /// against a clock that a busy machine stretches.
    var scene: (() -> DaemonObservation?)?
    init(_ rows: [DaemonObservation]) { self.rows = rows }
    func next() throws -> DaemonObservation? {
        if interval > 0 { Thread.sleep(forTimeInterval: interval) }
        guard let next = rows.isEmpty ? scene?() : rows.removeFirst() else { return nil }
        var row = next
        if even {
            clock = clock.map { $0 + interval } ?? ProcessInfo.processInfo.systemUptime
            row.arrived = clock
        }
        return row
    }
    func close() {}
}
private final class PromptHUD: DaemonHUDSession {
    var illuminationCount = 1
    var colorCheckEnabled = false
    var displayedTone: (String, TimeInterval)?

    var seen = [String]()
    var acknowledge = true
    var cancelOn: Set<String> = []
    var cancelled: Bool { seen.contains(where: cancelOn.contains) }
    func prompt(_ value: String) {
        if seen.last != value { seen.append(value) }
        if acknowledge && ["AMBER", "MINT", "SKY"].contains(value) {
            displayedTone = (value, ProcessInfo.processInfo.systemUptime)
        }
    }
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
        for mode in ["face", "lock", "system", "keychain", "token"] {
            check(daemon.handle("DIAGNOSE " + mode, euid: getuid()) == "MATCH", "diagnostic result only: " + mode)
        }
        check(daemon.handle("DIAGNOSE admin", euid: getuid()) == "ERR bad-command", "no privileged proxy")
        check(daemon.handle("DIAGNOSE lock", euid: 0) == "ERR forbidden", "diagnostics require the app user")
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
        check(away.handle("DIAGNOSE token", euid: getuid()) == "FAIL not-at-the-mac", "token diagnostic respects idle limit")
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
        check(scans(stranger, 4).last == "FAIL", "four failures before testing")
        rows = owner
        check(limited.handle("DIAGNOSE lock", euid: getuid()) == "MATCH", "lock test matched")
        check(scans(stranger, 1).last == "FAIL" && scans(owner, 1) == ["FAIL paused"], "tests never reset failure limits")
        limitClock += 121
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
        // A restarted engine neither forgets the pause nor takes a longer one from its file.
        var kept: FailureState?
        var keptDeps = limitDeps
        keptDeps.savedFailures = { kept }
        keptDeps.recordFailure = { kept = $2 }
        func restartedScan(_ kind: [DaemonObservation]) -> String {
            rows = kind
            return Daemon(dependencies: keptDeps).handle("VERIFY_DIALOG admin", euid: getuid())
        }
        for _ in 0..<3 { check(restartedScan(stranger) == "FAIL", "counted across restarts") }
        check(restartedScan(owner) == "FAIL paused", "still paused after a restart")
        limitClock += 301
        check(restartedScan(owner) == "OK" && kept == FailureState(), "a match forgets")
        // An engine killed during a scan: what it saw counts. One that ends without a face does not.
        for _ in 0..<3 {
            kept?.open = "killed"
            rows = [DaemonObservation](repeating: DaemonObservation(score: 0, brightness: 100, singleFace: false, anyFace: false), count: 4)
            _ = Daemon(dependencies: keptDeps).handle("VERIFY_DIALOG admin", euid: getuid())
            check(kept?.open == nil, "a scan that ended is closed")
        }
        check(restartedScan(owner) == "FAIL paused", "killing the engine does not hide failures")
        limitClock += 301
        // Another engine, started before, has not seen the failures: it takes the shared count.
        var common = FailureState()
        var twoDeps = keptDeps
        twoDeps.savedFailures = { nil }
        twoDeps.sharedFailures = { _ in common }
        twoDeps.recordFailure = { event, scan, _ in common.apply(event, scan: scan, now: limitClock, limits: custom) }
        let one = Daemon(dependencies: twoDeps), two = Daemon(dependencies: twoDeps)
        func scan(_ engine: Daemon, _ kind: [DaemonObservation]) -> String { rows = kind; return engine.handle("VERIFY_DIALOG admin", euid: getuid()) }
        check([scan(one, stranger), scan(two, stranger), scan(one, stranger)] == ["FAIL", "FAIL", "FAIL"]
              && scan(two, owner) == "FAIL paused", "two engines share one count")
        limitClock += 301
        var recorded = false, events = [FailureEvent]()
        twoDeps.failuresOnRecord = { _ in recorded }
        twoDeps.recordFailure = { event, scan, _ in events.append(event); common.apply(event, scan: scan, now: limitClock, limits: custom) }
        let bound = Daemon(dependencies: twoDeps)
        check(scan(bound, owner) == "FAIL", "no success without its start on record")
        recorded = true
        events = []
        check(scan(bound, owner) == "OK" && events == [.began, .faceMatched], "one start and one end")
        // No camera: a pattern alone can still answer, and has its start on record too.
        events = []
        twoDeps.capture = { _, _ in throw CoreError.invalid("camera") }
        _ = Daemon(dependencies: twoDeps).handle("VERIFY_DIALOG admin", euid: getuid())
        check(events == [.began, .ended], "a scan without a camera starts and ends too")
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
        let dark = DaemonObservation(score: -1, brightness: 10, singleFace: false, anyFace: false)
        let blank = DaemonObservation(score: -1, brightness: 85, singleFace: false, anyFace: false)
        check(quick([dark, dark, blank, dark, dark, seen(0.8), seen(0.8)]) == "OK" && prompts.seen.isEmpty,
              "transient darkness does not trigger fill")
        check(quick([dark, dark, dark, dark, seen(0.8), seen(0.8)]) == "OK" &&
              prompts.seen.isEmpty && last?.rows.isEmpty == true, "fill off by default, still needs two matches")
        func light(_ redBlue: Float, _ green: Float = 0, right: Float? = nil, bg: Float? = 0) -> ReflectedLight {
            ReflectedLight(left: .init(redBlue, green), right: .init(right ?? redBlue, green),
                           background: bg.map { .init($0, 0) })
        }
        func reflect(_ readings: [ReflectedLight]) -> ColorResponse.Step {
            var model = ColorResponse(start: 0, order: ["MINT", "SKY", "AMBER"])
            var step = ColorResponse.Step.waiting
            for (i, tone) in model.order.enumerated() {
                let at = Double(i) * 0.5
                for dt in [0.12, 0.22, 0.34] {
                    step = model.update(now: at + dt, displayed: (tone, at), vector: [1, 0], chroma: readings[i])
                }
                if i < 3 { check(step == .display(model.order[i + 1]), "random order and return") }
            }
            return step
        }
        let mint = light(0.1, 0.04), sky = light(0.04), amber = light(0.18)
        check(reflect([mint, sky, amber, mint]) == .consistent, "both cheeks follow two color axes")
        check(reflect([mint, sky, amber, light(0.15, 0.04)]) == .requireTurn, "return must reproduce first tone")
        check(reflect([mint, mint, mint, mint]) == .requireTurn, "flat response needs turn")
        check(reflect([mint, amber, sky, mint]) == .requireTurn, "wrong order needs turn")
        check(reflect([light(0.1), sky, amber, light(0.1)]) == .requireTurn, "no green response")
        check(reflect([mint, light(0.04, right: 0.1), light(0.18, right: 0.1), mint]) == .requireTurn,
              "one responsive cheek is insufficient")
        check(reflect([mint, light(0.04, bg: 0.04), light(0.18, bg: 0.18), mint]) == .requireTurn,
              "global color cast is not localized reflection")
        let noBG = light(0.1, 0.04, bg: nil)
        check(reflect([noBG, sky, amber, noBG]) == .requireTurn, "no continuous background reference")
        let globalMint = ReflectedLight(left: mint.left, right: mint.right, background: .init(0, 0.04))
        check(reflect([globalMint, sky, amber, globalMint]) == .requireTurn, "global green cast")
        let uneven = ReflectedLight(left: mint.left, right: .init(0.1, 0.007), background: .zero)
        check(reflect([uneven, sky, amber, uneven]) == .requireTurn, "unbalanced mint reflection")
        check(ReflectedLight.stable([mint, mint, sky]) == nil, "unstable samples need turn")
        var repeated = ColorResponse(start: 0, order: ["MINT", "SKY", "AMBER"])
        for now in [0.31, 0.35, 0.42] {
            check(repeated.update(now: now, displayed: ("MINT", 0), vector: [1], chroma: mint,
                                  arrived: 0.31) == .waiting, "a frame timestamp counts once")
        }
        check(repeated.update(now: 0.44, displayed: ("MINT", 0), vector: [-1], chroma: mint) == .requireTurn,
              "identity continuity throughout challenge")
        var stuckMedia = ColorResponse(start: 0, order: ["AMBER", "MINT", "SKY"])
        for now in [0.12, 0.23, 0.35] {
            check(stuckMedia.update(now: now, displayed: ("AMBER", 0), vector: [1], chroma: amber,
                                    arrived: now, presentationTime: 42) == .waiting, "same sensor frame cannot count twice")
        }
        check(stuckMedia.update(now: 0.4, displayed: ("AMBER", 0), vector: [1], chroma: amber,
                                presentationTime: .nan) == .requireTurn, "invalid media time")
        var silent = ColorResponse(start: 0)
        check(silent.update(now: 1, displayed: nil, vector: [], chroma: nil) == .requireTurn,
              "missing HUD confirmation needs turn")
        var delayedTone = ColorResponse(start: 0, order: ["AMBER", "SKY", "MINT"])
        check(delayedTone.update(now: 0.43, displayed: ("AMBER", 0), vector: [1], chroma: mint,
                                 arrived: 0.05) == .waiting, "inference delay never ages an early sample into a valid one")
        var litDeps = quickDeps
        prompts.colorCheckEnabled = true
        var lit = seen(0.8)
        lit.cheekChroma = { ["AMBER": amber, "MINT": mint, "SKY": sky][prompts.displayedTone?.0 ?? ""] }
        let litCamera = SequenceCapture([blank, blank, dark, dark, dark] + Array(repeating: lit, count: 60))
        litCamera.interval = 0.05
        litDeps.capture = { _, _ in litCamera }
        check(Daemon(dependencies: litDeps).handle("VERIFY_LOCK", euid: 0) == "OK"
              && prompts.seen.first == "FILL" && prompts.seen.last == "NEUTRAL"
              && prompts.seen.count == 6 && prompts.seen[1] == prompts.seen[4]
              && Set(prompts.seen) == Set(["FILL", "AMBER", "MINT", "SKY", "NEUTRAL"]),
              "dark scan runs all three synchronized tones before normal matching")
        prompts.seen = []
        prompts.illuminationCount = 2
        let routes = SequenceCapture([blank, blank])
        // Dark until the second camera has the second display.
        routes.scene = { prompts.seen.filter { $0 == "DISPLAY 1" }.count < 2 ? dark : lit }
        routes.interval = 0.05
        litDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, backupCamera: "fixture") }
        litDeps.capture = { _, _ in routes }
        check(Daemon(dependencies: litDeps).handle("VERIFY_SUDO", euid: 0) == "OK"
              && routes.switches == 1 && Array(prompts.seen.prefix(4)) == ["FILL", "DISPLAY 1", "DISPLAY 0", "DISPLAY 1"],
              "primary display first for both authorized cameras")
        prompts.illuminationCount = 1
        func interruptColorScan(_ tail: [DaemonObservation], cancelOn: Set<String>, disconnect: Bool = false) -> String {
            prompts.seen = []
            prompts.displayedTone = nil
            prompts.cancelOn = cancelOn
            let sequence = SequenceCapture([blank, blank, dark, dark, dark] + tail)
            sequence.interval = 0.05
            litDeps.capture = { _, _ in sequence }
            return Daemon(dependencies: litDeps).handle("VERIFY_SUDO", euid: 0,
                disconnected: { disconnect && prompts.displayedTone != nil })
        }
        let held = Array(repeating: lit, count: 45)
        check(interruptColorScan(held, cancelOn: ["AMBER", "MINT", "SKY"]) == "CANCEL",
              "cancel during color challenge")
        check(interruptColorScan(held, cancelOn: [], disconnect: true) != "OK" && prompts.displayedTone != nil,
              "disconnect during color challenge")
        let interruptedFace = Array(repeating: lit, count: 12) + [blank] + held
        check(interruptColorScan(interruptedFace, cancelOn: ["TURN"]) == "CANCEL" && prompts.seen.contains("LOOK"),
              "face gap requires a fresh turn")
        prompts.acknowledge = false
        check(interruptColorScan(held, cancelOn: ["TURN"]) == "CANCEL" && prompts.seen.contains("NEUTRAL"),
              "missing tone confirmation requires turn")
        prompts.cancelOn = []
        prompts.acknowledge = true
        prompts.colorCheckEnabled = false
        let patch = BGRImage(width: 80, height: 80, pixels: Array(repeating: [UInt8(60), 90, 100], count: 6400).flatMap { $0 })
        let frontal = FaceRow(values: [0, 0, 80, 80, 20, 24, 60, 24, 40, 40, 24, 60, 56, 60, 1])
        let measured = LowLight.chroma(patch, face: frontal)
        check(measured?.left.x == 0.25 && measured?.right.x == 0.25, "raw BGR cheek sampling")
        var clipped = patch
        for y in 0..<80 {
            for x in 0..<40 { clipped.pixels[(y * 80 + x) * 3 + 1] = 255 }
        }
        check(LowLight.chroma(clipped, face: frontal) == nil, "clipped green on one cheek rejected")
        let pixels = BGRImage(width: 1, height: 1, pixels: [0, 32, 255])
        check(LowLight.adjust(pixels, mean: 20).pixels == [0, 60, 255] &&
              LowLight.adjust(pixels, mean: 60).pixels == pixels.pixels &&
              LowLight.adjust(pixels, mean: 0).pixels == pixels.pixels, "bounded shadow lift")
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
        frames = [warm, warm, strong, strong]
        check(repeatDaemon.handle("DIAGNOSE lock", euid: getuid()) == "MATCH" && records.last?.kind == "test",
              "diagnostic scan is not an unlock")
        frames = [warm, warm, strong, strong]
        check(repeatDaemon.handle("VERIFY_LOCK", euid: getuid()) == "OK" && records.last?.reason.contains("quick-repeat") == false,
              "diagnostic must not prime the user's quick unlock")
        var learned = 0
        var sample = strong
        sample.learn = { learned += 1 }
        frames = [warm, warm, sample, sample]
        check(repeatDaemon.handle("DIAGNOSE lock", euid: getuid()) == "MATCH" && learned == 0
              && records.last?.dialog == "lock", "test mode retained without learning")
        frames = [warm, warm, strong, strong, strong]
        check(repeatDaemon.handle("VERIFY_LOCK", euid: getuid()) == "OK"
              && records.last?.reason.contains("quick-repeat") == true, "test preserves an existing quick unlock")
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
        func aperture(_ left: Double, _ right: Double, centered: Bool = true) -> Facing.Eyes {
            Facing.classify(left: left, right: right, centered: centered, strict: true)
        }
        check(aperture(0.13, 0.14) == .transition && aperture(0.11, 0.15) == .transition,
              "small bilateral lid delay is transitional")
        check(aperture(0.09, 0.30) == .unknown && aperture(0.24, 0.22, centered: false) == .unknown,
              "wink or averted gaze is not a transition")
        check(aperture(0.11, 0.11) == .closed && aperture(0.15, 0.15) == .open &&
              aperture(.nan, 0.09) == .unknown, "strict endpoints and invalid measurements")
        func completes(_ series: [(Facing.Eyes, Double)]) -> Bool {
            var check = BlinkCheck()
            for (eyes, time) in series {
                check.update(eyes, vector: [1,0], now: time)
            }
            return check.done
        }
        for fps in [15.0, 24, 30, 60] {
            let step = 1 / fps
            check(completes([(.open, 0), (.transition, step), (.closed, 2 * step),
                             (.transition, 3 * step), (.open, 4 * step)]), "natural blink at \(fps) fps")
        }
        check(!completes([(.open, 0), (.transition, 0.04), (.open, 0.08)]), "partial squint")
        check(!completes([(.open, 0), (.transition, 0.04), (.closed, 0.24), (.open, 0.30)]),
              "lengthy ambiguous closure")
        check(!completes([(.open, 0), (.closed, 0.03), (.unreadable, 0.07), (.open, 0.1)]),
              "missing landmarks break continuity")
        check(aperture(0.145, 0.175) == .transition && aperture(0.175, 0.145) == .transition,
              "slight bilateral asymmetry is tracked in both directions")
        check(aperture(0.12, 0.14) == .transition && aperture(0.10, 0.19) == .unknown,
              "narrow intermediate aperture and wink remain distinct")
        for epoch in [0.0, 123.4, 12345.6, 1234567.89] {
            func at(_ series: [(Facing.Eyes, Double)]) -> Bool {
                completes(series.map { ($0.0, epoch + $0.1 / 1000) })
            }
            for ms in [14.0, 15, 16] {
                check(at([(.open, 0), (.closed, 100), (.open, 100 + ms)]) == (ms >= 15), "minimum closure")
            }
            for ms in [159.0, 160, 161] {
                check(at([(.open, 0), (.transition, 50), (.closed, 50 + ms), (.open, 320)]) == (ms <= 160),
                      "closing boundary independent of epoch")
            }
            for ms in [279.0, 280, 281] {
                check(at([(.open, 0), (.closed, 50), (.transition, 100), (.transition, 230), (.open, 100 + ms)])
                      == (ms <= 280), "bounded slow reopening")
            }
            for ms in [449.0, 450, 451] {
                check(at([(.open, 0), (.closed, ms), (.open, ms + 100)]) == (ms <= 450), "camera gap")
            }
            for ms in [799.0, 800, 801] {
                check(at([(.open, 0), (.closed, 100), (.closed, 400), (.closed, 700), (.open, 100 + ms)])
                      == (ms <= 800), "maximum closure with continuous samples")
            }
        }
        let finished: [(Facing.Eyes, Double)] = [(.open, 0), (.closed, 0.1), (.open, 0.2)]
        check(completes(finished + [(.unreadable, 0.25), (.open, 0.35)]), "one short dropout after blink")
        check(!completes(finished + [(.unknown, 0.25), (.open, 0.351)]), "recovery deadline")
        check(!completes(finished + [(.unknown, 0.22), (.unknown, 0.25), (.open, 0.3)]), "no sustained dropout")
        // Sweep camera phase relative to the blink. Never infer an uncaptured closure.
        for fps in [15, 24, 30, 60] {
            for phase in 0..<100 {
                var sampled = BlinkCheck()
                for i in 0..<fps {
                    let ms = (Double(i) + Double(phase) / 100) * 1000 / Double(fps)
                    let ratio: Double
                    if ms < 300 || ms >= 430 { ratio = 0.25 }
                    else if ms >= 340 && ms < 390 { ratio = 0.08 }
                    else { ratio = 0.135 }
                    sampled.update(aperture(ratio, ratio), vector: [1], now: ms / 1000)
                }
                if !sampled.done {
                    check(fps == 15 && sampled.slowHint, "low cadence requests slower blink")
                    for i in 0..<8 {
                        let t = (Double(i) + Double(phase) / 100) / Double(fps)
                        sampled.update((0.10..<0.24).contains(t) ? .closed : .open, vector: [1], now: 1 + t)
                    }
                    check(sampled.done, "guided repeat captured across phases")
                }
            }
        }
        var sensorBlink = BlinkCheck()
        sensorBlink.update(.open, vector: [1], now: 1, presentationTime: 20)
        sensorBlink.update(.closed, vector: [1], now: 1.12, presentationTime: 20.05)
        sensorBlink.update(.open, vector: [1], now: 1.13, presentationTime: 20.1)
        check(sensorBlink.done, "sensor time survives uneven processing delays")
        sensorBlink = BlinkCheck()
        sensorBlink.update(.open, vector: [1], now: 1, presentationTime: 20)
        sensorBlink.update(.closed, vector: [1], now: 1.1, presentationTime: 20.1)
        sensorBlink.update(.open, vector: [1], now: 1.2, presentationTime: 20.1)
        check(!sensorBlink.done, "duplicate sensor timestamp")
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
        blinkCamera.even = true
        blinkDeps.capture = { _, _ in blinkCamera }
        blinkDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: false, limits: eyeLimits) }
        check(Daemon(dependencies: blinkDeps).handle("VERIFY_LOCK", euid: 0) == "OK", "blink plus gaze")
        func followupBlink(_ extra: [DaemonObservation]) -> Bool {
            let sequence = SequenceCapture([open, open, open, shut, open] + extra)
            sequence.interval = 0.035
            sequence.even = true
            var fixture = blinkDeps
            fixture.capture = { _, _ in sequence }
            return Daemon(dependencies: fixture).handle("VERIFY_LOCK", euid: 0) == "OK" && sequence.rows.isEmpty
        }
        var missed = open
        missed.eyes = { .unknown }
        check(followupBlink([missed, open]), "no credit for unknown frame, then a verified open")
        var scoreDip = open
        scoreDip.score = 0.2
        check(followupBlink([scoreDip, open, open]), "brief same-face dip requires two fresh matches")
        var halfway = open
        halfway.eyes = { .transition }
        var blinkWithoutDepth = shut
        blinkWithoutDepth.parallax = nil
        let headMotion = Array(repeating: seen(0.8, nose: 1), count: 3)
        let combined = SequenceCapture([open, open, open, halfway, blinkWithoutDepth, halfway, open] + headMotion)
        combined.interval = 0.04
        combined.even = true
        prompts.seen = []
        blinkDeps.capture = { _, _ in combined }
        blinkDeps.snapshot = { DaemonPolicy(enrolled: [[1]], liveness: true, limits: eyeLimits) }
        check(Daemon(dependencies: blinkDeps).handle("VERIFY_LOCK", euid: 0) == "OK" && combined.rows.isEmpty
              && prompts.seen.contains("BLINK") && prompts.seen.contains("TURN"),
              "blink and gaze remain mandatory before three head-turn observations")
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
        // A request that waits for the scan starting a pause does not get a scan of its own.
        var waiting = doubtDeps
        waiting.now = { 9500 }
        waiting.snapshot = {
            var limits = SealLimits()
            limits.failures = 1
            return DaemonPolicy(enrolled: [[1]], liveness: false, limits: limits)
        }
        let scanning = DispatchSemaphore(value: 0), answered = DispatchSemaphore(value: 0)
        var opened = 0
        waiting.capture = { _, _ in
            opened += 1
            if opened > 1 { return SequenceCapture([DaemonObservation](repeating: seen(0.8), count: 310)) }
            scanning.signal()
            Thread.sleep(forTimeInterval: 0.3)
            return SequenceCapture(stranger)
        }
        let line = Daemon(dependencies: waiting)
        var first = ""
        Thread { first = line.handle("VERIFY_DIALOG admin", euid: getuid()); answered.signal() }.start()
        scanning.wait()
        let second = line.handle("VERIFY_DIALOG admin", euid: getuid())
        answered.wait()
        check(first == "FAIL" && second == "FAIL paused" && opened == 1, "a pause also stops the request already waiting: \(first), \(second)")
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
        check(warmup.consume(125), "well exposed first frame retained")
        warmup = CaptureWarmup(limit: 8, delta: 1.5)
        check(!warmup.consume(90), "wait for exposure drift")
        check(warmup.consume(94) && warmup.finished, "well exposed after two frames")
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
        let clicked = PromptHUD()
        clicked.cancelOn = ["PEER"]
        var endedByClick = false
        var clickDeps = peerDeps
        clickDeps.hud = { _, _, _ in clicked }
        clickDeps.peer = { _, _, budget in endedByClick = budget.cancelled; return false }
        check(Daemon(dependencies: clickDeps).handle("VERIFY_SUDO", euid: 0) == "CANCEL" && endedByClick,
              "a click on the notch ends the wait for the other Mac")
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
