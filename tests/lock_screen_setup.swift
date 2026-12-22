import SwiftUI

func L(_ key: String) -> String { key }
enum Brand { static let green = Color.green }
enum AppController { static var suppressQuitWarning = false }
enum LockScreenAccessibility {
    static var isTrusted: Bool { false }
    static func request() -> Bool { false }
    static func openSettings() {}
    static var perApp: Bool { false }
}
final class Settings {
    static let shared = Settings()
    var screenUnlockEnabled = false
}
enum LoginPasswordStore {
    static var isConfigured: Bool { false }
    static func verifyAndSave(_ password: String) throws {}
    @discardableResult static func delete() -> Bool { true }
}

@main
struct SetupTests {
    @MainActor static func main() async {
        var camera = true
        var posting = false
        var passwordChecks = 0
        var passwordSaved = false
        var enabled = false
        var pending = false
        var prompts = 0
        var saves = 0
        var rejectPassword = false
        let services = LockScreenSetupFlow.Services(
            cameraGranted: { camera }, requestCamera: { $0(camera) },
            canPostEvents: { posting }, requestEvents: { prompts += 1 },
            passwordConfigured: { passwordChecks += 1; return passwordSaved },
            savePassword: { _ in
                saves += 1
                if rejectPassword { throw NSError(domain: "invalid-password", code: 1) }
                passwordSaved = true
            },
            enable: { enabled = true }, setPending: { pending = $0 }
        )
        let flow = LockScreenSetupFlow(services: services, automaticallyPoll: false)
        flow.start()
        precondition(flow.step == .accessibility && pending && !enabled)
        flow.refresh(); flow.refresh()
        precondition(prompts == 1, "Polling must not reopen System Settings every second")
        posting = true
        flow.refresh()
        precondition(flow.step == .password && !enabled, "Grant must advance without a second Configure click")
        let checks = passwordChecks
        flow.refresh(); flow.refresh()
        precondition(passwordChecks == checks, "Polling a password form must not re-read Keychain")
        rejectPassword = true
        flow.save("dummy-test-password")
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(!enabled && pending && !flow.message.isEmpty && !flow.saving)
        let errorMessage = flow.message
        flow.refresh()
        precondition(flow.message == errorMessage, "Polling must preserve the password error")
        rejectPassword = false
        flow.save("dummy-test-password")
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(flow.step == .done && enabled && !pending && saves == 2)

        enabled = false; posting = false
        let repair = LockScreenSetupFlow(services: services, automaticallyPoll: false)
        repair.start()
        precondition(repair.step == .accessibility)
        repair.stop()
        posting = true
        repair.start()
        precondition(repair.step == .done && enabled, "Restart must preserve the saved password and resume")

        enabled = false; posting = false
        let cancelled = LockScreenSetupFlow(services: services, automaticallyPoll: false)
        cancelled.start(); cancelled.cancel()
        posting = true; cancelled.refresh()
        precondition(!pending && !enabled, "Late permission approval cannot enable a cancelled setup")

        passwordSaved = false
        let revoked = LockScreenSetupFlow(services: services, automaticallyPoll: false)
        revoked.start()
        posting = false
        revoked.save("dummy-test-password")
        precondition(revoked.step == .accessibility && saves == 2 && !enabled)
        revoked.cancel()

        camera = false
        let denied = LockScreenSetupFlow(services: services, automaticallyPoll: false)
        denied.start()
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(denied.step == .camera && !enabled)
        camera = true; posting = true
        denied.refresh()
        precondition(denied.step == .password, "Camera consent granted in Settings must also resume")
        denied.cancel()

        posting = false
        let polling = LockScreenSetupFlow(services: services)
        polling.start()
        precondition(polling.step == .accessibility)
        posting = true
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        precondition(polling.step == .password, "A live grant must advance without a click")
        polling.cancel()
        print("OK: approval, password failure/retry, restart, cancellation and revoked consent")

        // Seal confirmation, untrusted install and abandoned setups.
        var sealCalls = 0, sealOK = false, sealCurrent = false, protected = false
        var deletions = 0, unlockOn = false
        var stored = false
        let sealing = LockScreenSetupFlow.Services(
            cameraGranted: { true }, requestCamera: { $0(true) },
            canPostEvents: { true }, requestEvents: {},
            passwordConfigured: { stored },
            savePassword: { _ in stored = true },
            enable: { unlockOn = true }, setPending: { pending = $0 },
            seal: { reply in sealCalls += 1; reply(sealOK, sealOK ? "" : "cancelled") },
            sealCurrent: { sealCurrent },
            protectedInstall: { protected },
            unlockEnabled: { unlockOn },
            deletePassword: { deletions += 1; stored = false }
        )
        let untrusted = LockScreenSetupFlow(services: sealing, automaticallyPoll: false)
        untrusted.start()
        precondition(untrusted.step == .reinstall && !untrusted.message.isEmpty && !unlockOn,
                     "A user-owned bundle must block lock-screen setup")
        untrusted.cancel()
        precondition(deletions == 1 && !pending, "Abandoning with unlock off must not keep a password")

        protected = true
        let cancelledSeal = LockScreenSetupFlow(services: sealing, automaticallyPoll: false)
        cancelledSeal.start()
        precondition(cancelledSeal.step == .password)
        cancelledSeal.save("dummy-test-password")
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(cancelledSeal.step == .seal && sealCalls == 1 && !unlockOn && pending,
                     "A cancelled seal prompt must leave a Retry step")
        cancelledSeal.refresh(); cancelledSeal.refresh()
        precondition(sealCalls == 1, "Polling must never re-open the administrator prompt")
        sealOK = true
        cancelledSeal.retrySeal()
        precondition(cancelledSeal.step == .done && sealCalls == 2 && unlockOn && !pending)

        unlockOn = false
        let abandoned = LockScreenSetupFlow(services: sealing, automaticallyPoll: false)
        stored = false; sealOK = false
        abandoned.start()
        abandoned.save("dummy-test-password")
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(abandoned.step == .seal && stored)
        let before = deletions
        abandoned.cancel()
        precondition(deletions == before + 1 && !stored, "A password stored by an abandoned setup must be deleted")

        sealCurrent = true; stored = true
        let current = LockScreenSetupFlow(services: sealing, automaticallyPoll: false)
        let calls = sealCalls
        current.start()
        precondition(current.step == .done && sealCalls == calls && unlockOn,
                     "An already current seal must not prompt again")
        let kept = deletions
        current.cancel()
        precondition(deletions == kept, "A finished setup keeps its password")
        print("OK: untrusted install, seal retry, current seal and abandoned setup")
    }
}
