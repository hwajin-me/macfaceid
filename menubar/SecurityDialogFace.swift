import AppKit
import ApplicationServices
import Darwin
import Foundation
import LocalAuthentication
import Security

/// Face ID autofill for Apple's own password prompts.
///
/// - Administrator and keychain dialogs (SecurityAgent) open at once. When Touch ID can be used,
///   the dialog is first left to Touch ID and typing for a grace period; if nothing was typed,
///   Face ID scans and, on a match, the stored login password is typed and Return pressed.
///   Without Touch ID the scan starts at once. Apple's dialog stays in charge: it checks the
///   password, counts failures and still accepts Touch ID or typing meanwhile. The authorization
///   plug-in steps aside (FACEID_DIALOG_FACE=1) so the dialog opens without a sequential scan.
/// - Other Apple system prompts (allowlisted platform processes): when their only password field
///   is focused and empty, a match types the login password without Return.
///
/// Typing only happens when every check holds again right before and during typing: the Mac is
/// not locked, the install is intact, the process is Apple's (code signature), the field is the
/// system-wide focused element and nothing was ever typed into it. Each prompt is scanned once.
@MainActor
final class SecurityDialogFace {
    static let shared = SecurityDialogFace()

    enum Kind: String { case admin, keychain, system }

    private var timer: Timer?
    private var scanning: Process?
    private var scanningTarget: AXUIElement?
    /// A cancelled scan still exiting: no new scan (and camera use) until it is gone.
    private var stopping: (process: Process, since: Date)?
    /// Prompts already scanned once, and when. Dialogs stay until they close; a system field
    /// gets another scan after `systemRetry` seconds (a sheet kept open after a failure).
    private var handled: [(element: AXUIElement, at: Date)] = []
    /// Prompts the user typed into at any moment: never filled afterwards.
    private var typedInto: [AXUIElement] = []
    /// The dialog waiting out its Touch ID grace period, and since when.
    private var waiting: (element: AXUIElement, since: Date)?
    private var biometrics: (available: Bool, checked: Date)?
    private static let systemRetry: TimeInterval = 30

    // MARK: eligibility

    private static var adminCache: (value: Bool, checked: Date)?
    /// A member of the local admin group (gid 80). Membership only through a nested or
    /// network group is not seen: the feature then stays off, never on by mistake.
    nonisolated static var userIsAdmin: Bool {
        guard let group = getgrgid(80) else { return false }
        let me = NSUserName()
        var member = group.pointee.gr_mem
        while let name = member?.pointee {
            if String(cString: name) == me { return true }
            member = member?.advanced(by: 1)
        }
        return false
    }
    private static var userIsAdminCached: Bool {
        if let c = adminCache, Date().timeIntervalSince(c.checked) < 60 { return c.value }
        let value = userIsAdmin
        adminCache = (value, Date())
        return value
    }

    /// Administrator dialogs are filled by the app (and the plug-in defers to it).
    nonisolated static var adminActive: Bool {
        Settings.dialogModeStored == "together"
            && AXIsProcessTrusted() && userIsAdmin && LoginPasswordStore.isConfigured
    }
    nonisolated static var keychainActive: Bool {
        (UserDefaults.standard.object(forKey: "faceid.dialogKeychain") as? Bool ?? true)
            && AXIsProcessTrusted() && LoginPasswordStore.isConfigured
    }
    /// Password fields of Apple's other system prompts: filled on a match, never submitted.
    nonisolated static var systemActive: Bool {
        (UserDefaults.standard.object(forKey: "faceid.autofillSystem") as? Bool ?? true)
            && AXIsProcessTrusted() && LoginPasswordStore.isConfigured
    }

    /// Seconds an administrator or keychain dialog is left to Touch ID and typing first.
    nonisolated static var graceSeconds: Double {
        min(max(UserDefaults.standard.object(forKey: "faceid.dialogGrace") as? Double ?? 3, 0), 10)
    }
    /// A keychain dialog can hand a secret to an app: it always stays on screen this long
    /// first, Touch ID or not, so the request can be read and denied.
    static let keychainMinimumGrace: Double = 3

    /// Touch ID usable now (sensor present, finger enrolled, lid open). Cached: LAContext is
    /// not free and the answer rarely changes.
    private var touchIDAvailable: Bool {
        if let b = biometrics, Date().timeIntervalSince(b.checked) < 15 { return b.available }
        let available = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        biometrics = (available, Date())
        return available
    }

    /// Typing is allowed at all right now.
    private static var sessionAllowsTyping: Bool {
        !LockScreenDestination.sessionIsEligible && InstallIntegrity.isProtected()
    }

    // MARK: watching

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        cancelScan()
    }

    private func poll() {
        if let s = stopping {
            if !s.process.isRunning { stopping = nil }
            else if Date().timeIntervalSince(s.since) > 3 { kill(s.process.processIdentifier, SIGKILL); stopping = nil }
        }
        let admin = Self.adminActive, keychain = Self.keychainActive, system = Self.systemActive
        guard admin || keychain || system, Status.enrolled, Self.sessionAllowsTyping else {
            cancelScan(); waiting = nil; return
        }
        let target: (element: AXUIElement, kind: Kind, pid: pid_t)
        if let (window, kind, pid) = Self.openDialog(), kind == .admin ? admin : keychain {
            target = (window, kind, pid)
        } else if system, let (field, pid) = Self.focusedSystemField() {
            target = (field, .system, pid)
        } else {
            cancelScan()
            waiting = nil
            prune()
            return
        }
        let (id, kind, pid) = target
        prune()
        // A scan for another prompt that went away: stop its camera.
        if let t = scanningTarget, !CFEqual(t, id) { cancelScan() }

        // Typed into, at any moment (also during the scan): the user's input wins for good.
        if !Self.isEmpty(kind == .system ? id : Self.secureField(in: id)) {
            if !typedInto.contains(where: { CFEqual($0, id) }) { typedInto.append(id) }
            if let t = scanningTarget, CFEqual(t, id) { cancelScan() }
            waiting = nil
            return
        }
        guard scanning == nil, stopping == nil,
              !typedInto.contains(where: { CFEqual($0, id) }),
              !handled.contains(where: { CFEqual($0.element, id) }) else { return }

        if kind != .system {
            var grace = touchIDAvailable ? Self.graceSeconds : 0
            if kind == .keychain { grace = max(grace, Self.keychainMinimumGrace) }
            if grace > 0 {
                guard let w = waiting, CFEqual(w.element, id) else { waiting = (id, Date()); return }
                guard Date().timeIntervalSince(w.since) >= grace else { return }
            }
            waiting = nil
        }
        handled.append((id, Date()))
        scanningTarget = id
        scan(kind: kind) { [weak self] ok in
            guard let self else { return }
            self.scanningTarget = nil
            guard ok, !self.typedInto.contains(where: { CFEqual($0, id) }) else { return }
            if kind == .system { self.deliverSystem(to: id, pid: pid) } else { self.deliver(to: id, kind: kind, pid: pid) }
        }
    }

    /// Forget prompts that closed, and system fields whose single attempt is old.
    private func prune() {
        let now = Date()
        handled.removeAll { entry in
            Self.isGone(entry.element)
                || (Self.role(entry.element) == kAXTextFieldRole as String
                    && now.timeIntervalSince(entry.at) > Self.systemRetry
                    && !(scanningTarget.map { CFEqual($0, entry.element) } ?? false))
        }
        typedInto.removeAll { Self.isGone($0) }
    }

    private func scan(kind: Kind, _ done: @escaping @MainActor (Bool) -> Void) {
        let (exe, args) = Run.faceidCmd(["verify", "--dialog-\(kind.rawValue)"])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(Paths.childEnv) { _, n in n }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] ended in
            // One short line ("OK" or "FAIL ...") is all the verifier writes.
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let ok = ended.terminationStatus == 0
                && String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).contains("OK")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.scanning === ended else { return }
                    self.scanning = nil
                    done(ok)
                }
            }
        }
        do { try p.run(); scanning = p } catch { scanning = nil; scanningTarget = nil }
    }

    /// The prompt closed or changed (password or Touch ID used, cancelled, typed into): stop the
    /// camera at once, and start nothing new until that scan has really exited.
    private func cancelScan() {
        scanningTarget = nil
        guard let p = scanning else { return }
        scanning = nil
        if p.isRunning { p.terminate(); stopping = (p, Date()) }
    }

    // MARK: delivery

    /// The field is the system-wide focused element: keystrokes posted now reach it.
    private static func isFocused(_ field: AXUIElement) -> Bool {
        var now: CFTypeRef?
        return AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                             &now) == .success
            && now.map { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, field) } == true
    }

    private func deliver(to id: AXUIElement, kind: Kind, pid: pid_t) {
        // Everything is checked again: the dialog may have changed or closed during the scan,
        // or the Mac may have locked.
        guard Self.sessionAllowsTyping,
              let (window, current, owner) = Self.openDialog(), CFEqual(window, id),
              current == kind, owner == pid,
              let field = Self.secureField(in: window), Self.isEmpty(field),
              AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              Self.isFocused(field),
              var password = LoginPasswordStore.load() else { return }
        defer { password.resetBytes(in: 0..<password.count) }
        // Typing stops if the field loses focus: dialog closed by Touch ID, another window, a
        // click elsewhere, or the screen locked.
        let live = { Self.sessionAllowsTyping && Self.isFocused(field) }
        guard LockScreenUnlockCoordinator.postPassword(password, to: pid, submit: false, canContinue: live) else { return }
        // Return only once the field holds exactly what was typed: a key the user pressed in
        // between (more characters) or a field that did not take it all means no submission.
        let expected = LockScreenUnlockCoordinator.utf16Count(password)
        for _ in 0..<20 {
            guard let n = Self.characterCount(field), n <= expected else { return }
            if n == expected {
                guard live() else { return }
                LockScreenUnlockCoordinator.postReturn(to: pid)
                return
            }
            usleep(15_000)
        }
    }

    /// A system prompt's field: still the focused, empty field. No Return: the user submits.
    private func deliverSystem(to id: AXUIElement, pid: pid_t) {
        guard Self.sessionAllowsTyping,
              let (field, owner) = Self.focusedSystemField(), CFEqual(field, id), owner == pid, Self.isEmpty(field),
              var password = LoginPasswordStore.load() else { return }
        defer { password.resetBytes(in: 0..<password.count) }
        LockScreenUnlockCoordinator.postPassword(password, to: pid, submit: false, canContinue: {
            Self.sessionAllowsTyping && Self.isFocused(field)
        })
    }

    // MARK: other Apple system prompts

    /// Apple processes whose single password field asks for this Mac's login password. Not
    /// browsers, Mail, Internet Accounts, Wi-Fi, network shares, Keychain Access (file import
    /// passwords), Users & Groups (other users) or the System Settings app itself (it hosts
    /// other panes' sheets): their fields take other secrets, some sent to a server.
    /// SecurityAgent has its own path above.
    static let systemPrompts: Set<String> = [
        "com.apple.LocalAuthentication.UIAgent",           // Touch ID panel: Use Password
        "com.apple.tcc.AuthorizationPromptService",       // privacy approvals
        "com.apple.security.Keychain-Circle-Notification", // iCloud Keychain approval
        "com.apple.Touch-ID-Settings.extension",
        "com.apple.settings.PrivacySecurity.extension",
        "com.apple.Lock-Screen-Settings.extension",
        "com.apple.LoginItems-Settings.extension",
    ]

    /// The focused element, when it is the only, empty password field of its window in one of
    /// those Apple processes (checked by code signature, not by name).
    static func focusedSystemField() -> (AXUIElement, pid_t)? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                            &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let field = value as! AXUIElement
        guard isSecureField(field) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success, pid > 0,
              let identifier = appleIdentifier(pid), systemPrompts.contains(identifier) else { return nil }
        // One secure field only: a change-password sheet (old, new, verify) is left alone.
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID(),
              descendants(of: window as! AXUIElement).filter(isSecureField).count == 1 else { return nil }
        return (field, pid)
    }

    /// Signing identifiers of Apple platform processes, per process instance (pid and start
    /// time, so a reused pid is checked again).
    private static var identifiers: [pid_t: (start: UInt64, path: String, identifier: String?, checked: Date)] = [:]

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func startTime(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// The signing identifier of an Apple platform process (anchor apple), or nil.
    static func appleIdentifier(_ pid: pid_t) -> String? {
        // Keyed by start time and executable (a reused pid or an exec is checked again); a
        // failed check is retried after a few seconds instead of sticking for the process life.
        guard let start = startTime(pid), let path = executablePath(pid) else { return nil }
        if let cached = identifiers[pid], cached.start == start, cached.path == path,
           cached.identifier != nil || Date().timeIntervalSince(cached.checked) < 5 {
            return cached.identifier
        }
        var code: SecCode?
        var requirement: SecRequirement?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var identifier: String?
        if SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
           SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
           let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
           SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
           SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess {
            identifier = (info as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String
        }
        if identifiers.count > 64 { identifiers.removeAll() }
        identifiers[pid] = (start, path, identifier, Date())
        return identifier
    }

    // MARK: SecurityAgent inspection (Accessibility)

    /// The password dialog of Apple's SecurityAgent, if it is one Mugshot may fill.
    static func openDialog() -> (AXUIElement, Kind, pid_t)? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.SecurityAgent")
                .first(where: { !$0.isTerminated }) else { return nil }
        let pid = agent.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty,
              appleIdentifier(pid) == "com.apple.SecurityAgent" else { return nil }
        for window in windows {
            let all = descendants(of: window)
            guard all.filter(isSecureField).count == 1 else { continue }
            let plain = all.filter { role($0) == kAXTextFieldRole as String && !isSecureField($0) }
            if let name = plain.first {
                // Administrator dialog: the name field must show this user (an administrator).
                guard plain.count == 1, userIsAdminCached,
                      let shown = stringValue(name)?.trimmingCharacters(in: .whitespaces),
                      shown == NSUserName() || shown == NSFullUserName() else { continue }
                return (window, .admin, pid)
            }
            // No name field: only a dialog that names the keychain (smart-card PINs and other
            // prompts must never receive the login password). Another keychain with its own
            // password just rejects it once: Apple checks it.
            let texts = all.filter { role($0) == kAXStaticTextRole as String }.compactMap(stringValue)
            guard texts.contains(where: mentionsKeychain) else { continue }
            return (window, .keychain, pid)
        }
        return nil
    }

    private static let keychainWords = ["keychain", "schlüsselbund", "llavero", "trousseau", "portachiavi",
        "キーチェーン", "키체인", "sleutelhanger", "chaves", "связк", "钥匙串", "鑰匙圈"]
    private static func mentionsKeychain(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard !lower.contains("pin") else { return false }
        return keychainWords.contains { lower.contains($0) }
    }

    static func isSecureField(_ element: AXUIElement) -> Bool {
        role(element) == kAXTextFieldRole as String && subrole(element) == kAXSecureTextFieldSubrole as String
    }

    static func secureField(in window: AXUIElement) -> AXUIElement? {
        descendants(of: window).first(where: isSecureField)
    }

    /// Nothing typed: proven by a successful read (value or character count). An unreadable
    /// field counts as typed into, so it is never filled.
    static func isEmpty(_ field: AXUIElement?) -> Bool {
        guard let field, let count = characterCount(field) else { return false }
        return count == 0
    }

    /// Characters in the field (a secure field shows bullets, one per character), or nil when
    /// it cannot be read.
    static func characterCount(_ field: AXUIElement) -> Int? {
        var count: CFTypeRef?
        if AXUIElementCopyAttributeValue(field, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
           let number = count as? NSNumber {
            return number.intValue
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value) == .success,
              let text = value as? String else { return nil }
        return text.utf16.count
    }

    /// The element tree below `element`, bounded in depth and size (a dialog has a few dozen).
    /// A tree too large to walk whole comes back empty: "exactly one password field" must
    /// never be decided on part of a window.
    static func descendants(of element: AXUIElement) -> [AXUIElement] {
        let limit = 300
        var result: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(element, 0)]
        var index = 0
        while index < queue.count {
            let (node, depth) = queue[index]
            index += 1
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &value) == .success,
                  let children = value as? [AXUIElement], !children.isEmpty else { continue }
            guard depth < 12, result.count + children.count <= limit else { return [] }
            result += children
            queue += children.map { ($0, depth + 1) }
        }
        return result
    }

    /// The element no longer exists (its window closed). A transient read failure is not that.
    static func isGone(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    static func role(_ element: AXUIElement) -> String? { string(element, kAXRoleAttribute) }
    static func subrole(_ element: AXUIElement) -> String? { string(element, kAXSubroleAttribute) }
    static func stringValue(_ element: AXUIElement) -> String? { string(element, kAXValueAttribute) }
    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
