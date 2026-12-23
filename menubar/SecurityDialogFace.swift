import AppKit
import ApplicationServices
import Darwin
import Foundation
import LocalAuthentication
import Security
import os

/// Face ID autofill for Apple's own password prompts.
///
/// - Administrator and keychain dialogs (SecurityAgent) open at once. When Touch ID can be used,
///   Face ID scans the moment the dialog is seen (for administrator rights, already when the
///   engine hands the right to the dialog); on a match the stored login password is typed and
///   the dialog confirmed, after the optional grace period left to Touch ID and typing.
///   Apple's dialog stays in charge: it checks the password, counts failures and still accepts
///   Touch ID or typing meanwhile. The authorization plug-in steps aside (FACEID_DIALOG_FACE=1)
///   so the dialog opens without a sequential scan.
/// - Other Apple system prompts (allowlisted platform processes): when their only password field
///   is focused, a match fills the login password without Return.
///
/// Typing only happens when every check holds again right before and during typing: the Mac is
/// not locked, the install is intact, the process is Apple's (code signature), the field is the
/// system-wide focused element. Existing input always takes precedence. Each prompt is scanned once.
@MainActor
final class SecurityDialogFace {
    static let shared = SecurityDialogFace()

    /// admin/keychain: SecurityAgent dialogs. system: a focused system password field.
    /// panel: the Touch ID panel (LocalAuthentication) before its password field is shown.
    typealias Kind = DialogSignals.PromptKind
    private var generation = UUID()
    private var pendingAdmin: AXUIElement?

    private var timer: Timer?
    private var scanning: EngineRequest?
    private var scanningTarget: AXUIElement?
    /// A cancelled scan still exiting: no new scan (and camera use) until it is gone.
    private var stopping: (request: EngineRequest, since: Date)?
    /// Prompts already scanned once, and when. Dialogs stay until they close; a system field
    /// gets another scan after `systemRetry` seconds (a sheet kept open after a failure).
    private struct Handled {
        let element: AXUIElement
        let kind: Kind
        let keys: UInt32
        let at = Date()
        let token = UUID()
    }
    private var handled: [Handled] = []
    private var biometrics: (available: Bool, checked: Date)?
    private static let systemRetry: TimeInterval = 30

    // Prompts seen only through window-server signals (SecurityAgent with no Accessibility tree).
    /// When each SecurityAgent window first appeared.
    private var blindSeen: [CGWindowID: Date] = [:]
    /// Windows already scanned, typed into or judged: never filled (again).
    private var blindDone: Set<CGWindowID> = []
    private var blindScanning: CGWindowID?
    /// The engine handed an administrator right to the dialog (it deferred its own scan).
    private var authorizationHint: Date?
    static let log = Logger(subsystem: "us.myong.mugshot", category: "dialog")

    /// The engine deferred an administrator right to the dialog: the SecurityAgent window
    /// that appears next is that right's administrator dialog.
    ///
    /// The camera starts right away, before the window is even drawn: the match is usually
    /// ready by the time the dialog appears and is typed at once (used once, within
    /// `earlyMatchLifetime`, for an administrator dialog only).
    func noteAuthorizationDeferred() {
        authorizationHint = Date()
        earlyMatch = nil
        let eligible = currentEligibility()
        if eligible.admin, eligible.ready, !LockScreenDestination.sessionIsEligible, scanning == nil, stopping == nil {
            prescanning = true
            Self.log.info("administrator right deferred: scanning ahead of the dialog")
            scan(kind: .admin) { [weak self] ok in
                guard let self, self.prescanning else { return }
                self.prescanning = false
                self.prescanDialog = nil
                if ok { self.earlyMatch = Date() }
                self.tick()
            }
        }
        tick()
    }
    /// A Face ID match from the scan started by the engine's note, not yet used.
    private var earlyMatch: Date?
    private var prescanning = false
    /// The administrator dialog that opened while the scan ahead of it was still running.
    private var prescanDialog: AXUIElement?
    /// The Touch ID panel's process while its password field is being filled (`deliverPanel`):
    /// that field is not a new prompt to scan for.
    private var panelHandoff: (pid: pid_t, until: Date)?
    /// Windows the signals path typed into: the tree path never fills them a second time.
    private var blindFilled: Set<CGWindowID> = []
    /// Consecutive polls that did not see the prompt being scanned.
    private var targetMisses = 0
    /// The last poll found its prompt already handled or typed into, with nothing pending.
    private var settled = false
    private static let earlyMatchLifetime: TimeInterval = 6
    private var freshEarlyMatch: Bool { earlyMatch.map { Date().timeIntervalSince($0) < Self.earlyMatchLifetime } ?? false }

    /// Runs `work` once `grace` seconds have passed since `since` (at once if they have).
    private func after(grace: Double, since: Date, _ work: @escaping @MainActor () -> Void) {
        let epoch = generation
        let left = grace - Date().timeIntervalSince(since)
        guard left > 0 else { work(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
            guard self?.generation == epoch else { return }
            work()
        }
    }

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
            && LockScreenAccessibility.controlsAllApps && userIsAdmin && LoginPasswordStore.isConfigured
    }
    /// Seconds an administrator or keychain dialog is left to Touch ID and typing first.
    nonisolated static var graceSeconds: Double {
        min(max(UserDefaults.standard.object(forKey: "faceid.dialogGrace") as? Double ?? 0, 0), 10)
    }
    /// Minimum time a keychain dialog (which can hand a secret to an app) stays on screen before
    /// it is filled and confirmed: time to read who asks, and deny. 0 by default, a match then
    /// confirms it at once (Settings › Security).
    nonisolated static var keychainMinimumGrace: Double {
        max(Double(HelperManager.sealedLimits.keychainWait),
            min(max(UserDefaults.standard.object(forKey: "faceid.keychainGrace") as? Double ?? 0, 0), 10))
    }
    /// The dialog is filled and Return left to the user, so a prompt raised by another program is
    /// never confirmed by a face alone.
    nonisolated static var submits: Bool {
        // The sealed choice wins: a program running as the user can write the preference.
        !HelperManager.sealedLimits.confirmDialogs && !UserDefaults.standard.bool(forKey: "faceid.dialogConfirm")
    }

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
        // For every Accessibility call of this process (elements do not inherit an app's own
        // timeout): the default is seconds long, so one hung app in front would freeze this
        // main thread, and the lock-screen code on it, at each focus query.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        schedule()
        // A prompt process coming to the front is looked at the same instant.
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        generation = UUID()
        earlyMatch = nil
        pendingAdmin = nil
        authorizationHint = nil
        timer?.invalidate()
        timer = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        cancelScan()
    }

    private var activation: NSObjectProtocol?
    private var interval: TimeInterval = 0

    /// Apps that are frontmost while one of Apple's password prompts has the keyboard.
    private static let promptApps: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.systempreferences", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.tcc.AuthorizationPromptService", "com.apple.security.Keychain-Circle-Notification",
        "com.apple.coreautha",
    ]

    /// Every tick (0.12 s) while a prompt may be up: a prompt app is frontmost, a scan or a
    /// signals-only window is live, or the engine just handed a right to a dialog. Otherwise
    /// about once a second, as a safety net for prompts that do not come to the front.
    ///
    /// The timer itself runs at that rate: idle, the app wakes once a second, not eight times.
    private func tick() {
        poll()
        if timer != nil { schedule() }
    }

    private func schedule() {
        let hot = scanning != nil || prescanning || pendingAdmin != nil || !blindSeen.isEmpty
            || authorizationHint.map { Date().timeIntervalSince($0) < 15 } == true
            || NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(Self.promptApps.contains) == true
        // A prompt already dealt with (scanned, filled or typed into) needs no 8 Hz tree walks.
        let next = DialogSignals.pollInterval(hot: hot, settled: settled, scanning: scanning != nil)
        guard timer == nil || next != interval else { return }
        timer?.invalidate()
        let t = Timer(timeInterval: next, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = next / 4
        RunLoop.main.add(t, forMode: .common)
        timer = t
        interval = next
    }

    /// What may be filled, refreshed every 2 s: reading whether a password is stored touches the
    /// keychain, and the install check reads the file system; neither belongs in every tick.
    private var eligibility: (admin: Bool, keychain: Bool, system: Bool, ready: Bool, at: TimeInterval)?
    private func currentEligibility() -> (admin: Bool, keychain: Bool, system: Bool, ready: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if let e = eligibility, now - e.at < 2 { return (e.admin, e.keychain, e.system, e.ready) }
        let usable = LockScreenAccessibility.controlsAllApps && passwordStored(now)
        let defaults = UserDefaults.standard
        let admin = usable && Settings.dialogModeStored == "together" && Self.userIsAdminCached
        let sealed = HelperManager.sealedLimits   // off there stays off, whatever the preference says
        let keychain = usable && !sealed.skipKeychain && (defaults.object(forKey: "faceid.dialogKeychain") as? Bool ?? true)
        let system = usable && !sealed.skipSystem && (defaults.object(forKey: "faceid.autofillSystem") as? Bool ?? true)
        let ready = Status.enrolled && InstallIntegrity.isProtected()
        eligibility = (admin, keychain, system, ready, now)
        return (admin, keychain, system, ready)
    }

    /// Whether a password is stored, asked of the keychain (which decrypts it) once a minute or
    /// after a save or delete. A stale yes is harmless: filling loads it and finds nothing.
    private var stored: (value: Bool, changes: Int, at: TimeInterval)?
    private func passwordStored(_ now: TimeInterval) -> Bool {
        if let s = stored, s.changes == LoginPasswordStore.changes, now - s.at < 60 { return s.value }
        let value = LoginPasswordStore.isConfigured
        stored = (value, LoginPasswordStore.changes, now)
        return value
    }

    private func poll() {
        settled = false
        if let s = stopping {
            // A cancelled request ends within a poll interval; never wait on one for long.
            if !s.request.isRunning || Date().timeIntervalSince(s.since) > 1 { stopping = nil }
        }
        let (admin, keychain, system, ready) = currentEligibility()
        // The lock state is one cheap session lookup: checked every time.
        // The dialog that confirms the seal is for a person to read: Face ID never answers it.
        guard admin || keychain || system, ready, !HelperManager.shared.sealPending, !LockScreenDestination.sessionIsEligible else {
            settled = true
            cancelScan(); earlyMatch = nil; return
        }
        let target: (element: AXUIElement, kind: Kind, pid: pid_t)
        if let (window, kind, pid) = Self.openDialog(),
           kind == .keychainAdmin ? (admin && keychain) : (kind == .admin ? admin : keychain) {
            target = (window, kind, pid)
        } else if system, let (field, pid) = Self.focusedSystemField() {
            target = (field, .system, pid)
        } else if system, let (panel, pid) = Self.touchIDPanel() {
            target = (panel, .panel, pid)
        } else {
            pendingAdmin = nil
            prune()
            // One Accessibility read that timed out is not a closed prompt: the scan for a prompt
            // that still exists survives a few misses (it is already in `handled`: a cancel
            // here would end it for good).
            if let t = scanningTarget, !Self.isGone(t), targetMisses < 3 { targetMisses += 1; return }
            if pollBlind(admin: admin, keychain: keychain) { return }
            // A scan started ahead of the dialog lives until the dialog is due.
            // or, once it opened, until it closes.
            if prescanning, prescanDialog.map({ !Self.isGone($0) }) ?? true,
               let hint = authorizationHint, Date().timeIntervalSince(hint) < 4 { return }
            cancelScan()
            return
        }
        let (id, kind, pid) = target
        prune()
        targetMisses = 0
        if blindScanning != nil { cancelScan() }
        if prescanning, kind != .admin { cancelScan() }
        // A scan for another prompt that went away: stop its camera.
        if let t = scanningTarget, !CFEqual(t, id) { cancelScan() }
        if let h = panelHandoff {
            if Date() >= h.until { panelHandoff = nil } else if kind == .system, h.pid == pid { return }
        }
        if kind.isAgent, !blindFilled.isEmpty,
           DialogSignals.windows(of: pid).contains(where: { blindFilled.contains($0.id) }) { settled = true; return }
        if prescanning, prescanDialog == nil {
            prescanDialog = id
            claimAgentWindows(pid)
        }

        let previous = handled.firstIndex { CFEqual($0.element, id) }
        if let previous {
            let old = handled[previous]
            guard kind == .keychainAdmin, old.kind == .admin else {
                settled = scanningTarget == nil
                return
            }
            cancelScan()
            earlyMatch = nil
            // Invalidate delayed work even if Accessibility is still loading.
            handled[previous] = Handled(element: id, kind: old.kind, keys: old.keys)
        }
        // Account fields sometimes arrive one poll before the dialog text.
        if kind == .admin, pendingAdmin.map({ CFEqual($0, id) }) != true {
            pendingAdmin = id
            return
        }
        pendingAdmin = nil
        if kind.isKeychain {
            let count = Self.secureField(in: id).flatMap(Self.characterCount)
            guard let empty = DialogSignals.knownEmpty(count) else { return }
            let keys = LockScreenInput.keyPressCount
            let eligible = previous.map {
                kind.supersedes(handled[$0].kind, unchanged: handled[$0].keys == keys, empty: empty)
            } ?? empty
            if let previous { handled.remove(at: previous) }
            guard eligible else {
                handled.append(Handled(element: id, kind: kind, keys: keys))
                claimAgentWindows(pid)
                settled = true
                return
            }
        }

        // The camera starts the moment the prompt is seen; the grace period (Touch ID and typing
        // first) only holds back the typing, so a match is filled the instant it ends.
        let clickBaseline = Self.pointerButtonCount
        let keyBaseline = LockScreenInput.keyPressCount
        let entry = Handled(element: id, kind: kind, keys: keyBaseline)
        let appeared = entry.at
        let grace = Self.graceDelay(for: kind, touchID: touchIDAvailable)
        let fill: @MainActor () -> Void = { [weak self] in
            guard let self, LockScreenInput.keyPressCount == keyBaseline, self.handled.contains(where: { $0.token == entry.token }) else { return }
            switch kind {
            case .system: self.deliverSystem(to: id, pid: pid, keys: keyBaseline)
            case .panel: self.deliverPanel(to: id, pid: pid, keys: keyBaseline)
            case .admin, .keychain, .keychainAdmin:
                self.deliver(to: id, kind: kind, pid: pid, clickBaseline: clickBaseline, keyBaseline: keyBaseline)
            }
        }
        if kind == .admin, freshEarlyMatch {
            earlyMatch = nil
            handled.append(entry)
            if kind.isAgent { claimAgentWindows(pid) }
            Self.log.info("administrator dialog: matched ahead, filling")
            after(grace: grace, since: appeared, fill)
            return
        }
        guard scanning == nil, stopping == nil else { return }
        handled.append(entry)
        if kind.isAgent { claimAgentWindows(pid) }
        scanningTarget = id
        scan(kind: kind) { [weak self] ok in
            guard let self else { return }
            self.scanningTarget = nil
            guard ok else { return }
            self.after(grace: grace, since: appeared, fill)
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
    }

    private func scan(kind: Kind, _ done: @escaping @MainActor (Bool) -> Void) {
        // Straight to the engine socket: no client process to launch before the camera starts.
        let request = EngineRequest()
        scanning = request
        let timeout: Double = PeerApproval.sealRequiresPeer ? 50 : 12
        let purpose: Kind = kind == .keychainAdmin ? .keychain : (kind == .panel ? .system : kind)
        request.start("VERIFY_DIALOG \(purpose.rawValue)", timeout: timeout) { [weak self] reply in
            let ok = reply == "OK"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.scanning === request else { return }
                    self.scanning = nil
                    done(ok)
                }
            }
        }
    }

    /// The prompt closed or changed (password or Touch ID used, cancelled, typed into): stop the
    /// camera at once, and start nothing new until that scan has really exited.
    private func cancelScan() {
        scanningTarget = nil
        blindScanning = nil
        prescanning = false
        prescanDialog = nil
        guard let request = scanning else { return }
        scanning = nil
        request.cancel()
        if request.isRunning { stopping = (request, Date()) }
    }

    /// Seconds after a prompt appears before a match is typed into it (Face ID scans at once).
    /// The Touch ID panel always offers Touch ID first; a keychain dialog waits at least
    /// `keychainMinimumGrace`.
    static func graceDelay(for kind: Kind, touchID: Bool) -> Double {
        kind.grace(touchID: touchID, delay: graceSeconds, keychainMinimum: kind.isKeychain ? keychainMinimumGrace : 0)
    }

    // MARK: SecurityAgent without an Accessibility tree

    /// Window-server signals stand in for Accessibility when SecurityAgent shows none.
    nonisolated static var blindEnabled: Bool {
        UserDefaults.standard.object(forKey: "faceid.dialogSignals") as? Bool ?? true
    }

    /// SecurityAgent's pid, checked by code signature.
    static func agentPID() -> pid_t? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.SecurityAgent")
                .first(where: { !$0.isTerminated }) else { return nil }
        let pid = agent.processIdentifier
        return appleIdentifier(pid) == "com.apple.SecurityAgent" ? pid : nil
    }

    private static var treeCache: (pid: pid_t, readable: Bool, at: TimeInterval)?
    /// Accessibility shows SecurityAgent's windows with content. Then `openDialog` alone decides,
    /// also when it declines a window (another user's name, a smart-card PIN): signals never
    /// override what the tree showed. Remembered for a second: a full tree walk per tick is costly.
    static func agentTreeReadable(_ pid: pid_t, fresh: Bool = false) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if !fresh, let c = treeCache, c.pid == pid, now - c.at < 1 { return c.readable }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        let readable = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success
            && (value as? [AXUIElement])?.contains { !descendants(of: $0).isEmpty } == true
        treeCache = (pid, readable, now)
        return readable
    }

    /// SecurityAgent windows the tree path saw, scanned or the user typed into: the signals path
    /// never takes them over later (an Accessibility hiccup must not lead to a second fill).
    private func claimAgentWindows(_ pid: pid_t) {
        let now = Date()
        for window in DialogSignals.windows(of: pid) {
            if blindSeen[window.id] == nil { blindSeen[window.id] = now }
            blindDone.insert(window.id)
        }
    }

    /// Drops what is known about SecurityAgent windows that closed. The engine's note goes with
    /// the window that opened after it, but survives an earlier dialog closing late: the note
    /// for the next right often arrives before that is noticed.
    private func forgetClosed(open windows: [DialogSignals.Window]) {
        let closed = blindSeen.filter { id, _ in !windows.contains { $0.id == id } }
        guard !closed.isEmpty else { return }
        if let hint = authorizationHint,
           closed.values.contains(where: { $0.timeIntervalSince(hint) >= DialogSignals.hintWindow.lowerBound }) {
            authorizationHint = nil
        }
        for id in closed.keys { blindSeen[id] = nil }
        blindDone.formIntersection(blindSeen.keys)
        blindFilled.formIntersection(blindSeen.keys)
    }

    /// Returns whether a signals-only SecurityAgent dialog is being handled (its scan must live).
    /// State is only ever dropped for windows that are gone, never on a transient failure.
    private func pollBlind(admin: Bool, keychain: Bool) -> Bool {
        guard Self.blindEnabled, admin || keychain, let pid = Self.agentPID() else {
            if blindScanning != nil { cancelScan() }
            // SecurityAgent quit: its windows are gone for certain. Kept, they would hold the
            // timer at its fast rate for good.
            if !blindSeen.isEmpty, NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.SecurityAgent").allSatisfy(\.isTerminated) { forgetClosed(open: []) }
            return false
        }
        let windows = DialogSignals.windows(of: pid)
        let now = Date()
        forgetClosed(open: windows)
        let fresh = windows.filter { blindSeen[$0.id] == nil }
        for window in fresh { blindSeen[window.id] = now }
        guard !windows.isEmpty else { return false }
        if Self.agentTreeReadable(pid) {
            settled = windows.allSatisfy { now.timeIntervalSince(blindSeen[$0.id] ?? now) >= 1.5 }
            // The tree decides these windows, now and later.
            for window in windows { blindDone.insert(window.id) }
            if blindScanning != nil { cancelScan() }
            return false
        }
        for window in fresh {
            Self.log.info("""
                dialog window \(window.id, privacy: .public): windows=\(windows.count, privacy: .public) \
                title=\(window.title != nil, privacy: .public) \
                secureInput=\(DialogSignals.secureInputPID() == pid, privacy: .public) \
                hint=\(self.authorizationHint.map { now.timeIntervalSince($0) } ?? -1, privacy: .public)
                """)
        }
        // A live scan may finish while the user types. The delivery guard below still
        // requires an untouched field when Accessibility cannot identify it.
        if let id = blindScanning, blindSeen[id] != nil { return true }

        // A dialog just drawn may not have its Accessibility tree yet. Signals only decide once
        // it stayed unreadable for a moment (the camera already runs for a noted right), so
        // they never pre-empt a tree that would have declined it (another user, a PIN).
        guard let newest = windows.compactMap({ blindSeen[$0.id] }).max(),
              now.timeIntervalSince(newest) >= DialogSignals.treeSettle,
              !Self.agentTreeReadable(pid, fresh: windows.contains { !blindDone.contains($0.id) }) else { return false }

        let verdict = DialogSignals.classify(windows: windows, firstSeen: { self.blindSeen[$0] },
                                             authorizationHint: authorizationHint, mentionsKeychain: Self.mentionsKeychain)
        guard case let .dialog(id, kind) = verdict, kind == .admin ? admin : keychain,
              let seen = blindSeen[id], !blindDone.contains(id) else {
            if case let .unknown(id) = verdict, !blindDone.contains(id) {
                blindDone.insert(id)
                Self.log.info("dialog window \(id, privacy: .public): not identified, left alone")
            }
            return false
        }
        if kind == .keychain, prescanning { cancelScan() }
        // The engine's note names one dialog: used up by the window that gets it (below). While
        // the scan ahead of it still runs, the window waits; its first-seen time keeps it valid.
        if !(kind == .admin && freshEarlyMatch), scanning != nil || stopping != nil { return false }
        blindDone.insert(id)
        if kind == .admin { authorizationHint = nil }
        let faceKind: Kind = kind == .admin ? .admin : .keychain
        // As with the tree: the grace period holds back only the typing, counted from the window.
        let grace = Self.graceDelay(for: faceKind, touchID: touchIDAvailable)
        let fill: @MainActor () -> Void = { [weak self] in
            guard let self, self.blindSeen[id] != nil, !Self.agentTreeReadable(pid, fresh: true),
                  DialogSignals.secondsSinceHardwareKey() >= Date().timeIntervalSince(seen) else { return }
            self.blindFilled.insert(id)
            Self.deliverBlind(to: id, pid: pid, seen: seen)
        }
        if kind == .admin, freshEarlyMatch {
            earlyMatch = nil
            Self.log.info("dialog window \(id, privacy: .public): matched ahead, filling")
            after(grace: grace, since: seen, fill)
            return false
        }
        blindScanning = id
        Self.log.info("dialog window \(id, privacy: .public): \(faceKind.rawValue, privacy: .public) from signals, scanning")
        scan(kind: faceKind) { [weak self] ok in
            guard let self, self.blindScanning == id else { return }
            self.blindScanning = nil
            guard ok else { return }
            self.after(grace: grace, since: seen, fill)
        }
        return true
    }

    /// Types the login password into a dialog seen only through signals, then Return. Every
    /// check holds again right before, and between, keys: the same single window, SecurityAgent
    /// holding secure input (its password field is focused), no hardware key since the window
    /// appeared, and a session that allows typing. Keys go to SecurityAgent's process only.
    /// Nothing can be read back from the field, so the outcome (window closed or not) is logged.
    private static func deliverBlind(to id: CGWindowID, pid: pid_t, seen: Date) {
        func live() -> Bool {
            sessionAllowsTyping && agentPID() == pid
                && DialogSignals.windows(of: pid).map(\.id) == [id]
                && DialogSignals.secureInputPID() == pid
                && DialogSignals.secondsSinceHardwareKey() >= Date().timeIntervalSince(seen)
        }
        guard live() else {
            log.info("dialog window \(id, privacy: .public): changed before typing, not filled")
            return
        }
        guard var password = LoginPasswordStore.load() else { return }
        defer { password.resetBytes(in: 0..<password.count) }
        guard LockScreenUnlockCoordinator.postPassword(password, to: pid, submit: false, canContinue: live) else {
            log.info("dialog window \(id, privacy: .public): typing stopped")
            return
        }
        let epoch = shared.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard shared.generation == epoch else { return }
            // Keys posted to the process never reach the HID state: any newer hardware key is the user's.
            guard live() else {
                log.info("dialog window \(id, privacy: .public): changed while typing, not submitted")
                return
            }
            guard submits else {
                log.info("dialog window \(id, privacy: .public): filled, Return left to the user")
                return
            }
            LockScreenUnlockCoordinator.postReturn(to: pid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let open = DialogSignals.windows(of: pid).contains { $0.id == id }
                log.info("dialog window \(id, privacy: .public): submitted, \(open ? "still open" : "closed", privacy: .public)")
            }
        }
    }

    // MARK: delivery

    /// The field is the system-wide focused element: keystrokes posted now reach it.
    private static func isFocused(_ field: AXUIElement) -> Bool {
        var now: CFTypeRef?
        return AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                             &now) == .success
            && now.map { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, field) } == true
    }

    private static func focusIsIn(_ window: AXUIElement) -> Bool {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),
                                           kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              let focusedWindow = Self.window(of: focused as! AXUIElement) else { return false }
        return CFEqual(window, focusedWindow)
    }

    private static var pointerButtonCount: UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown)
    }

    private func deliver(to id: AXUIElement, kind: Kind, pid: pid_t, clickBaseline: UInt32, keyBaseline: UInt32) {
        let keys = keyBaseline
        let epoch = generation
        // Reacquire only the original dialog and only while the user has not started
        // interacting again. A failed focus attempt never writes credentials.
        func attempt(_ remaining: Int) {
            guard self.generation == epoch, Self.sessionAllowsTyping, LockScreenInput.keyPressCount == keys,
                  let (window, current, owner) = Self.openDialog(), CFEqual(window, id),
                  current == kind, owner == pid, let field = Self.secureField(in: window), Self.isEmpty(field) else { return }
            if kind.isKeychain {
                guard Settings.shared.dialogKeychain,
                      !HelperManager.shared.sealPending, !HelperManager.sealedLimits.skipKeychain else { return }
            }
            if !Self.isFocused(field) {
                let backgroundAllowed = kind.needsAccount &&
                    UserDefaults.standard.bool(forKey: "faceid.adminRestoreFocusAfterClick")
                guard backgroundAllowed ||
                    (Self.pointerButtonCount == clickBaseline && Self.focusIsIn(window)) else { return }
                if remaining == 2 { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
                AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                guard Self.isFocused(field) else {
                    if remaining > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { attempt(remaining - 1) }
                    }
                    return
                }
            }
            guard LockScreenInput.keyPressCount == keys else { return }
            if kind == .keychainAdmin {
                guard !HelperManager.shared.sealPending, DialogSignals.canFillKeychainAdmin(
                    admin: Settings.dialogModeStored == "together" && Self.userIsAdminCached,
                    keychain: Settings.shared.dialogKeychain && !HelperManager.sealedLimits.skipKeychain,
                    focused: Self.isFocused(field) && Self.focusIsIn(window),
                    emptyPassword: Self.isEmpty(field), unchangedInput: LockScreenInput.keyPressCount == keys
                ) else { return }
            }
            if kind.needsAccount, !Self.fillAdministratorName(in: window) { return }
            guard Self.isFocused(field), LockScreenInput.keyPressCount == keys else { return }
            // System keychain access always leaves Allow / Deny to the user.
            if kind == .keychainAdmin {
                guard let (same, current, owner) = Self.openDialog(), current == kind, owner == pid,
                      CFEqual(same, window), let secure = Self.secureField(in: same),
                      CFEqual(secure, field), Self.isFocused(field), Self.isEmpty(field) else { return }
            }
            Self.fill(field, in: window, pid: pid, submit: kind != .keychainAdmin && Self.submits, originalKeys: keys)
        }
        attempt(2)
    }

    /// A system prompt must still own the focused field. Leave submission to the user.
    private func deliverSystem(to id: AXUIElement, pid: pid_t, keys: UInt32) {
        guard Self.sessionAllowsTyping,
              let (field, owner) = Self.focusedSystemField(), CFEqual(field, id), owner == pid else { return }
        Self.fill(field, in: Self.window(of: field), pid: pid, submit: false, originalKeys: keys)
    }

    /// Touch ID panel (LocalAuthentication): on a match, switch it to its password field and
    /// fill and submit that, as an administrator dialog. Touch ID had the grace period first.
    private func deliverPanel(to id: AXUIElement, pid: pid_t, keys: UInt32) {
        guard Self.sessionAllowsTyping, let (panel, owner) = Self.touchIDPanel(), CFEqual(panel, id), owner == pid,
              let button = Self.usePasswordButton(in: panel),
              AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { return }
        let epoch = generation
        let until = Date().addingTimeInterval(2)
        panelHandoff = (pid, until)
        // The password field appears and takes focus a moment later.
        func attempt(_ left: Int) {
            guard self.generation == epoch, self.panelHandoff?.until == until else { return }
            guard left > 0, Date() < until, LockScreenInput.keyPressCount == keys, Self.sessionAllowsTyping else { self.panelHandoff = nil; return }
            if let (field, owner) = Self.focusedSystemField(), owner == pid, Self.isEmpty(field) {
                self.handled.append(Handled(element: field, kind: .system, keys: LockScreenInput.keyPressCount))
                self.panelHandoff = nil
                Self.fill(field, in: Self.window(of: field), pid: pid, submit: Self.submits, originalKeys: keys)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { attempt(left - 1) }
        }
        attempt(15)
    }

    /// Puts the login password into `field`, then (with `submit`) confirms the prompt.
    ///
    /// First by setting the field's value through Accessibility: one atomic change of that very
    /// element, so no keystroke can land elsewhere if focus moves. Fields that refuse it get
    /// keystrokes, stopped the moment the field loses focus. Either way the field must then hold
    /// exactly the password's length before anything is submitted, and submitting presses the
    /// dialog's default button itself (Return only when it has none, with the field focused).
    private static func fill(_ field: AXUIElement, in window: AXUIElement?, pid: pid_t, submit: Bool,
                             originalKeys keys: UInt32) {
        guard let initialCount = characterCount(field),
              DialogSignals.untouched(count: initialCount, originalKeys: keys, currentKeys: LockScreenInput.keyPressCount),
              var password = LoginPasswordStore.load() else { return }
        defer { password.resetBytes(in: 0..<password.count) }
        let expected = LockScreenUnlockCoordinator.utf16Count(password)
        guard expected > 0 else { return }
        // A focused password field holds secure input: another owner means the keyboard went elsewhere.
        let secure = isSecureField(field)
        let live = { sessionAllowsTyping && isFocused(field) && (!secure || DialogSignals.secureInputPID().map { $0 == pid } ?? true) }

        // Recheck after loading: input may have arrived during the lookup.
        guard live(), LockScreenInput.keyPressCount == keys, characterCount(field) == initialCount else { return }
        var settable: DarwinBoolean = false
        var placed = false
        if AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue,
           let text: CFString = password.withUnsafeBytes({ raw in
               guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
               return CFStringCreateWithBytes(nil, base, raw.count, CFStringBuiltInEncodings.UTF8.rawValue, false)
           }) {
            guard live(), LockScreenInput.keyPressCount == keys, characterCount(field) == initialCount else { return }
            let set = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text)
            // Whatever the call answered, only a field that still reads empty may be typed into:
            // keystrokes on top of a value already there would double it.
            let count = characterCount(field)
            // A successful write may not be visible until the next event-loop turn.
            // Never retry that write. Confirmation below still requires the exact count.
            placed = set == .success && (count == expected || count == 0)
            guard placed || DialogSignals.canTypeAfterWrite(
                unsupported: set == .attributeUnsupported || set == .notImplemented,
                initial: initialCount, current: count, sameInput: LockScreenInput.keyPressCount == keys
            ) else { return }
        }
        if !placed {
            guard initialCount == 0, characterCount(field) == 0,
                  LockScreenUnlockCoordinator.postPassword(password, to: pid, submit: false, canContinue: {
                      live() && LockScreenInput.keyPressCount == keys
                  }) else { return }
        }
        guard submit else { return }
        func mayConfirm() -> Bool {
            let count = characterCount(field)
            let sameTarget = live() && (window.map { original in
                Self.window(of: field).map { CFEqual(original, $0) } == true
            } ?? true)
            return DialogSignals.canConfirm(expected: expected, current: count, originalKeys: keys,
                                            currentKeys: LockScreenInput.keyPressCount, sameTarget: sameTarget)
        }
        let epoch = shared.generation
        let deadline = DispatchTime.now() + .milliseconds(300)
        func checkConfirmation(previous: Int) {
            guard shared.generation == epoch, DispatchTime.now() <= deadline, submits,
                  live(), LockScreenInput.keyPressCount == keys, let n = characterCount(field),
                  n >= previous, n <= expected else { return }
            if n == expected {
                let button = window.flatMap(defaultButton)
                guard mayConfirm() else { return }
                let pressed = button.map { AXUIElementPerformAction($0, kAXPressAction as CFString) }
                if pressed == nil || pressed == .actionUnsupported, mayConfirm() {
                    LockScreenUnlockCoordinator.postReturn(to: pid)
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(15)) {
                checkConfirmation(previous: n)
            }
        }
        checkConfirmation(previous: 0)
    }

    static func window(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func defaultButton(of window: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDefaultButtonAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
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

    /// The Touch ID panel of LocalAuthentication while it shows Touch ID (no password field
    /// yet) and offers its password button.
    static func touchIDPanel() -> (AXUIElement, pid_t)? {
        guard let agent = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.LocalAuthentication.UIAgent").first(where: { !$0.isTerminated })
        else { return nil }
        let pid = agent.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty,
              appleIdentifier(pid) == "com.apple.LocalAuthentication.UIAgent" else { return nil }
        for window in windows {
            let all = descendants(of: window)
            guard !all.isEmpty, !all.contains(where: isSecureField), usePasswordButton(among: all) != nil else { continue }
            return (window, pid)
        }
        return nil
    }

    /// The panel's one button that switches to the password ("Use Password…"), by its title or
    /// description in the app's languages. None, or several, means no button.
    static func usePasswordButton(in window: AXUIElement) -> AXUIElement? {
        usePasswordButton(among: descendants(of: window))
    }

    private static let passwordWords = ["password", "passwort", "contraseña", "mot de passe", "wachtwoord",
                                        "senha", "пароль", "パスワード", "암호", "비밀번호", "密码", "密碼"]

    private static func usePasswordButton(among elements: [AXUIElement]) -> AXUIElement? {
        let buttons = elements.filter { role($0) == kAXButtonRole as String }.filter { button in
            let label = [string(button, kAXTitleAttribute), string(button, kAXDescriptionAttribute)]
                .compactMap { $0?.lowercased() }.joined(separator: " ")
            return passwordWords.contains { label.contains($0) }
        }
        return buttons.count == 1 ? buttons[0] : nil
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

    private static let appleAnchorRequirement: SecRequirement? = {
        var r: SecRequirement?
        return SecRequirementCreateWithString("anchor apple" as CFString, [], &r) == errSecSuccess ? r : nil
    }()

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
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var identifier: String?
        if let requirement = Self.appleAnchorRequirement,
           SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
           SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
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
            let all = descendants(of: window, requireComplete: true)
            let fields = all.filter { role($0) == kAXTextFieldRole as String }
            let secure = fields.filter { subrole($0) == kAXSecureTextFieldSubrole as String }
            guard secure.count == 1 else { continue }
            let texts = all.filter { role($0) == kAXStaticTextRole as String }.compactMap(stringValue)
                + [string(window, kAXTitleAttribute)].compactMap { $0 }
            guard !texts.contains(where: DialogSignals.mentionsPIN) else { continue }
            if let name = fields.first(where: { !CFEqual($0, secure[0]) }) {
                guard fields.count == 2, userIsAdminCached, administratorNameCanBeFilled(name) else { continue }
                if texts.contains(where: mentionsKeychain) {
                    guard windows.count == 1 else { return nil }
                    return (window, .keychainAdmin, pid)
                }
                return (window, .admin, pid)
            }
            guard texts.contains(where: mentionsKeychain) else { continue }
            return (window, .keychain, pid)
        }
        return nil
    }

    private static func administratorNameCanBeFilled(_ field: AXUIElement) -> Bool {
        guard let shown = stringValue(field)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if shown == NSUserName() || shown == NSFullUserName() { return true }
        guard shown.isEmpty else { return false }
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
            if let label = string(field, attribute), DialogSignals.isAccountLabel(label) { return true }
        }
        // Some macOS forms expose "User Name:" through AXTitleUIElement only.
        var linked: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXTitleUIElementAttribute as CFString, &linked) == .success,
              let linked, CFGetTypeID(linked) == AXUIElementGetTypeID() else { return false }
        let title = linked as! AXUIElement
        guard role(title) == kAXStaticTextRole as String,
              let parent = window(of: field), let owner = window(of: title), CFEqual(parent, owner),
              let label = stringValue(title) ?? string(title, kAXTitleAttribute) else { return false }
        return DialogSignals.isAccountLabel(label)
    }

    /// Fill only the recognized, empty account field in the revalidated administrator window.
    private static func fillAdministratorName(in window: AXUIElement) -> Bool {
        let keys = LockScreenInput.keyPressCount
        let fields = descendants(of: window).filter {
            role($0) == kAXTextFieldRole as String && !isSecureField($0)
        }
        guard fields.count == 1, let field = fields.first, administratorNameCanBeFilled(field),
              let value = stringValue(field)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if !value.isEmpty { return value == NSUserName() || value == NSFullUserName() }
        guard stringValue(field) == "", sessionAllowsTyping, LockScreenInput.keyPressCount == keys,
              AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString,
              NSUserName() as CFString) == .success else { return false }
        return stringValue(field) == NSUserName()
    }

    private static let keychainWords = ["keychain", "schlüsselbund", "llavero", "trousseau", "portachiavi",
        "キーチェーン", "키체인", "sleutelhanger", "chaves", "связк", "钥匙串", "鑰匙圈"]
    private static func mentionsKeychain(_ text: String) -> Bool {
        let lower = text.lowercased()
        return !DialogSignals.mentionsPIN(lower) && keychainWords.contains { lower.contains($0) }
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
    static func descendants(of element: AXUIElement, requireComplete: Bool = false) -> [AXUIElement] {
        let limit = 300
        var result: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(element, 0)]
        var index = 0
        while index < queue.count {
            let (node, depth) = queue[index]
            index += 1
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &value)
            if requireComplete && status != .success && status != .attributeUnsupported && status != .noValue { return [] }
            guard status == .success, let children = value as? [AXUIElement], !children.isEmpty else { continue }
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
