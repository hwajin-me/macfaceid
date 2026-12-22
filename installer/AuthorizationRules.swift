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
    ]

    /// Wrapped by earlier builds: never wrapped again (a shared rule that many rights
    /// delegate to), but still restored by uninstall.
    static let legacyRights = ["authenticate-admin-nonshared"]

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
        // Only the plain "authenticate as an administrator" shape: anything else
        // (mechanisms, password extraction, session-owner) is left to macOS.
        guard definition["class"] as? String == "user" else { return .skip("class is not user") }
        guard definition["group"] as? String == "admin" else { return .skip("group is not admin") }
        guard definition["authenticate-user"] as? Bool ?? true else { return .skip("does not authenticate") }
        if definition["extract-password"] as? Bool == true { return .skip("needs the password") }
        if definition["password-only"] as? Bool == true { return .skip("password only") }
        if definition["session-owner"] as? Bool == true { return .skip("session owner") }
        if definition["mechanisms"] != nil { return .skip("custom mechanisms") }
        return .wrap
    }

    /// The stored copy without bookkeeping keys that authd fills in itself.
    static func storedOriginal(_ definition: [String: Any]) -> [String: Any] {
        definition.filter { !["created", "modified", "version"].contains($0.key) }
    }
}
