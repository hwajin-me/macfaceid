import Foundation

@main struct FeaturePolicyTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func attention(_ state: FeatureState) -> Bool { if case .attention = state { return true } else { return false } }
    static func main() {
        // Nothing set up: choices, not faults, and nothing to put back.
        let fresh = FeatureFacts()
        check(Feature.allCases.allSatisfy { !attention(fresh.state($0)) }, "a fresh install has no faults")
        check(fresh.installedParts.isEmpty && fresh.parts(for: .safetyGuard).isEmpty, "nothing to reinstall")
        check(fresh.action(.token) == nil && fresh.state(.token) == .unavailable, "no token in this build")

        // Everything on and working.
        var all = FeatureFacts()
        (all.sudo, all.admin, all.tokenAvailable, all.token) = (true, true, true, true)
        (all.touchID, all.reattachWanted, all.reattachApplied) = (true, true, true)
        (all.keychain, all.system, all.lock, all.shape, all.path) = (true, true, true, true, true)
        (all.backupSet, all.backupFound, all.standby, all.conditionsUsed) = (true, true, true, true)
        (all.helperEnabled, all.helperAnswers, all.safetyGuard, all.sealNeeded) = (true, true, true, true)
        (all.peers, all.cloud, all.login) = (true, true, true)
        for feature in Feature.allCases { check(all.state(feature) == .ok, "\(feature) works") }
        for feature in [Feature.sudo, .admin, .token, .helper, .safetyGuard] {
            check(all.action(feature) == .reinstall, "\(feature) can be reinstalled while it works")
        }
        check(all.installedParts == [.sudoAndAdmin, .token], "one confirmation for sudo and dialogs")

        // Each fault shows at its own feature.
        func broken(_ feature: Feature, _ change: (inout FeatureFacts) -> Void) {
            var facts = all
            change(&facts)
            check(attention(facts.state(feature)), "\(feature) shows its fault")
        }
        broken(.engine) { $0.engineAnswers = false }
        broken(.models) { $0.modelsPass = false }
        broken(.camera) { $0.cameraGranted = false }
        broken(.camera) { $0.cameraFound = false }
        broken(.backupCamera) { $0.backupFound = false }
        broken(.faces) { $0.enrolled = false }
        broken(.notch) { $0.hudInstalled = false }
        broken(.sudo) { $0.sudoCurrent = false }
        broken(.admin) { $0.adminCurrent = false }
        broken(.reattach) { $0.reattachApplied = false }
        broken(.shape) { $0.trackpads = 0 }
        broken(.path) { $0.trackpads = 0 }
        broken(.app) { $0.protected = false }
        broken(.helper) { $0.helperAnswers = false }
        broken(.safetyGuard) { $0.safetyGuard = false }
        broken(.seal) { $0.sealed = false }
        broken(.seal) { $0.sealOutdated = true }
        broken(.conditions) { $0.allowed = false }
        for feature in [Feature.keychain, .system, .lock, .password] { broken(feature) { $0.password = false } }
        for feature in [Feature.keychain, .system, .accessibility] { broken(feature) { $0.accessibility = false } }
        broken(.lock) { $0.lockAccess = false }
        // The smart card alone never installs the guard: nothing is missing.
        var card = FeatureFacts()
        card.token = true
        check(card.state(.safetyGuard) == .off && card.parts(for: .safetyGuard).isEmpty && card.action(.safetyGuard) != .reinstall, "no guard for the smart card")
        // Face ID before the dialog opens types nothing: only filling an open dialog does.
        for together in [false, true] {
            var dialogs = FeatureFacts()
            (dialogs.admin, dialogs.adminTogether, dialogs.accessibility, dialogs.password) = (true, together, false, false)
            check(attention(dialogs.state(.accessibility)) == together && attention(dialogs.state(.password)) == together,
                  "typing access is needed only to fill dialogs")
        }
        // The engine refuses all of these without a valid seal or a protected app.
        for feature in [Feature.sudo, .admin, .keychain, .system, .token, .shape, .path, .lock] {
            broken(feature) { $0.sealed = false }
            broken(feature) { $0.protected = false }
        }

        // Paused on purpose: the stopped engine is not a fault, and restarting would not help.
        var paused = all
        (paused.allowed, paused.engineAnswers) = (false, false)
        check(paused.state(.engine) == .off && paused.action(.engine) == .open("conditions"), "paused by conditions")

        // Repairs never turn on what is off.
        for sudo in [false, true] { for admin in [false, true] { for token in [false, true] {
            var facts = FeatureFacts()
            (facts.sudo, facts.admin, facts.token) = (sudo, admin, token)
            let parts = facts.installedParts
            check(parts.contains(.token) == token, "token")
            check((parts.contains(.sudo) || parts.contains(.sudoAndAdmin)) == sudo, "sudo")
            check((parts.contains(.admin) || parts.contains(.sudoAndAdmin)) == admin, "administrator prompts")
        } } }
        var touch = FeatureFacts()
        check(touch.action(.touchID) == .install, "Touch ID can be added")
        touch.touchIDSensor = false
        check(touch.action(.touchID) == nil && touch.state(.touchID) == .unavailable, "not without a sensor")
        print("OK: feature checks")
    }
}
