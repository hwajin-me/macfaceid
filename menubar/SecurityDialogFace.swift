import AppKit
import ApplicationServices
import Darwin
import Foundation
import CryptoTokenKit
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
    var noticeChanged: ((DialogSignals.ReviewNotice?) -> Void)?
    private(set) var reviewNotice: DialogSignals.ReviewNotice? {
        didSet { if oldValue != reviewNotice { noticeChanged?(reviewNotice) } }
    }

    /// admin/keychain: SecurityAgent dialogs. system: a focused system password field.
    /// panel and pinPanel: LocalAuthentication before password or smart-card PIN entry.
    typealias Kind = DialogSignals.PromptKind
    private var generation = UUID()
    private var pendingAdmin: AXUIElement?
    private var activePrompt: (element: AXUIElement, kind: Kind, pid: pid_t)?
    private var matchedAdmin: AXUIElement?
    private var pendingScan = DialogSignals.PendingScan()
    private var rechecks = 0

    private func invalidateDelivery() {
        if let token = pendingScan.interrupt() {
            handled.removeAll { $0.token == token }
        }
        generation = UUID()
        activePrompt = nil
        rechecks = 0
        panelHandoff = nil
        earlyMatch = nil
        matchedAdmin = nil
    }

    private var timer: Timer?
    private var scanning: EngineRequest?
    /// The engine is answering a dialog: not the moment to restart it.
    var engineBusy: Bool { scanning != nil }
    private var scanningTarget: AXUIElement?
    /// A cancelled scan still exiting: no new scan (and camera use) until it is gone.
    private var stopping: (request: EngineRequest, since: Date)?
    /// Prompts already scanned once, and when. Dialogs stay until they close; a system field
    /// gets another scan after `systemRetry` seconds (a sheet kept open after a failure).
    private struct Handled {
        /// Seen as the PIN sheet itself, and whether Mugshot switched the panel to it.
        var sheet = false
        var switched = false
        let element: AXUIElement
        let kind: Kind
        let keys: UInt32
        let at = Date()
        let token = UUID()
        /// Mugshot began to change the password field: what it holds may be the stored password.
        var written = false
        /// Since when its window has been off its app's list.
        var missing: Date?
        /// When it was confirmed, and the input counters then.
        var sent: (at: Date, keys: UInt32, clicks: UInt32)?
        /// What it said when the scan for it started.
        var asked: String?
    }
    private var handled: [Handled] = []
    /// Engine notes so far. After a new one, a dialog says nothing about an earlier submission.
    private var requests = 0
    /// Dialogs filled again while still on screen since the password was last seen accepted:
    /// capped by `DialogSignals.mayRefill`.
    private var refills = 0
    /// What the dialogs answered since then said.
    private var answered: Set<String> = []
    /// A changed text has already excused one submission from counting as refused.
    private var excused = false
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
        guard timer != nil, LockScreenDestination.peerSessionActive else { return }
        // A second authorization request cannot inherit a match from the first, nor give its own
        // to a dialog that was already open.
        let open = Self.agentWindows()
        // The note comes before its dialog is drawn: a prompt hidden by now is finished, even
        // if its window is kept and shown again for this right.
        // One kept on screen and empty again is taken to ask for the new right. A rejected
        // password usually sends no note, but another request can: hence the cap.
        requests += 1
        var released: [AXUIElement] = []
        handled.removeAll { entry in
            if Self.isDismissed(entry.element) { return true }
            guard entry.written, entry.kind.needsAccount, !StalePasswordGuard.doubtful,
                  DialogSignals.mayRefill(refills: refills, noted: true, newText: false, untouchedFor: nil),
                  let field = Self.secureField(in: entry.element), Self.characterCount(field) == 0,
                  Self.isEnabled(field) else { return false }
            refills += 1
            released.append(entry.element)
            return true
        }
        if let pid = Self.agentPID(), !blindSeen.isEmpty { forgetClosed(open: DialogSignals.windows(of: pid)) }
        let kept = (open ?? []) + (activePrompt.map { Self.isDismissed($0.element) ? [] : [$0.element] } ?? [])
        earlierDialogs = kept.filter { window in !released.contains { CFEqual($0, window) } }
        invalidateDelivery()
        cancelScan()
        authorizationHint = Date()
        let eligible = currentEligibility()
        if open != nil, eligible.admin, eligible.ready, LockScreenDestination.peerSessionActive, scanning == nil, stopping == nil {
            prescanning = true
            Self.log.info("administrator right deferred: scanning ahead of the dialog")
            scan(kind: .admin) { [weak self] ok in
                guard let self, self.prescanning else { return }
                self.prescanning = false
                // Without a dialog yet, the one about to open takes the match (`bindEarlyMatch`).
                self.matchedAdmin = ok ? self.prescanDialog : nil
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
    /// The prompts that were open before the engine's latest note: never the one the note is about.
    private var earlierDialogs: [AXUIElement] = []
    private func isEarlier(_ id: AXUIElement) -> Bool { earlierDialogs.contains { CFEqual($0, id) } }
    /// Nil when some are on screen but cannot be read: then nothing can be told apart.
    private static func agentWindows() -> [AXUIElement]? {
        guard let pid = agentPID() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else {
            return DialogSignals.windows(of: pid).isEmpty ? [] : nil
        }
        return value as? [AXUIElement] ?? []
    }
    /// A match made before any dialog was seen goes to the first administrator dialog, only if it
    /// opened when the noted one should. Decided once: any other dialog gets its own scan.
    private func bindEarlyMatch(to id: AXUIElement) {
        // An earlier dialog still in front neither takes the match nor uses it up.
        guard earlyMatch != nil, matchedAdmin == nil, !isEarlier(id) else { return }
        guard let hint = authorizationHint, DialogSignals.hintWindow.contains(Date().timeIntervalSince(hint))
        else { earlyMatch = nil; return }
        matchedAdmin = id
    }
    /// The administrator dialog that opened while the scan ahead of it was still running.
    private var prescanDialog: AXUIElement?
    /// The Touch ID panel's process while its password field is being filled (`deliverPanel`):
    /// that field is not a new prompt to scan for.
    private var panelHandoff: (pid: pid_t, until: Date)?
    /// Windows the signals path typed into: the tree path never fills them a second time.
    private var blindFilled: Set<CGWindowID> = []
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
            && !StalePasswordGuard.rejected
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

    func invalidateBiometry() { biometrics = nil }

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
        shared.timer != nil && LockScreenDestination.peerSessionActive && InstallIntegrity.isProtected()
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
        reviewNotice = nil
        invalidateDelivery()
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
        guard timer != nil else { return }
        poll()
        if timer != nil { schedule() }
    }

    private func schedule() {
        // A window that just left the list is looked at again soon, before it comes back.
        let leaving = handled.contains { $0.missing != nil }
        let hot = leaving || scanning != nil || prescanning || pendingAdmin != nil || !blindSeen.isEmpty
            || authorizationHint.map { Date().timeIntervalSince($0) < 15 } == true
            || NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(Self.promptApps.contains) == true
        // A prompt already dealt with (scanned, filled or typed into) needs no 8 Hz tree walks.
        let next = DialogSignals.pollInterval(hot: hot, settled: settled && !leaving, scanning: scanning != nil)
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
    private var eligibility: (admin: Bool, keychain: Bool, system: Bool, pin: Bool, ready: Bool, at: TimeInterval)?
    private func currentEligibility() -> (admin: Bool, keychain: Bool, system: Bool, pin: Bool, ready: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if let e = eligibility, now - e.at < 2 { return (e.admin, e.keychain, e.system, e.pin, e.ready) }
        let usable = LockScreenAccessibility.controlsAllApps && passwordStored(now)
        let defaults = UserDefaults.standard
        let admin = usable && Settings.dialogModeStored == "together" && Self.userIsAdminCached
        let sealed = HelperManager.sealedLimits   // off there stays off, whatever the preference says
        let keychain = usable && !sealed.skipKeychain && (defaults.object(forKey: "faceid.dialogKeychain") as? Bool ?? true)
        let enabled = !sealed.skipSystem && (defaults.object(forKey: "faceid.autofillSystem") as? Bool ?? true)
        let system = usable && enabled
        let pin = enabled && LockScreenAccessibility.controlsAllApps && Settings.dialogModeStored == "together"
            && Status.tokenActive
        let ready = Status.enrolled && InstallIntegrity.isProtected()
        eligibility = (admin, keychain, system, pin, ready, now)
        return (admin, keychain, system, pin, ready)
    }

    /// Whether a password is stored, asked of the keychain (which decrypts it) once a minute or
    /// after a save or delete. A stale yes is harmless: filling loads it and finds nothing.
    private var stored: (value: Bool, changes: Int, at: TimeInterval)?
    private func passwordStored(_ now: TimeInterval) -> Bool {
        if let s = stored, s.changes == LoginPasswordStore.changes, now - s.at < 60 { return s.value }
        let value = LoginPasswordStore.isConfigured && !StalePasswordGuard.rejected
        stored = (value, LoginPasswordStore.changes, now)
        return value
    }

    private func poll() {
        var notice: DialogSignals.ReviewNotice?
        defer { reviewNotice = timer == nil ? nil : notice }
        settled = false
        if let s = stopping {
            // A cancelled request ends within a poll interval; never wait on one for long.
            if !s.request.isRunning || Date().timeIntervalSince(s.since) > 1 { stopping = nil }
        }
        guard LockScreenDestination.peerSessionActive else {
            settled = true
            invalidateDelivery()
            cancelScan()
            return
        }
        let (admin, keychain, system, pin, ready) = currentEligibility()
        // The lock state is one cheap session lookup: checked every time.
        // The dialog that confirms the seal is for a person to read: Face ID never answers it.
        guard admin || keychain || system || pin, ready, !HelperManager.shared.sealPending else {
            settled = true
            invalidateDelivery(); cancelScan(); return
        }
        let target: (element: AXUIElement, kind: Kind, pid: pid_t)
        var sheet = false
        if admin || keychain, let (window, kind, pid) = Self.openDialog(report: { notice = $0 }),
           kind == .keychainAdmin ? (admin && keychain) : (kind == .admin ? admin : keychain) {
            target = (window, kind, pid)
        } else if system, let (field, pid) = Self.focusedSystemField() {
            target = (field, .system, pid)
        } else if system || pin, let panel = Self.touchIDPanel(),
                  panel.kind == .pinPanel ? pin : system {
            target = (panel.window, panel.kind, panel.pid)
            sheet = panel.sheet
        } else {
            pendingAdmin = nil
            prune()
            // No focused target. Discard its result immediately. Re-discovery
            // starts a new scan only if no input or submission has begun.
            if pendingScan.token != nil || (prescanning && prescanDialog != nil) {
                invalidateDelivery()
                cancelScan()
            }
            if pollBlind(admin: admin, keychain: keychain, notice: &notice) { return }
            // A scan started ahead of the dialog lives until the dialog is due.
            // or, once it opened, until it closes.
            if prescanning, prescanDialog.map({ !Self.isGone($0) }) ?? true,
               let hint = authorizationHint, Date().timeIntervalSince(hint) < 4 { return }
            cancelScan()
            return
        }
        let (id, kind, pid) = target
        if let h = panelHandoff {
            if Date() >= h.until { panelHandoff = nil }
            else if kind == .system, h.pid == pid, let original = activePrompt,
                    Self.window(of: id).map({ CFEqual($0, original.element) }) == true { return }
        }
        // The scan ahead, or its match, is for the dialog that replaces the earlier one.
        let awaited = (kind == .admin || isEarlier(id)) && pendingScan.token == nil && (prescanning || earlyMatch != nil)
            && prescanDialog == nil && matchedAdmin == nil
            && activePrompt.map { isEarlier($0.element) } == true
        if !awaited, let old = activePrompt, old.pid != pid || old.kind != kind || !CFEqual(old.element, id) {
            // Preserve the first key baseline for a late keychain classification.
            if old.kind == .admin && kind == .keychainAdmin && old.pid == pid && CFEqual(old.element, id) {
                _ = pendingScan.interrupt()
            }
            invalidateDelivery()
            cancelScan()
        }
        // The user chose the PIN: the same window, now a sheet, is a new prompt, once.
        if sheet, handled.contains(where: { CFEqual($0.element, id) && !$0.sheet && !$0.switched }) {
            invalidateDelivery()
            cancelScan()
            handled.removeAll { CFEqual($0.element, id) }
        }
        activePrompt = (id, kind, pid)
        prune()
        if blindScanning != nil { cancelScan() }
        if prescanning, kind != .admin, !isEarlier(id) { cancelScan() }
        // A scan for another prompt that went away: stop its camera.
        if let t = scanningTarget, !CFEqual(t, id) { cancelScan() }
        if kind.isAgent, !blindFilled.isEmpty,
           DialogSignals.windows(of: pid).contains(where: { blindFilled.contains($0.id) }) { settled = true; return }
        // One that opens later than the noted dialog should is some other request's: it gets its own scan.
        if prescanning, prescanDialog == nil, !isEarlier(id),
           let hint = authorizationHint, DialogSignals.hintWindow.contains(Date().timeIntervalSince(hint)) {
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
            handled[previous] = Handled(element: id, kind: old.kind, keys: old.keys, written: old.written)
        }
        // Account fields sometimes arrive one poll before the dialog text.
        if kind == .admin, pendingAdmin.map({ CFEqual($0, id) }) != true {
            pendingAdmin = id
            bindEarlyMatch(to: id)
            return
        }
        pendingAdmin = nil
        if kind.isKeychain {
            let count = Self.secureField(in: id).flatMap(Self.characterCount)
            guard DialogSignals.knownEmpty(count) != nil else { return }
            let keys = LockScreenInput.keyPressCount
            let eligible = previous.map { kind.supersedes(handled[$0].kind, written: handled[$0].written) } ?? true
            if eligible { guard scanning == nil, stopping == nil else { return } }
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
        let originalField = kind.isAgent ? Self.secureField(in: id) : nil
        // Typing never stops the scan: a match replaces what was typed. A field that cannot be read waits.
        if kind.isAgent, originalField.flatMap(Self.characterCount) == nil { return }
        if kind == .system, Self.characterCount(id) == nil { return }
        let epoch = generation
        var entry = Handled(element: id, kind: kind, keys: keyBaseline)
        entry.sheet = sheet
        if kind.isAgent { entry.asked = Self.fingerprint(id) }
        let appeared = entry.at
        let grace = Self.graceDelay(for: kind, touchID: touchIDAvailable)
        // Set when the match may first be filled: typing holds it back for a few seconds at most.
        var due: Date?
        func fill() {
            guard self.generation == epoch, self.pendingScan.token == entry.token,
                  self.handled.contains(where: { $0.token == entry.token }) else { return }
            let focused = kind == .system ? Self.isFocused(id) : Self.focusIsIn(id)
            let restore = kind.needsAccount && UserDefaults.standard.bool(forKey: "faceid.adminRestoreFocusAfterClick")
            guard focused || restore else { self.invalidateDelivery(); return }
            guard !HelperManager.shared.sealPending,
                  kind != .pinPanel || LockScreenInput.keyPressCount == keyBaseline else {
                _ = self.pendingScan.finish(entry.token)
                return
            }
            let since = due ?? Date()
            due = since
            if kind != .pinPanel, DialogSignals.stillTyping() {
                guard Date().timeIntervalSince(since) < DialogSignals.typingPatience else {
                    _ = self.pendingScan.finish(entry.token)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { fill() }
                return
            }
            // What was typed until now gets replaced. Only a key pressed from here on interrupts.
            let keys = LockScreenInput.keyPressCount
            guard self.pendingScan.markMatched(entry.token) else { return }
            // A transient AX failure before the first mutating call can be retried.
            // The first write or button attempt disarms this timer permanently.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, self.generation == epoch, self.pendingScan.token == entry.token,
                      self.pendingScan.matched else { return }
                guard self.rechecks < 2, kind != .pinPanel || LockScreenInput.keyPressCount == keyBaseline,
                      Self.pointerButtonCount == clickBaseline else {
                    _ = self.pendingScan.finish(entry.token)
                    return
                }
                let n = self.rechecks + 1
                self.invalidateDelivery()
                self.rechecks = n
                self.tick()
            }
            switch kind {
            case .system: self.deliverSystem(to: id, pid: pid, keys: keys)
            case .pinPanel:
                // Only CryptoTokenKit can authenticate the signature. A panel
                // transition or a successful AX press is never an auth result.
                guard self.currentEligibility().pin, Self.sessionAllowsTyping, !HelperManager.shared.sealPending,
                      Settings.dialogModeStored == "together", Status.tokenActive,
                      !HelperManager.sealedLimits.skipSystem, Settings.shared.autofillSystem,
                      let panel = Self.touchIDPanel(), panel.kind == .pinPanel, panel.pid == pid,
                      CFEqual(panel.window, id), Self.focusIsIn(id),
                      Self.pointerButtonCount == clickBaseline, LockScreenInput.keyPressCount == keyBaseline else { return }
                guard panel.sheet == entry.sheet, self.pendingScan.finish(entry.token) else { return }
                if panel.sheet {
                    // Already the PIN sheet, blank: confirming it asks the token for a face check.
                    _ = AXUIElementPerformAction(panel.button, kAXPressAction as CFString)
                    return
                }
                if let i = self.handled.firstIndex(where: { $0.token == entry.token }) { self.handled[i].switched = true }
                if AXUIElementPerformAction(panel.button, kAXPressAction as CFString) == .success {
                    self.requestTokenMatch(in: id, pid: pid, keys: keyBaseline, clicks: clickBaseline, token: entry.token)
                }
            case .panel: self.deliverPanel(to: id, pid: pid, keys: keys, clicks: clickBaseline)
            case .admin, .keychain, .keychainAdmin:
                guard let originalField else { return }
                self.deliver(to: id, originalField: originalField, kind: kind, pid: pid, clickBaseline: clickBaseline, keyBaseline: keys)
            }
        }
        if kind == .admin, freshEarlyMatch, matchedAdmin.map({ CFEqual($0, id) }) == true {
            earlyMatch = nil
            handled.append(entry)
            pendingScan.begin(entry.token)
            if kind.isAgent { claimAgentWindows(pid) }
            Self.log.info("administrator dialog: matched ahead, filling")
            after(grace: grace, since: appeared, fill)
            return
        }
        guard scanning == nil, stopping == nil else { return }
        handled.append(entry)
        pendingScan.begin(entry.token)
        if kind.isAgent { claimAgentWindows(pid) }
        scanningTarget = id
        scan(kind: kind) { [weak self] ok in
            guard let self, self.generation == epoch, self.pendingScan.token == entry.token else { return }
            self.scanningTarget = nil
            guard ok else { _ = self.pendingScan.finish(entry.token); return }
            self.after(grace: grace, since: appeared, fill)
        }
    }

    /// Forget prompts that closed, and system fields whose single attempt is old.
    private func prune() {
        let now = Date()
        // Off the list for two looks a moment apart: one hiccup of Accessibility forgets nothing.
        for i in handled.indices {
            handled[i].missing = Self.isDismissed(handled[i].element) ? handled[i].missing ?? now : nil
        }
        // A written account dialog that only hides may have refused the password: it is let go
        // at the next note, not on its own.
        if !earlierDialogs.isEmpty { earlierDialogs.removeAll { Self.isDismissed($0) || Self.isGone($0) } }
        // Answered, still on screen and empty again: another request that sent no note, or a refusal.
        handled.removeAll { entry in
            guard refills < 2, !StalePasswordGuard.doubtful, entry.written, entry.kind == .admin || entry.kind == .keychain, entry.missing == nil,
                  let field = Self.secureField(in: entry.element),
                  Self.characterCount(field) == 0, Self.isEnabled(field),
                  let text = Self.fingerprint(entry.element) else { return false }
            let untouched = entry.sent.flatMap {
                $0.keys == LockScreenInput.keyPressCount && $0.clicks == Self.pointerButtonCount
                    ? now.timeIntervalSince($0.at) : nil
            }
            guard DialogSignals.mayRefill(refills: refills, noted: false, newText: !answered.contains(text),
                                          untouchedFor: untouched) else { return false }
            refills += 1
            return true
        }
        handled.removeAll { entry in
            guard !StalePasswordGuard.doubtful, entry.written, entry.kind == .keychainAdmin, entry.missing == nil,
                  let field = Self.secureField(in: entry.element), Self.isEnabled(field) else { return false }
            let names = Self.descendants(of: entry.element).filter {
                Self.role($0) == kAXTextFieldRole as String && !Self.isSecureField($0)
            }
            guard names.count == 1, DialogSignals.mayRefillAccount(
                refills: refills, account: Self.stringValue(names[0]), count: Self.characterCount(field),
                untyped: entry.sent.map { $0.keys == LockScreenInput.keyPressCount } == true) else { return false }
            refills += 1
            return true
        }
        handled.removeAll { entry in
            !(entry.written && entry.kind.needsAccount)
                && entry.missing.map { now.timeIntervalSince($0) >= 0.3 } ?? false
        }
        handled.removeAll { entry in
            Self.isGone(entry.element)
                || (Self.role(entry.element) == kAXTextFieldRole as String
                    && now.timeIntervalSince(entry.at) > Self.systemRetry
                    // Filled and waiting for the user's Return: nothing to scan for.
                    && !(entry.written && !Self.isEmpty(entry.element))
                    && !(scanningTarget.map { CFEqual($0, entry.element) } ?? false))
        }
    }

    private func scan(kind: Kind, attempt: Int = 0, _ done: @escaping @MainActor (Bool) -> Void) {
        // Straight to the engine socket: no client process to launch before the camera starts.
        let request = EngineRequest()
        let epoch = generation
        scanning = request
        let timeout: Double = PeerApproval.sealRequiresPeer ? 50 : 12
        let purpose: Kind = kind == .pinPanel ? .admin :
            (kind == .keychainAdmin ? .keychain : (kind == .panel ? .system : kind))
        // The PIN sheet asks as an administrator dialog, but never for a finger shape.
        // Nor for a Touch ID panel or the iCloud Keychain approval: these can show saved passwords.
        let shapeless = kind == .panel || (kind == .system && activePrompt.map {
            ["com.apple.LocalAuthentication.UIAgent", "com.apple.security.Keychain-Circle-Notification"]
                .contains(Self.appleIdentifier($0.pid) ?? "") } != false)
        request.start("VERIFY_DIALOG \(purpose.rawValue)\(kind == .pinPanel ? "-pin" : shapeless ? "-panel" : "")", timeout: timeout) { [weak self] reply in
            let ok = reply == "OK"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.scanning === request else { return }
                    if let token = self.pendingScan.token, DialogSignals.retryableScan(reply, attempt: attempt) {
                        let delay = min(2.0, 0.3 * Double(attempt + 1))
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            guard self.scanning === request, self.generation == epoch else { return }
                            guard self.pendingScan.token == token,
                                  self.handled.contains(where: {
                                      $0.token == token && (kind != .pinPanel || $0.keys == LockScreenInput.keyPressCount)
                                  }) else {
                                self.scanning = nil
                                done(false)
                                return
                            }
                            self.scan(kind: kind, attempt: attempt + 1, done)
                        }
                        return
                    }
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
    private func pollBlind(admin: Bool, keychain: Bool, notice: inout DialogSignals.ReviewNotice?) -> Bool {
        // With a paired card an opaque secure field could be a PIN. Never guess.
        guard Self.blindEnabled, admin || keychain, !Status.tokenActive, let pid = Self.agentPID() else {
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
        if windows.count > 1 {
            notice = .multiple(windows.count)
            invalidateDelivery()
            cancelScan()
            // One already dealt with is usually closing while the next is drawn: wait for one
            // to remain, and leave the new one and the engine's note for then.
            if windows.contains(where: { blindDone.contains($0.id) }) { return false }
            authorizationHint = nil
            for window in windows { blindDone.insert(window.id) }
            return false
        }
        if let id = blindScanning, blindSeen[id] != nil { return true }
        if blindDone.contains(windows[0].id) { notice = .needsAttention }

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
        guard scanning == nil, stopping == nil else { return false }
        blindDone.insert(id)
        if kind == .admin { authorizationHint = nil }
        let faceKind: Kind = kind == .admin ? .admin : .keychain
        // As with the tree: the grace period holds back only the typing, counted from the window.
        let grace = Self.graceDelay(for: faceKind, touchID: touchIDAvailable)
        // Typed text could be another account's name here, and nothing can be read: such a dialog
        // is filled only untouched.
        let epoch = generation
        let fill: @MainActor () -> Void = { [weak self] in
            guard let self, self.generation == epoch, self.blindSeen[id] != nil, !Self.agentTreeReadable(pid, fresh: true),
                  DialogSignals.secondsSinceHardwareKey() >= Date().timeIntervalSince(seen) else { return }
            self.blindFilled.insert(id)
            Self.deliverBlind(to: id, pid: pid, seen: seen)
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
            let windows = DialogSignals.windows(of: pid)
            return sessionAllowsTyping && agentPID() == pid
                && !Status.tokenActive && !HelperManager.shared.sealPending
                && !agentTreeReadable(pid, fresh: true)
                && windows.count == 1 && windows.first?.id == id
                && !DialogSignals.mentionsPIN(windows.first?.title ?? "")
                && DialogSignals.secureInputPID() == pid
                && DialogSignals.secondsSinceHardwareKey() >= Date().timeIntervalSince(seen)
        }
        guard live() else {
            log.info("dialog window \(id, privacy: .public): changed before typing, not filled")
            return
        }
        guard !StalePasswordGuard.rejected, var password = LoginPasswordStore.load() else { return }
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
            let keys = LockScreenInput.keyPressCount, clicks = pointerButtonCount
            judge(keys: keys, clicks: clicks, gone: { !DialogSignals.windows(of: pid).contains { $0.id == id } },
                  // Without a focused password field it may only be working or show something else.
                  asking: { DialogSignals.secureInputPID() == pid })
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let open = DialogSignals.windows(of: pid).contains { $0.id == id }
                log.info("dialog window \(id, privacy: .public): submitted, \(open ? "still open" : "closed", privacy: .public)")
            }
        }
    }

    /// Whether the dialog took the submitted password. Asking again after 3 s may still be a slow
    /// check, so it counts only when the dialog stays, or when someone then had to type.
    private static func judge(keys: UInt32, clicks: UInt32, gone: @escaping () -> Bool, asking: @escaping () -> Bool,
                              hidden: @escaping () -> Bool = { false }, changed: @escaping () -> Bool = { false }) {
        let request = shared.requests
        func look(after delay: TimeInterval, _ then: @escaping (_ gone: Bool, _ typed: Bool, _ clicked: Bool) -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                // Behind a lock screen or another user nothing can be seen.
                guard sessionAllowsTyping else { return }
                let typed = LockScreenInput.keyPressCount != keys, clicked = pointerButtonCount != clicks
                let closed = gone()
                // A refusal keeps the dialog on screen: one that left it untouched took the password.
                if !typed && !clicked && (closed || hidden()) {
                    (shared.refills, shared.answered, shared.excused) = (0, [], false)
                    StalePasswordGuard.dialog(open: false, touched: false)
                }
                if !closed && !typed {
                    // Hidden is no refusal. A later request or a new text may be one or not, so
                    // that is excused once and then counts.
                    guard !hidden() else { return }
                    if shared.requests != request || changed(), !shared.excused { shared.excused = true; return }
                }
                then(closed, typed, clicked)
            }
        }
        look(after: 3) { gone, typed, clicked in
            if gone { return StalePasswordGuard.dialog(open: false, touched: typed || clicked) }
            guard !typed else { return }
            let asked = asking()
            look(after: 5) { gone, typed, clicked in
                // Never seen asking again: it may only be working.
                guard gone || asked || asking() else { return }
                StalePasswordGuard.dialog(open: typed || !gone, touched: clicked)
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

    private static func focusedWindow() -> AXUIElement? {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),
                                           kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        return Self.window(of: element) ?? (role(element) == kAXWindowRole as String ? element : nil)
    }

    private static func focusedIndex(in windows: [AXUIElement]) -> Int? {
        guard let current = focusedWindow() else { return nil }
        return DialogSignals.focusedIndex(windows.map { CFEqual($0, current) })
    }

    /// The optional focus-recovery preference applies after an ordinary
    /// click away, never while a second authentication panel owns focus.
    private static func anotherPromptHasFocus() -> Bool {
        guard let current = focusedWindow() else { return true }
        var pid: pid_t = 0
        guard AXUIElementGetPid(current, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              let identifier = app.bundleIdentifier else { return true }
        return systemPrompts.contains(identifier) || promptApps.contains(identifier)
    }

    private static func focusIsIn(_ window: AXUIElement) -> Bool {
        focusedWindow().map { CFEqual(window, $0) } == true
    }

    private static var pointerButtonCount: UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
            &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown)
    }

    private func deliver(to id: AXUIElement, originalField: AXUIElement, kind: Kind, pid: pid_t, clickBaseline: UInt32, keyBaseline: UInt32) {
        let keys = keyBaseline
        let epoch = generation
        let asked = handled.first { $0.token == pendingScan.token }?.asked
        // Reacquire only the original dialog and only while the user has not started
        // interacting again. A failed focus attempt never writes credentials.
        func attempt(_ remaining: Int) {
            guard self.generation == epoch, Self.sessionAllowsTyping, LockScreenInput.keyPressCount == keys,
                  let (window, current, owner) = Self.openDialog(allowRestore: true), CFEqual(window, id),
                  current == kind, owner == pid, let field = Self.secureField(in: window), CFEqual(originalField, field), Self.characterCount(field) != nil else { return }
            // The same window now asks something else: the match was not for this. Scan again.
            guard !Self.promptChanged(window, from: asked) else { self.invalidateDelivery(); return }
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
                    readablePassword: Self.characterCount(field) != nil, unchangedInput: LockScreenInput.keyPressCount == keys
                ) else { return }
            }
            if kind.needsAccount {
                guard Self.fillAdministratorName(in: window) else { return }
            }
            guard Self.isFocused(field), LockScreenInput.keyPressCount == keys else { return }
            // System keychain access always leaves Allow / Deny to the user.
            if kind == .keychainAdmin {
                guard let (same, current, owner) = Self.openDialog(), current == kind, owner == pid,
                      CFEqual(same, window), let secure = Self.secureField(in: same),
                      CFEqual(secure, field), Self.isFocused(field) else { return }
            }
            Self.fill(field, in: window, pid: pid, submit: kind != .keychainAdmin && Self.submits, originalKeys: keys, asked: asked)
        }
        attempt(2)
    }

    /// A system prompt must still own the focused field. Leave submission to the user.
    private func deliverSystem(to id: AXUIElement, pid: pid_t, keys: UInt32) {
        guard Self.sessionAllowsTyping,
              let (field, owner) = Self.focusedSystemField(), CFEqual(field, id), owner == pid else { return }
        Self.fill(field, in: Self.window(of: field), pid: pid, submit: false, originalKeys: keys)
    }

    /// A blank PIN asks the Mugshot extension for a fresh, one-signature face check.
    /// Never type anything, press Return, retry a submission or select another card.
    private func requestTokenMatch(in window: AXUIElement, pid: pid_t, keys: UInt32, clicks: UInt32, token: UUID) {
        let epoch = generation
        let deadline = DispatchTime.now() + .seconds(2)
        func stillCurrent() -> Bool {
            self.generation == epoch && DispatchTime.now() < deadline
                && self.handled.contains(where: { $0.token == token && $0.kind == .pinPanel })
                && LockScreenInput.keyPressCount == keys && Self.pointerButtonCount == clicks
                && !HelperManager.shared.sealPending && Settings.dialogModeStored == "together"
                && Settings.shared.autofillSystem && Self.sessionAllowsTyping && Self.submits
                && !HelperManager.sealedLimits.skipSystem && Status.tokenActive
                && Self.appleIdentifier(pid).map(Self.panelAgents.contains) == true
        }
        func check() {
            guard stillCurrent(), !Self.isGone(window) else { return }
            let all = Self.descendants(of: window, requireComplete: true)
            if let button = Self.accountSheetButton(window, all, pid: pid) {
                guard stillCurrent(), Self.focusIsIn(window) else { return }
                _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
                return
            }
            let fields = all.filter { Self.role($0) == kAXTextFieldRole as String }
            // The account sheet may still be loading: look again until the deadline.
            if all.contains(where: { Self.role($0) == kAXPopUpButtonRole as String }),
               Self.appleIdentifier(pid) == "com.apple.SecurityAgent", Self.focusIsIn(window),
               fields.allSatisfy({ Self.characterCount($0) ?? 0 == 0 }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check() }
                return
            }
            // AX can publish the field, its label and the default button on different ticks.
            guard fields.count <= 1, !all.contains(where: {
                Self.role($0) == kAXPopUpButtonRole as String || Self.role($0) == kAXComboBoxRole as String
            }) else { return }
            if let field = fields.first {
                guard Self.isSecureField(field), Self.characterCount(field) == 0 else { return }
                let labels = Self.promptMessages(window, all)
                if let button = Self.defaultButton(of: window),
                   all.contains(where: { CFEqual($0, button) }), Self.role(button) == kAXButtonRole as String,
                   Self.window(of: field).map({ CFEqual($0, window) }) == true,
                   Self.window(of: button).map({ CFEqual($0, window) }) == true,
                   DialogSignals.mayRequestTokenMatch(labels: labels, count: Self.characterCount(field),
                       unchanged: Self.isFocused(field), autoConfirm: Self.submits) {
                    guard stillCurrent(), Self.isFocused(field), Self.isEmpty(field),
                          Self.defaultButton(of: window).map({ CFEqual($0, button) }) == true,
                          LockScreenInput.keyPressCount == keys, Self.pointerButtonCount == clicks else { return }
                    _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
                    return
                }
            }
            guard Self.focusIsIn(window) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check() }
    }

    /// Touch ID panel (LocalAuthentication): on a match, switch it to its password field and
    /// fill and submit that, as an administrator dialog. Touch ID had the grace period first.
    private func deliverPanel(to id: AXUIElement, pid: pid_t, keys: UInt32, clicks: UInt32) {
        guard Self.sessionAllowsTyping, let panel = Self.touchIDPanel(), panel.kind == .panel,
              CFEqual(panel.window, id), panel.pid == pid, Self.focusIsIn(id),
              Self.pointerButtonCount == clicks, LockScreenInput.keyPressCount == keys,
              let token = pendingScan.token, pendingScan.finish(token),
              AXUIElementPerformAction(panel.button, kAXPressAction as CFString) == .success else { return }
        let epoch = generation
        let until = Date().addingTimeInterval(2)
        panelHandoff = (pid, until)
        // The password field appears and takes focus a moment later.
        func attempt(_ left: Int) {
            guard self.generation == epoch, self.panelHandoff?.until == until else { return }
            guard left > 0, Date() < until, Self.pointerButtonCount == clicks, Self.sessionAllowsTyping, Self.focusIsIn(id) else { self.panelHandoff = nil; return }
            if let (field, owner) = Self.focusedSystemField(), owner == pid, Self.characterCount(field) != nil, !DialogSignals.stillTyping(),
               Self.window(of: field).map({ CFEqual($0, id) }) == true {
                let keys = LockScreenInput.keyPressCount
                self.handled.append(Handled(element: field, kind: .system, keys: keys))
                // The field is now the prompt: the next poll must not take it for a new one.
                self.activePrompt = (field, .system, pid)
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
    /// What the user typed there is cleared first, and a key pressed before the prompt is confirmed
    /// starts this over (`retries`) once the typing pauses.
    ///
    /// Then by setting the field's value through Accessibility: one atomic change of that very
    /// element, so no keystroke can land elsewhere if focus moves. Fields that refuse it get
    /// keystrokes, stopped the moment the field loses focus. Either way the field must then hold
    /// exactly the password's length before anything is submitted, and submitting presses the
    /// dialog's default button itself (Return only when it has none, with the field focused).
    private static func fill(_ field: AXUIElement, in window: AXUIElement?, pid: pid_t, submit: Bool,
                             originalKeys keys: UInt32, retries: Int = 2, clearing: Bool = true, asked: String? = nil) {
        let epoch = shared.generation
        let clicks = pointerButtonCount
        guard let window, isSecureField(field), isFocused(field),
              let initialCount = characterCount(field), LockScreenInput.keyPressCount == keys,
              !StalePasswordGuard.rejected, var password = LoginPasswordStore.load() else {
            // Without a stored password another scan would change nothing.
            if !LoginPasswordStore.isConfigured || StalePasswordGuard.rejected, let token = shared.pendingScan.token { _ = shared.pendingScan.finish(token) }
            return
        }
        defer { password.resetBytes(in: 0..<password.count) }
        let expected = LockScreenUnlockCoordinator.utf16Count(password)
        guard expected > 0 else { return }
        // A focused password field holds secure input: another owner means the keyboard went elsewhere.
        let live = {
            guard shared.generation == epoch, sessionAllowsTyping, !HelperManager.shared.sealPending,
                  pointerButtonCount == clicks, LockScreenInput.keyPressCount == keys,
                  DialogSignals.secureInputPID().map({ $0 == pid }) ?? true,
                  // Disabled while the dialog checks what the user just submitted.
                  isEnabled(field) else { return false }
            let all = descendants(of: window, requireComplete: true)
            let fields = all.filter(isSecureField)
            let pin = promptMessages(window, all).contains(where: DialogSignals.mentionsPIN)
            // The window went on to another request: the match was not for that one.
            guard !promptChanged(window, from: asked) else { return false }
            return DialogSignals.samePasswordTarget(
                sameWindow: Self.window(of: field).map { CFEqual($0, window) } == true,
                sameField: fields.count == 1 && CFEqual(fields[0], field), focused: isFocused(field),
                secure: isSecureField(field), pin: pin,
                unchanged: pointerButtonCount == clicks && LockScreenInput.keyPressCount == keys)
        }

        // Recheck after loading: input may have arrived during the lookup.
        guard live(), characterCount(field) == initialCount else { return }
        func written() {
            if let token = shared.pendingScan.token { _ = shared.pendingScan.finish(token) }
            if let i = shared.handled.firstIndex(where: { CFEqual($0.element, field) || CFEqual($0.element, window) }) {
                shared.handled[i].written = true
                if !submit { shared.handled[i].sent = (Date(), keys, clicks) }
                if let text = Self.fingerprint(window) { shared.answered.insert(text) }
            }
        }
        /// After a key of the user's: once they pause, everything is checked and filled again.
        func again(until limit: Date = Date().addingTimeInterval(DialogSignals.typingPatience)) {
            guard retries > 0, shared.generation == epoch, pointerButtonCount == clicks, Date() < limit,
                  isFocused(field) else { return }
            guard !DialogSignals.stillTyping() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { again(until: limit) }
                return
            }
            fill(field, in: window, pid: pid, submit: submit, originalKeys: LockScreenInput.keyPressCount, retries: retries - 1, asked: asked)
        }
        var settable: DarwinBoolean = false
        let writable = AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
        if initialCount > 0 {
            guard clearing else { return }
            written()
            // Seen empty before the password goes in: it is never added to other characters.
            if !writable || AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString) != .success {
                guard LockScreenUnlockCoordinator.erase(initialCount, in: pid, canContinue: live) else { return again() }
            }
            let limit = DispatchTime.now() + .milliseconds(400)
            func awaitEmpty() {
                guard shared.generation == epoch, pointerButtonCount == clicks else { return }
                guard LockScreenInput.keyPressCount == keys else { return again() }
                if characterCount(field) == 0 {
                    return fill(field, in: window, pid: pid, submit: submit, originalKeys: keys, retries: retries, clearing: false, asked: asked)
                }
                guard DispatchTime.now() < limit else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(15)) { awaitEmpty() }
            }
            return awaitEmpty()
        }
        var placed = false
        if writable, let text: CFString = password.withUnsafeBytes({ raw in
               guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
               return CFStringCreateWithBytes(nil, base, raw.count, CFStringBuiltInEncodings.UTF8.rawValue, false)
           }) {
            guard live(), DialogSignals.untouched(count: characterCount(field), originalKeys: keys,
                                                  currentKeys: LockScreenInput.keyPressCount) else { return }
            written()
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
            written()
            guard characterCount(field) == 0 else { return }
            guard LockScreenUnlockCoordinator.postPassword(password, to: pid, submit: false, canContinue: {
                      live() && LockScreenInput.keyPressCount == keys
                  }) else { return again() }
        }
        guard submit else { return }
        let prompt = fingerprint(window)
        func sent() {
            if let i = shared.handled.firstIndex(where: { CFEqual($0.element, window) }) {
                shared.handled[i].sent = (Date(), keys, clicks)
            }
        }
        func mayConfirm() -> Bool {
            let count = characterCount(field)
            let sameTarget = live()
            return DialogSignals.canConfirm(expected: expected, current: count, originalKeys: keys,
                                            currentKeys: LockScreenInput.keyPressCount, sameTarget: sameTarget)
        }
        let deadline = DispatchTime.now() + .milliseconds(300)
        func checkConfirmation(previous: Int) {
            if LockScreenInput.keyPressCount != keys { return again() }
            // The whole tree is only walked for the press itself (`mayConfirm`), not on every wait.
            guard shared.generation == epoch, DispatchTime.now() <= deadline, submits,
                  isFocused(field), pointerButtonCount == clicks, LockScreenInput.keyPressCount == keys, let n = characterCount(field),
                  n >= previous, n <= expected else { return }
            if n == expected {
                let button = defaultButton(of: window)
                guard mayConfirm() else { return }
                let pressed = button.map { AXUIElementPerformAction($0, kAXPressAction as CFString) }
                if pressed == nil || pressed == .actionUnsupported, mayConfirm() {
                    LockScreenUnlockCoordinator.postReturn(to: pid)
                }
                sent()
                // An unreadable field says nothing: only a window that no longer exists is gone.
                judge(keys: keys, clicks: clicks, gone: {
                    var role: CFTypeRef?
                    return AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .invalidUIElement
                }, asking: { characterCount(field) == 0 },
                   hidden: { isDismissed(window) }, changed: { promptChanged(window, from: prompt) })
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

    /// The focused element, when it is the only password field of its window in one of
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
              !isGone(window as! AXUIElement) else { return nil }
        let all = descendants(of: window as! AXUIElement, requireComplete: true)
        let secure = all.filter(isSecureField)
        guard secure.count == 1, CFEqual(secure[0], field) else { return nil }
        let messages = promptMessages(window as! AXUIElement, all)
        guard !messages.contains(where: DialogSignals.mentionsPIN) else { return nil }
        // A PIN sheet may drop the label when switching to its secure field.
        if identifier == "com.apple.LocalAuthentication.UIAgent", Status.tokenActive,
           !messages.contains(where: { text in passwordWords.contains { text.lowercased().contains($0) } }) {
            return nil
        }
        return (field, pid)
    }

    private static func promptMessages(_ window: AXUIElement, _ elements: [AXUIElement]) -> [String] {
        var texts = [string(window, kAXTitleAttribute)].compactMap { $0 }
        for element in elements {
            let type = role(element)
            if type == kAXStaticTextRole as String, let text = stringValue(element) { texts.append(text) }
            if type == kAXTextFieldRole as String || type == kAXButtonRole as String {
                for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
                    if let label = string(element, attribute) { texts.append(label) }
                }
            }
        }
        return texts
    }

    /// Apple's processes that draw the Touch ID panel: LocalAuthentication for apps, and
    /// SecurityAgent for administrator rights once a smart card is paired.
    private static let panelAgents: Set<String> = ["com.apple.LocalAuthentication.UIAgent", "com.apple.SecurityAgent"]
    private static let tokenWatcher = TKTokenWatcher()

    private typealias Panel = (window: AXUIElement, pid: pid_t, kind: Kind, button: AXUIElement, sheet: Bool)

    private static func touchIDPanel() -> Panel? {
        for identifier in panelAgents.sorted() {
            for agent in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) where !agent.isTerminated {
                // SecurityAgent's password dialogs have their own path: only its PIN prompts count here.
                if let panel = touchIDPanel(of: agent.processIdentifier, identifier),
                   identifier != "com.apple.SecurityAgent" || panel.kind == .pinPanel { return panel }
            }
        }
        return nil
    }

    /// The confirmation button of SecurityAgent's blank PIN sheet (account menu, PIN, OK), when
    /// confirming it can only ask Mugshot's own token for a face check.
    private static func accountSheetButton(_ window: AXUIElement, _ all: [AXUIElement], pid: pid_t) -> AXUIElement? {
        let fields = all.filter { role($0) == kAXTextFieldRole as String }
        guard appleIdentifier(pid) == "com.apple.SecurityAgent", fields.count == 1, isSecureField(fields[0]),
              isEnabled(fields[0]), !all.contains(where: { role($0) == kAXComboBoxRole as String }) else { return nil }
        let accounts = all.filter { role($0) == kAXPopUpButtonRole as String }.map { stringValue($0) ?? "" }
        let buttons = all.filter { role($0) == kAXButtonRole as String }
        let labels = buttons.map { string($0, kAXDescriptionAttribute) ?? string($0, kAXTitleAttribute) ?? "" }
        guard let index = DialogSignals.pinConfirmIndex(labels), isEnabled(buttons[index]),
              DialogSignals.maySubmitAccountSheet(
                accounts: accounts, user: [NSUserName(), NSFullUserName()], messages: promptMessages(window, all),
                count: characterCount(fields[0]), onlyMugshotCard: DialogSignals.onlyMugshotCard(tokenWatcher.tokenIDs),
                unchanged: DialogSignals.secureInputPID().map { $0 == pid } ?? true, autoConfirm: submits)
        else { return nil }
        return buttons[index]
    }

    private static func touchIDPanel(of pid: pid_t, _ identifier: String) -> Panel? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty,
              appleIdentifier(pid) == identifier else { return nil }
        guard let index = focusedIndex(in: windows) else { return nil }
        let window = windows[index]
        let all = descendants(of: window, requireComplete: true)
        guard !all.isEmpty else { return nil }
        if let button = accountSheetButton(window, all, pid: pid) { return (window, pid, .pinPanel, button, true) }
        // AX attributes are cross-process calls. Read each label once, and require
        // independent PIN context so a button cannot corroborate its own title.
        var messages = [string(window, kAXTitleAttribute)].compactMap { $0 }
        var buttons: [AXUIElement] = []
        var labels: [String] = []
        var passwords: [AXUIElement] = []
        var hasPINButton = false
        for element in all {
            guard let type = role(element) else { return nil }
            if type == kAXTextFieldRole as String { return nil }
            if type == kAXStaticTextRole as String {
                if let text = stringValue(element) ?? string(element, kAXDescriptionAttribute) { messages.append(text) }
            }
            guard type == kAXButtonRole as String else { continue }
            let titles = [string(element, kAXTitleAttribute), string(element, kAXDescriptionAttribute)].compactMap { $0 }
            let label = titles.joined(separator: " ").lowercased()
            if passwordWords.contains(where: { label.contains($0) }) { passwords.append(element) }
            if DialogSignals.mentionsPIN(label) { hasPINButton = true }
            buttons.append(element)
            labels.append(titles.first(where: DialogSignals.isPINChoice) ?? "")
        }
        if hasPINButton || messages.contains(where: DialogSignals.mentionsPIN) {
            guard let i = DialogSignals.pinChoiceIndex(labels: labels, messages: messages,
                                                        hasPasswordChoice: !passwords.isEmpty) else { return nil }
            return (window, pid, .pinPanel, buttons[i], false)
        }
        guard passwords.count == 1 else { return nil }
        return (window, pid, .panel, passwords[0], false)
    }

    private static let passwordWords = ["password", "passwort", "contraseña", "mot de passe", "wachtwoord",
                                        "senha", "пароль", "パスワード", "암호", "비밀번호", "密码", "密碼"]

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
    static func openDialog(allowRestore: Bool = false,
                           report: (DialogSignals.ReviewNotice?) -> Void = { _ in }) -> (AXUIElement, Kind, pid_t)? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.SecurityAgent")
                .first(where: { !$0.isTerminated }) else { return nil }
        let pid = agent.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty,
              appleIdentifier(pid) == "com.apple.SecurityAgent" else { return nil }
        let focused = focusedIndex(in: windows)
        report(DialogSignals.ReviewNotice.notice(count: windows.count, hasUniqueFocus: focused != nil))
        let mayRestore = focused == nil && windows.count == 1 && (allowRestore || shared.pendingScan.token != nil) && shared.activePrompt.map { current in
            current.kind.needsAccount && current.pid == pid && CFEqual(current.element, windows[0])
        } == true && UserDefaults.standard.bool(forKey: "faceid.adminRestoreFocusAfterClick")
            && DialogSignals.secureInputPID().map { $0 == pid } != false
            && !anotherPromptHasFocus()
        guard let index = focused ?? (mayRestore ? 0 : nil) else { return nil }
        let window = windows[index]
        let all = descendants(of: window, requireComplete: true)
        let fields = all.filter { role($0) == kAXTextFieldRole as String }
        let secure = fields.filter { subrole($0) == kAXSecureTextFieldSubrole as String }
        guard secure.count == 1 else { return nil }
        let texts = promptMessages(window, all)
        guard !texts.contains(where: DialogSignals.mentionsPIN) else { return nil }
        if let name = fields.first(where: { !CFEqual($0, secure[0]) }) {
            guard fields.count == 2, userIsAdminCached, administratorNameCanBeFilled(name) else { return nil }
            if texts.contains(where: mentionsKeychain) {
                return (window, .keychainAdmin, pid)
            }
            return (window, .admin, pid)
        }
        guard texts.contains(where: mentionsKeychain) else { return nil }
        return (window, .keychain, pid)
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
        guard stringValue(field) == "", sessionAllowsTyping, LockScreenInput.keyPressCount == keys else { return false }
        if let token = shared.pendingScan.token { _ = shared.pendingScan.finish(token) }
        // As macOS itself fills it: the full name, if the system finds this account by it.
        let full = NSFullUserName()
        let name = !full.isEmpty && getpwnam(full)?.pointee.pw_uid == getuid() ? full : NSUserName()
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString,
              name as CFString) == .success else { return false }
        return stringValue(field) == name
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

    /// Unless the element says it is disabled.
    private static func isEnabled(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value) == .success else { return true }
        return (value as? Bool) ?? true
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

    /// Apple's prompt hosts, which may keep a closed window and show it again for the next request.
    private static let windowReusers: Set<String> = ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent"]

    /// The prompt's window is no longer among its app's windows, though it may still exist. Only a
    /// successful read says so, and only for a window (never a sheet) of the hosts above.
    static func isDismissed(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0,
              let identifier = appleIdentifier(pid), windowReusers.contains(identifier),
              let window = role(element) == kAXWindowRole as String ? element : window(of: element),
              role(window) == kAXWindowRole as String else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return false }
        return !windows.contains { CFEqual($0, window) }
    }

    /// The title and fixed texts of a dialog, or nil when its tree cannot be read whole.
    private static func fingerprint(_ window: AXUIElement) -> String? {
        let all = descendants(of: window, requireComplete: true)
        guard !all.isEmpty else { return nil }
        let texts = [string(window, kAXTitleAttribute)].compactMap { $0 }
            + all.filter { role($0) == kAXStaticTextRole as String }.compactMap(stringValue)
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }
    /// Only two successful reads that differ count as a change.
    private static func promptChanged(_ window: AXUIElement, from before: String?) -> Bool {
        guard let before, let now = fingerprint(window) else { return false }
        return now != before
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
