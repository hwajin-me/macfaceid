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
    /// Presentation only. A window count never selects a target or grants approval.
    enum ReviewNotice: Equatable {
        case multiple(Int)
        case needsAttention

        static func notice(count: Int, hasUniqueFocus: Bool) -> Self? {
            if count > 1 { return .multiple(count) }
            return count == 1 && !hasUniqueFocus ? .needsAttention : nil
        }
    }

    /// A successful or ambiguous AX write can be followed by the user clearing the field.
    /// Only a known unsupported operation permits the keyboard fallback.
    static func canTypeAfterWrite(unsupported: Bool, initial: Int, current: Int?, sameInput: Bool) -> Bool {
        unsupported && initial == 0 && current == 0 && sameInput
    }

    /// A match waits for a pause in the typing, so that no key lands inside the password, but
    /// only so long: later the face that matched may have left.
    static let typingPause: TimeInterval = 0.4
    static let typingPatience: TimeInterval = 5
    static func stillTyping(_ sinceLastKey: TimeInterval = secondsSinceHardwareKey()) -> Bool { sinceLastKey < typingPause }

    static func untouched(count: Int?, originalKeys: UInt32, currentKeys: UInt32) -> Bool {
        count == 0 && originalKeys == currentKeys
    }

    /// How long an unchanged dialog must ask again, untouched, before the password goes in once more.
    static let askedAgain: TimeInterval = 4

    /// Whether a dialog still on screen, its field empty again after the password was sent, gets it
    /// again. A new request in the same window can look exactly like a refusal, so the refills since
    /// a password was last accepted are capped: one for a text already answered, two in all.
    /// `untouchedFor`: seconds since it was sent, nil when someone typed or clicked meanwhile.
    static func mayRefill(refills: Int, noted: Bool, newText: Bool, untouchedFor: TimeInterval?) -> Bool {
        if noted || newText { return refills < 2 }
        return refills < 1 && (untouchedFor ?? 0) >= askedAgain
    }

    /// The keychain dialog with a user name is only filled: the user clicks Allow. A new request in
    /// that window empties both fields, a refused password keeps the name. Keys typed since the
    /// fill mean the user cleared them.
    static func mayRefillAccount(refills: Int, account: String?, count: Int?, untyped: Bool) -> Bool {
        refills < 2 && account == "" && count == 0 && untyped
    }

    static func canConfirm(expected: Int, current: Int?, originalKeys: UInt32,
                           currentKeys: UInt32, sameTarget: Bool) -> Bool {
        expected > 0 && current == expected && originalKeys == currentKeys && sameTarget
    }

    enum PromptKind: String {
        case admin, keychain, keychainAdmin, system, panel, pinPanel
        var needsAccount: Bool { self == .admin || self == .keychainAdmin }
        var isKeychain: Bool { self == .keychain || self == .keychainAdmin }
        var isAgent: Bool { needsAccount || isKeychain }

        // A late, more specific keychain label can supersede an administrator
        // classification. A missing label must never relax the decision.
        // Nor once the password was written there.
        func supersedes(_ previous: Self, written: Bool) -> Bool {
            self == .keychainAdmin && previous == .admin && !written
        }
        func grace(touchID: Bool, delay: Double, keychainMinimum: Double) -> Double {
            if self == .system { return 0 }
            if self == .panel || self == .pinPanel { return max(1, delay) }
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
                                     readablePassword: Bool, unchangedInput: Bool) -> Bool {
        admin && keychain && focused && readablePassword && unchangedInput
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

    /// No arbitrary first-window fallback. A second window can belong to
    /// another client of the same system process.
    static func focusedIndex(_ matches: [Bool]) -> Int? {
        guard let index = matches.firstIndex(of: true), index == matches.lastIndex(of: true) else { return nil }
        return index
    }

    /// Re-arm only work interrupted before a write. Never repeat an uncertain
    /// submission, a rejected face or a user cancellation.
    struct PendingScan {
        private(set) var token: UUID?
        private(set) var matched = false
        mutating func begin(_ id: UUID) { token = id; matched = false }
        mutating func markMatched(_ id: UUID) -> Bool {
            guard token == id, !matched else { return false }
            matched = true
            return true
        }
        mutating func finish(_ id: UUID) -> Bool {
            guard token == id else { return false }
            token = nil
            matched = false
            return true
        }
        mutating func interrupt() -> UUID? {
            defer { token = nil; matched = false }
            return token
        }
    }

    static func retryableScan(_ reply: String?, attempt: Int) -> Bool {
        // A peer approval or another live scan can legitimately occupy the
        // camera longer than one second. Never retry a negative decision.
        if reply == "ERR camera-busy" || reply == "ERR busy" { return attempt < 25 }
        return reply == nil && attempt < 2
    }

    // A system process can host consecutive dialogs for unrelated apps. Process
    // equality alone never establishes continuity across a panel transition.
    static func samePasswordTarget(sameWindow: Bool, sameField: Bool, focused: Bool,
                                   secure: Bool, pin: Bool, unchanged: Bool) -> Bool {
        sameWindow && sameField && focused && secure && !pin && unchanged
    }

    static func administratorMode(stored: String?, legacy: Bool?) -> String {
        if let stored, ["together", "face-first", "off"].contains(stored) { return stored }
        if let legacy { return legacy ? "together" : "face-first" }
        return "together"
    }

    // Only the switch to PIN entry, never a confirmation or a retry button.
    static func isPINChoice(_ label: String) -> Bool {
        let title = label.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".…")))
        return ["use pin", "pin 사용", "pin 사용하기", "pin을 사용", "pinを使用"].contains(title.lowercased())
    }

    static func pinChoiceIndex(labels: [String], messages: [String], hasPasswordChoice: Bool) -> Int? {
        guard !hasPasswordChoice, messages.contains(where: mentionsPIN) else { return nil }
        let choices = labels.indices.filter { isPINChoice(labels[$0]) }
        return choices.count == 1 ? choices.first : nil
    }

    // A paired account alone cannot identify the selected card. Never submit
    // another card's PIN or send a key event to a newly focused prompt.
    static func mayRequestTokenMatch(labels: [String], count: Int?, unchanged: Bool, autoConfirm: Bool) -> Bool {
        autoConfirm && unchanged && count == 0 && labels.contains(where: mentionsPIN)
            && labels.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "Mugshot Face ID" }
    }

    /// SecurityAgent's PIN sheet names the account, not the card, and reports no default button.
    /// Its one confirmation button, by exact title.
    static func pinConfirmIndex(_ labels: [String]) -> Int? {
        let matches = labels.indices.filter {
            ["ok", "확인", "승인"].contains(labels[$0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Mugshot's is the only card on this Mac, so a blank PIN can reach no other one. Apple's
    /// built-in Secure Enclave tokens are no cards. Anything unknown counts as another card.
    static func onlyMugshotCard(_ tokens: [String]) -> Bool {
        let builtIn: Set<String> = ["com.apple.setoken", "com.apple.setoken:aks", "com.apple.ctkcard:user"]
        let cards = tokens.filter { !builtIn.contains($0) }
        return cards.count == 1 && cards[0].hasPrefix("us.myong.mugshot.tokenhost.token:")
    }

    /// The account sheet may be confirmed blank: this user's account, no other card, nothing typed.
    static func maySubmitAccountSheet(accounts: [String], user: [String], messages: [String], count: Int?,
                                      onlyMugshotCard: Bool, unchanged: Bool, autoConfirm: Bool) -> Bool {
        autoConfirm && unchanged && onlyMugshotCard && count == 0 && messages.contains(where: mentionsPIN)
            && accounts.count == 1 && !accounts[0].isEmpty && user.contains(accounts[0])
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
        if let title = window.title, mentionsPIN(title) { return .unknown(window.id) }
        if let title = window.title, mentionsKeychain(title) { return .dialog(window.id, .keychain) }
        if let hint = authorizationHint, let seen = firstSeen(window.id),
           hintWindow.contains(seen.timeIntervalSince(hint)) {
            return .dialog(window.id, .admin)
        }
        return .unknown(window.id)
    }
}
