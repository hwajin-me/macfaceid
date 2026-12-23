import CoreGraphics
import Foundation
import IOKit

/// Signals about Apple's password prompts that need no Accessibility tree: the window server's
/// window list, the owner of secure keyboard input, the time since the last hardware key, and
/// the engine's note that an administrator right was just handed to the dialog.
///
/// SecurityAgent may expose no Accessibility children at all. These signals then still say that
/// one of its windows is on screen, that its password field holds the keyboard (only a focused
/// secure text field turns secure input on), whether the user typed since it appeared and, with
/// the engine's note, that it is an administrator dialog for a right Mugshot wraps.
enum DialogSignals {
    /// A successful or ambiguous AX write can be followed by the user clearing the field.
    /// Only a known unsupported operation permits the keyboard fallback.
    static func canTypeAfterWrite(unsupported: Bool, initial: Int, current: Int?, sameInput: Bool) -> Bool {
        unsupported && initial == 0 && current == 0 && sameInput
    }

    static func untouched(count: Int?, originalKeys: UInt32, currentKeys: UInt32) -> Bool {
        count == 0 && originalKeys == currentKeys
    }

    static func canConfirm(expected: Int, current: Int?, originalKeys: UInt32,
                           currentKeys: UInt32, sameTarget: Bool) -> Bool {
        expected > 0 && current == expected && originalKeys == currentKeys && sameTarget
    }

    enum PromptKind: String {
        case admin, keychain, keychainAdmin, system, panel
        var needsAccount: Bool { self == .admin || self == .keychainAdmin }
        var isKeychain: Bool { self == .keychain || self == .keychainAdmin }
        var isAgent: Bool { needsAccount || isKeychain }

        // A late, more specific keychain label can supersede an administrator
        // classification. A missing label must never relax the decision.
        func supersedes(_ previous: Self, unchanged: Bool, empty: Bool) -> Bool {
            self == .keychainAdmin && previous == .admin && unchanged && empty
        }
        func grace(touchID: Bool, delay: Double, keychainMinimum: Double) -> Double {
            if self == .system { return 0 }
            if self == .panel { return max(1, delay) }
            return max(touchID ? delay : 0, isKeychain ? keychainMinimum : 0)
        }
    }

    // AX can temporarily omit the count while presenting a new window.
    static func knownEmpty(_ count: Int?) -> Bool? {
        guard let count, count >= 0 else { return nil }
        return count == 0
    }

    static func pollInterval(hot: Bool, settled: Bool, scanning: Bool) -> TimeInterval {
        !hot ? 1 : settled && !scanning ? 0.5 : 0.12
    }

    // Only labels directly associated with the name field qualify.
    private static let accountNames: Set<String> = [
        "user name", "username", "account name", "user id", "사용자 이름", "사용자 아이디", "계정 이름",
        "benutzername", "nom d’utilisateur", "nom d'utilisateur", "nombre de usuario",
        "nome utente", "nome de usuário", "gebruikersnaam", "ユーザ名", "ユーザー名", "用户名", "使用者名稱",
        "имя пользователя"
    ]
    static func isAccountLabel(_ value: String) -> Bool {
        accountNames.contains(value.trimmingCharacters(in: .whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ":："))).lowercased())
    }

    static func canFillKeychainAdmin(admin: Bool, keychain: Bool, focused: Bool,
                                     emptyPassword: Bool, unchangedInput: Bool) -> Bool {
        admin && keychain && focused && emptyPassword && unchangedInput
    }

    struct Window: Equatable {
        let id: CGWindowID
        let bounds: CGRect
        /// Readable only with Screen Recording permission; nil otherwise.
        let title: String?
    }

    enum Kind: Equatable { case admin, keychain }

    enum Verdict: Equatable {
        case none
        /// A prompt is there but nothing says what it is: never filled.
        case unknown(CGWindowID)
        case dialog(CGWindowID, Kind)
    }

    /// The process holding secure keyboard input in this login session, if any.
    static func secureInputPID() -> pid_t? {
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           let pid = (session["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 {
            return pid
        }
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [[String: Any]] else { return nil }
        for user in users where (user["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == getuid() {
            if let pid = (user["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 { return pid }
        }
        return nil
    }

    /// Seconds since the user last pressed a key: on a real keyboard, or through screen sharing
    /// and the like (session events). Keys Mugshot posts to one process count in neither.
    static func secondsSinceHardwareKey() -> TimeInterval {
        min(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown))
    }

    /// The on-screen windows of `pid` large enough to be a password dialog, front to back.
    static func windows(of pid: pid_t) -> [Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0 else { return nil }
            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Window(id: number, bounds: bounds, title: title)
        }.filter(isDialogSized)
    }

    /// "PIN" as a word (smart cards), not as letters inside "typing" or "Pinterest". No `\b`:
    /// Korean or Japanese particles follow the word directly and count as word characters.
    static func mentionsPIN(_ text: String) -> Bool {
        text.range(of: "(?<![a-z])pin(s|codes?|kode)?(?![a-z])", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isDialogSized(_ window: Window) -> Bool {
        (200...1200).contains(window.bounds.width) && (100...900).contains(window.bounds.height)
    }

    /// The window first appeared this long after the engine deferred an administrator right to
    /// the dialog: SecurityAgent draws it within a moment. A window already there before the
    /// note (beyond pipe jitter), or one appearing later, is some other prompt.
    static let hintWindow: ClosedRange<TimeInterval> = -0.2...2

    /// How long a new window's Accessibility tree must stay unreadable before signals decide.
    static let treeSettle: TimeInterval = 0.35

    /// What the prompt is, from signals alone. One window only: with two, either could hold
    /// the keyboard. A readable title decides keychain; the engine's fresh note decides
    /// administrator, unless the title says keychain. Anything else is unknown and never filled.
    static func classify(windows: [Window], firstSeen: (CGWindowID) -> Date?, authorizationHint: Date?,
                         mentionsKeychain: (String) -> Bool) -> Verdict {
        guard let window = windows.first else { return .none }
        guard windows.count == 1 else { return .unknown(window.id) }
        if let title = window.title, mentionsKeychain(title) { return .dialog(window.id, .keychain) }
        if let hint = authorizationHint, let seen = firstSeen(window.id),
           hintWindow.contains(seen.timeIntervalSince(hint)) {
            return .dialog(window.id, .admin)
        }
        return .unknown(window.id)
    }
}
