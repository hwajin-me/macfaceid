import Foundation
import LocalAuthentication

private final class TestContext: LAContext, @unchecked Sendable {
    var reply: ((Bool, Error?) -> Void)?
    var invalidated = false

    override func evaluatePolicy(_ policy: LAPolicy, localizedReason: String,
                                 reply: @escaping (Bool, Error?) -> Void) {
        precondition(policy == .deviceOwnerAuthentication)
        self.reply = reply
    }

    override func invalidate() { invalidated = true }
}

@main struct SettingsPolicyTests {
    static func peerRequestLifecycle() {
        var discovery = PeerDiscoveryWait()
        let first = Data(repeating: 1, count: 32), next = Data(repeating: 2, count: 32)
        let original = discovery.reserve(first)!
        precondition(discovery.reserve(next) == nil && discovery.busy)
        discovery.cancel(next)
        precondition(discovery.claim(original) && !discovery.busy)
        precondition(!discovery.claim(original))
        let cancelled = discovery.reserve(first)!
        discovery.cancel(first)
        let replacement = discovery.reserve(first)!
        precondition(!discovery.claim(cancelled) && discovery.claim(replacement))
        let stopped = discovery.reserve(next)!
        discovery.cancel()
        precondition(!discovery.claim(stopped) && !discovery.busy)

        var starts = 0, answers: [Bool] = []
        let engine = PeerConnectionCallbacks(onStarted: { starts += 1 }, reply: { answers.append($0) })
        precondition(engine.admitted(false) == nil)
        precondition(answers == [false] && starts == 0)
        var pairing = true
        let pair = PeerConnectionCallbacks(onStarted: nil, reply: { ok in
            precondition(!ok)
            pairing = false
        })
        precondition(pair.admitted(false) == nil && !pairing)
        let accepted = engine.admitted(true)!
        precondition(answers == [false] && starts == 0)
        accepted.onStarted?()
        accepted.reply(false)
        precondition(answers == [false, false] && starts == 1)
        print("PASS peer discovery ownership, late cancellation and rejected connection cleanup")
    }

    @MainActor static func authenticationLifecycle() async {
        var contexts: [TestContext] = []
        let authentication = SettingsAuthentication {
            let context = TestContext()
            contexts.append(context)
            return context
        }
        var replies = 0
        authentication.evaluate("Library") { _, _ in preconditionFailure("Cancelled reply") }
        authentication.evaluate("Duplicate") { _, _ in preconditionFailure("Duplicate request") }
        precondition(contexts.count == 1 && authentication.pending)
        contexts[0].reply?(true, nil)
        NotificationCenter.default.post(name: .mugshotSessionInactive, object: nil)
        precondition(contexts[0].invalidated && !authentication.pending)
        authentication.evaluate("Profile") { _, _ in preconditionFailure("Dismissed reply") }
        NotificationCenter.default.post(name: .mugshotSettingsDismissed, object: nil)
        precondition(contexts[1].invalidated && !authentication.pending)
        authentication.evaluate("New profile") { granted, _ in
            precondition(granted)
            replies += 1
        }
        contexts[1].reply?(true, nil)
        contexts[2].reply?(true, nil)
        contexts[2].reply?(true, nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        precondition(replies == 1 && !authentication.pending)
        print("PASS Apple authentication cancellation, stale replies and single completion")
    }

    @MainActor static func main() async {
        peerRequestLifecycle()
        await authenticationLifecycle()
        var sheet = TrackpadSheetActivity()
        for _ in 0..<3 {
            precondition(!sheet.resume(key: false, active: true, onConsole: true))
            precondition(!sheet.resume(key: true, active: false, onConsole: true))
            precondition(!sheet.resume(key: true, active: true, onConsole: false))
            precondition(sheet.resume(key: true, active: true, onConsole: true))
            precondition(!sheet.resume(key: true, active: true, onConsole: true))
            precondition(sheet.pause())
            precondition(!sheet.pause())
        }
        precondition(sheet.resume(key: true, active: true, onConsole: true))
        precondition(sheet.pause(closing: true))
        precondition(!sheet.resume(key: true, active: true, onConsole: true))
        print("PASS trackpad sheet focus, repeat sessions and late activation after close")
        typealias Policy = SettingsPolicy
        typealias Path = SettingsPolicy.ApprovalPath
        for term in ["backup", "primary", "기본", "보조"] {
            precondition(Policy.cameraTerms.contains(term))
        }
        for installed in [false, true] {
            for ready in [false, true] {
                for mode in ["off", "together", "face-first", "touchid-first"] {
                    let usesFace = installed && mode != "off"
                    precondition(Path.sudo(installed: installed, mode: mode).usesFace == usesFace)
                    precondition(Path.admin(installed: installed, mode: mode).usesFace == usesFace)
                    let status = Policy.sudoStatus(installed: installed, mode: mode, ready: ready)
                    precondition((status == "home.terminal.on") == (ready && usesFace))
                    if installed && mode == "off" { precondition(status == "ui.off") }
                }
                for saved in [false, true] {
                    let lock = Path.lock(enabled: installed, access: ready, password: saved)
                    precondition(lock.usesFace == (installed && ready && saved))
                }
            }
        }
        let removed: [String: Any] = ["peerRequired": false, "otherSetting": "older"]
        let paired: [String: Any] = ["peerRequired": true, "peerKey": "sample"]
        precondition(Policy.peerChangeApplied("", written: true, entry: removed))
        precondition(!Policy.peerChangeApplied("", written: false, entry: removed))
        precondition(!Policy.peerChangeApplied("", written: true, entry: nil))
        precondition(!Policy.peerChangeApplied("", written: true, entry: [:]))
        precondition(!Policy.peerChangeApplied("", written: true, entry: paired))
        precondition(Policy.peerChangeApplied("sample", written: true, entry: paired))
        precondition(!Policy.peerChangeApplied("other", written: true, entry: paired))
        func destination(_ query: String) -> Policy.FaceDestination {
            Policy.faceDestination(query, data: [], security: [], recognition: ["인식", "recognition"])
        }
        for q in ["얼굴 인식 기록", "인식 기록", "Face Recognition History", "camera privacy"] {
            precondition(destination(q) == .data)
        }
        precondition(destination("얼굴 인식 시선") == .security)
        precondition(destination("recognition blink") == .security)
        precondition(destination("보조 카메라") == .recognition)
        precondition(destination("confidence") == .recognition)
        precondition(destination("얼굴 정확도") == .recognition)
        precondition(destination("confidence history") == .data)
        precondition(destination("얼굴 등록") == .faces)
        for enabled in [false, true] {
            for browser in [false, true] {
                for listener in [false, true] {
                    let status = Policy.incomingStatus(enabled: enabled, browsing: browser,
                                                       listening: listener, failure: nil)
                    precondition((status == "ui.ready-local") == (enabled && browser && listener))
                    if !enabled { precondition(status == "ui.off") }
                }
            }
        }
        precondition(Policy.incomingStatus(enabled: true, browsing: true, listening: true,
                                           failure: "failed") == "failed")
        var cycle = DiagnosticCycle()
        let pending = cycle.beginRefresh()
        cycle.cancel()
        precondition(!cycle.refreshing && !cycle.acceptRefresh(pending))
        let current = cycle.beginRefresh()
        precondition(!cycle.acceptRefresh(pending) && cycle.refreshing)
        precondition(cycle.acceptRefresh(current) && !cycle.refreshing)
        precondition(!cycle.acceptRefresh(current))
        cycle.cancel()
        precondition(cycle.generation != current)
        let initial = cycle.beginRefresh()
        precondition(!cycle.requestUpdate(running: false) && cycle.refreshPending)
        precondition(cycle.acceptRefresh(initial) && cycle.refreshPending)
        let updated = cycle.beginRefresh()
        precondition(cycle.acceptRefresh(updated) && !cycle.refreshPending)
        for _ in 0..<10 { precondition(!cycle.requestUpdate(running: true)) }
        precondition(cycle.refreshPending && cycle.generation == updated)
        let afterProbe = cycle.beginRefresh()
        precondition(!cycle.refreshPending && cycle.acceptRefresh(afterProbe))
        precondition(!cycle.requestUpdate(running: true))
        cycle.cancel()
        precondition(!cycle.refreshPending && cycle.requestUpdate(running: false))
        print("PASS peer changes, incoming readiness, search routing and diagnostic event ordering")
    }
}
