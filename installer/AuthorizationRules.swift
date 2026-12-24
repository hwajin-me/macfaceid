// Pure authorization-database planning: which rights Mugshot may wrap and how.
// No Security framework calls here, so the rules are testable without root.
import Foundation

enum AuthorizationRules {
    static let pluginName = "MugshotAuth"
    static let faceRight = "us.myong.mugshot.authorization.face"
    static let selftestRight = "us.myong.mugshot.authorization.selftest"
    static let originalPrefix = "us.myong.mugshot.authorization.original."

    /// Administrator prompts users meet day to day. Deliberately absent:
    /// - every system.login.* / screensaver / loginwindow right (a mistake there locks the Mac);
    /// - authenticate-admin (also guards config.modify.*, i.e. the authorization database);
    /// - system.preferences.accounts / .security (secure token and FileVault need the real password);
    /// - any rule that extracts the password (checked in `eligibility`).
    static let defaultRights = [
        "system.preferences",
        "system.preferences.datetime",
        "system.preferences.energysaver",
        "system.preferences.network",
        "system.preferences.printing",
        "system.preferences.sharing",
        "system.preferences.softwareupdate",
        "system.preferences.startupdisk",
        "system.preferences.timemachine",
        "system.privilege.admin",
        "system.install.software",
        // System Settings / System Settings-style prompts to approve third-party
        // system extensions (the "kernel wants to..." style OS prompt). Its Apple
        // definition is the shared `authenticate-admin-nonshared` rule, so it wraps
        // only once that rule is a plain admin `user` rule (see eligibility).
        "com.apple.system-extensions.admin",
        // Further administrator prompts people meet often. Each is wrapped only if its definition
        // on this Mac passes `eligibility` (plain admin, no password extraction, no mechanisms).
        "com.apple.desktopservices",                      // Finder: changes in protected folders
        "com.apple.ServiceManagement.blesshelper",        // installing a privileged helper
        "com.apple.backgroundtaskmanagement.manage-daemons", // Login Items & Extensions
        "system.keychain.modify",                         // System keychain changes (not keychain passwords)
        "system.preferences.accessibility",
        "system.preferences.parental-controls",
        "system.services.networkextension.filtering",
        "system.services.networkextension.vpn",
        "com.apple.XType.fontmover.install",
        "com.apple.XType.fontmover.remove",
        "com.apple.installassistant.macos",
        // A sandboxed app saving into a protected place. They delegate to the shared rule, as above.
        "com.apple.app-sandbox.create-symlink",
        "com.apple.app-sandbox.set-attributes",
        "com.apple.app-sandbox.replace-file",
    ]

    /// The administrator `user` rule shared by system-extension approval and other
    /// privileged rights. Wrapping it is safe only while it remains a plain,
    /// non-password-extracting administrator check; uninstall still restores it.
    static let sharedAdminRight = "authenticate-admin-nonshared"

    /// Known names of the shared rule's direct rule wrappers. Eligibility still
    /// validates every definition on this Mac before wrapping it.
    static let sharedAdminRuleRights = [
        "com.apple.system-extensions.admin",
        "com.apple.app-sandbox.create-symlink",
        "com.apple.app-sandbox.set-attributes",
        "com.apple.app-sandbox.replace-file",
        "com.apple.tcc.util.admin",
        "com.apple.system-migration.launch",
        "com.apple.system-migration.cleanup",
    ]

    /// Face ID reaches a delegator of the shared rule only after that rule is an exact
    /// wrapper. Otherwise a wrapper on the delegator could run Face ID twice or leave a
    /// bypass path open for a shared credential rule.
    static func sharedRuleCovers(_ right: String, sharedDefinition: [String: Any]?) -> Bool {
        guard sharedAdminRuleRights.contains(right), let sharedDefinition else { return false }
        if isExactWrapper(sharedDefinition, for: sharedAdminRight) { return true }
        return sharedAdminEligibility(sharedDefinition) == .wrap
    }

    /// Rights wrapped by older builds that are no longer in `defaultRights`; kept in backup scanning and restore.
    static let legacyRights: [String] = [sharedAdminRight]

    static let forbiddenPrefixes = ["system.login.", "loginwindow", "authenticate-session-owner",
                                    "use-login-window-ui", "system.csfde.", "config.", "authenticate-admin-30"]
    static let forbiddenRights: Set<String> = ["authenticate", "authenticate-admin", "system.preferences.accounts",
                                               "system.preferences.security", "is-root", "entitled"]

    static func originalName(for right: String) -> String { originalPrefix + right }

    static var faceDefinition: [String: Any] {
        ["class": "evaluate-mechanisms",
         "mechanisms": ["\(pluginName):admin,privileged"],
         "shared": false,
         "tries": 1,
         "comment": "Mugshot: automatic Face ID scan, no chooser. Any other outcome falls through to the original macOS rule (password or Touch ID)."]
    }

    static var selftestDefinition: [String: Any] {
        ["class": "evaluate-mechanisms",
         "mechanisms": ["\(pluginName):selftest,privileged"],
         "shared": false,
         "tries": 1,
         "comment": "Mugshot: proves the authorization plugin loads. Allows nothing else."]
    }

    static func wrapperDefinition(for right: String) -> [String: Any] {
        ["class": "rule",
         "k-of-n": 1,
         "rule": [faceRight, originalName(for: right)],
         "comment": "Mugshot: Face ID first, then the original macOS rule (\(right)). Remove with: sudo mugshotctl uninstall --authorization"]
    }

    static func isWrapper(_ definition: [String: Any]?, for right: String) -> Bool {
        guard let definition, definition["class"] as? String == "rule",
              let rules = definition["rule"] as? [String] else { return false }
        return rules == [faceRight, originalName(for: right)]
    }

    /// Any rule that still delegates to the face right, even if altered afterwards:
    /// uninstall must restore it and keep the plugin until then.
    static func referencesFaceRight(_ definition: [String: Any]?) -> Bool {
        guard let definition, definition["class"] as? String == "rule" else { return false }
        if let rules = definition["rule"] as? [String] { return rules.contains(faceRight) }
        return definition["rule"] as? String == faceRight
    }

    /// A wrapper exactly as Mugshot writes it: either delegate alone may grant the right.
    static func isExactWrapper(_ definition: [String: Any]?, for right: String) -> Bool {
        isWrapper(definition, for: right) && (definition?["k-of-n"] as? Int) == 1
    }

    enum Eligibility: Equatable {
        case wrap
        case alreadyWrapped
        case skip(String)
    }

    static func eligibility(right: String, definition: [String: Any]?) -> Eligibility {
        if forbiddenRights.contains(right) || forbiddenPrefixes.contains(where: { right.hasPrefix($0) }) {
            return .skip("protected right")
        }
        guard let definition else { return .skip("not defined on this Mac") }
        if isExactWrapper(definition, for: right) { return .alreadyWrapped }
        // Never back up a modified wrapper as if it were the Apple original.
        if isWrapper(definition, for: right) { return .skip("Mugshot wrapper was modified; uninstall, then install again") }
        if right == sharedAdminRight { return sharedAdminEligibility(definition) }
        if sharedAdminRuleRights.contains(right) {
            return sharedAdminRuleEligibility(definition)
        }
        // Only the plain "authenticate as an administrator" shape: anything else
        // (mechanisms, password extraction, session-owner) is left to macOS.
        if let skip = userEligibility(definition) { return skip }
        return .wrap
    }

    /// Same as `eligibility`, but validates a dependent rule's shared delegate
    /// against the macOS database before wrapping the dependent itself.
    static func eligibility(right: String, definition: [String: Any]?,
                            sharedDefinition: [String: Any]?) -> Eligibility {
        guard right != sharedAdminRight else {
            guard let definition else { return .skip("not defined on this Mac") }
            return sharedAdminEligibility(definition)
        }
        // Protected rights, Mugshot's own wrapper (already wrapped) and a modified wrapper are
        // decided first, exactly as for any right: a reinstall must not drop the backup.
        let base = eligibility(right: right, definition: definition)
        guard sharedAdminRuleRights.contains(right), let definition,
              !forbiddenRights.contains(right), !isWrapper(definition, for: right) else { return base }
        return sharedAdminRuleEligibility(definition, sharedDefinition: sharedDefinition)
    }

    /// The shared rule is safe to wrap only as the plain, nonshared administrator
    /// credential check with no password extraction or alternate mechanisms.
    private static func sharedAdminEligibility(_ definition: [String: Any]) -> Eligibility {
        if let skip = userEligibility(definition) { return skip }
        guard definition["shared"] as? Bool == false else { return .skip("shared administrator rule") }
        return .wrap
    }

    /// A rule wrapper may be wrapped only when its sole delegate is the shared
    /// rule. Rights with root/entitlement shortcuts or multiple delegates keep
    /// their native behavior rather than changing those bypass paths.
    private static func sharedAdminRuleEligibility(_ definition: [String: Any],
                                                   sharedDefinition: [String: Any]? = nil) -> Eligibility {
        guard definition["class"] as? String == "rule" else { return .skip("class is not rule") }
        guard let rules = definition["rule"] as? [String], rules == [sharedAdminRight] else {
            return .skip("does not delegate only to shared admin rule")
        }
        guard definition["k-of-n"] as? Int ?? 1 == 1 else { return .skip("custom rule threshold") }
        guard let sharedDefinition else { return .skip("shared admin rule is unavailable") }
        guard sharedAdminEligibility(sharedDefinition) == .wrap else {
            return .skip("shared admin rule is not eligible")
        }
        return .wrap
    }

    private static func userEligibility(_ definition: [String: Any]) -> Eligibility? {
        guard definition["class"] as? String == "user" else { return .skip("class is not user") }
        guard definition["group"] as? String == "admin" else { return .skip("group is not admin") }
        guard definition["authenticate-user"] as? Bool ?? true else { return .skip("does not authenticate") }
        if definition["extract-password"] as? Bool == true { return .skip("needs the password") }
        if definition["password-only"] as? Bool == true { return .skip("password only") }
        if definition["session-owner"] as? Bool == true { return .skip("session owner") }
        if definition["mechanisms"] != nil { return .skip("custom mechanisms") }
        return nil
    }

    /// The stored copy without bookkeeping keys that authd fills in itself.
    static func storedOriginal(_ definition: [String: Any]) -> [String: Any] {
        definition.filter { !["created", "modified", "version"].contains($0.key) }
    }
}
