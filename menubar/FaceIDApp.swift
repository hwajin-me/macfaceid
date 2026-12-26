// FaceIDApp — app menu bar complète : menu brandé, fenêtres d'enrôlement et de
// réglages, supervision du daemon Face ID.
import AppKit
import SwiftUI
import ServiceManagement
import Sparkle
import LocalAuthentication

@available(macOS 15.0, *)
extension AppController: LAEnvironment.Observer {
    nonisolated func environment(_ environment: LAEnvironment, stateDidChangeFromOldState oldState: LAEnvironment.State) {
        let old = oldState.biometry
        let new = environment.state.biometry
        guard old?.isUsable != new?.isUsable || old?.biometryType != new?.biometryType ||
                old?.isEnrolled != new?.isEnrolled || old?.isLockedOut != new?.isLockedOut else { return }
        DispatchQueue.main.async { [weak self] in
            guard self?.interactive == true, LockScreenDestination.peerSessionActive else { return }
            SecurityDialogFace.shared.invalidateBiometry()
            NotificationCenter.default.post(name: .mugshotAuthenticationChanged, object: nil)
        }
    }
}

// ---------- supervision du daemon ----------
@MainActor final class DaemonController {
    private var events = Data()
    private var output: FileHandle?
    private func attachApproval(_ process: Process) {
        let input = Pipe(), log = Pipe()
        process.standardInput = input
        process.standardOutput = log
        events.removeAll()
        // A daemon that was replaced never ends its scans.
        (NSApp.delegate as? AppController)?.scanChanged(nil)
        output = log.fileHandleForReading
        output?.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, let process, self.proc === process else { return }
                self.events.append(data)
                while let end = self.events.firstIndex(of: 10) {
                    let line = String(decoding: self.events[..<end], as: UTF8.self)
                    self.events.removeSubrange(...end)
                    let fields = line.split(separator: " ")
                    if fields == ["SCAN_BEGIN"] { (NSApp.delegate as? AppController)?.scanChanged(1); continue }
                    if fields == ["SCAN_END"] { (NSApp.delegate as? AppController)?.scanChanged(-1); continue }
                    if fields == ["AUTHZ_DEFERRED"] { SecurityDialogFace.shared.noteAuthorizationDeferred(); continue }
                    if fields.count == 2, fields[0] == "PEER_CANCEL", let nonce = Data(base64Encoded: String(fields[1])) {
                        PeerApproval.shared.cancel(nonce: nonce)
                        continue
                    }
                    guard fields.count == 2, ["PEER_SUDO", "PEER_AUTHZ", "PEER_UNLOCK"].contains(fields[0]),
                          let nonce = Data(base64Encoded: String(fields[1])), nonce.count == 32 else { continue }
                    let id = String(fields[1])
                    PeerApproval.shared.request(nonce: nonce, purpose: fields[0] == "PEER_AUTHZ" ? .authorization : (fields[0] == "PEER_UNLOCK" ? .unlock : .sudo),
                        // Acknowledged only once the other Mac is reached: the engine stops waiting
                        // after 8 s without it, so an offline Mac or a hung app cannot hold the prompt.
                        onStarted: { [weak process] in
                            guard let process, process.isRunning else { return }
                            try? input.fileHandleForWriting.write(contentsOf: Data("\(id) PENDING\n".utf8))
                        }) { [weak self, weak process] approved in
                        guard let process, self?.proc === process, process.isRunning else { return }
                        let answer = approved ? PeerApproval.shared.engineProof.map { "APPROVED " + $0 } ?? "DENIED" : "DENIED"
                        try? input.fileHandleForWriting.write(contentsOf: Data("\(id) \(answer)\n".utf8))
                    }
                }
                if self.events.count > 8192 { self.events.removeAll() }
            }
        }
    }

    private var proc: Process?
    var env: [String: String] = [:]
    /// The paired-Mac requirement the running engine was started with.
    private(set) var startedPeerRequired = false
    var onExit: (() -> Void)?

    var isRunning: Bool { proc?.isRunning ?? false }

    /// Two launchctl runs: once per launch, not at every engine restart.
    private static var legacyRetired = false

    /// No engine came up: reported like an exit, so the supervisor keeps trying with backoff.
    private func failedToStart() {
        output?.readabilityHandler = nil
        output = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, self.proc == nil else { return }
            self.onExit?()
        }
    }

    var uninstalling = false
    func start() {
        guard !uninstalling, RecognitionEnvironment.shared.allowed, !isRunning else { return }
        if !Self.legacyRetired {
            do {
                try LegacyAgentMigration.retire()
                Self.legacyRetired = true
            } catch {
                NSLog("faceid: échec migration ancien service: \(error.localizedDescription)")
                failedToStart()
                return
            }
        }
        let (exe, args) = Run.faceidCmd(["daemon"])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if !Paths.bundled {   // Native development binary runs from the project root.
            p.currentDirectoryURL = URL(fileURLWithPath: Paths.root)
        }
        var e = ProcessInfo.processInfo.environment

        e.merge(Paths.childEnv) { _, n in n }
        e.merge(env) { _, n in n }
        e["FACEID_PEER_REQUIRED"] = PeerApproval.shared.required ? "1" : "0"
        startedPeerRequired = PeerApproval.shared.required
        attachApproval(p)
        p.environment = e
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.stopping === ended { self.stopping = nil }
                guard self.proc === ended else { return }
                self.stop()
                self.onExit?()
            }
        }
        do { try p.run(); proc = p }
        catch {
            NSLog("faceid: échec démarrage daemon: \(error)")
            failedToStart()
        }
    }

    /// The engine told to stop, until it is gone: a new one must not meet it at the socket.
    private var stopping: Process?
    var isStopping: Bool { stopping?.isRunning == true }

    func stop() {
        if let proc, proc.isRunning {
            stopping = proc
            proc.terminate()
        }
        proc = nil
        output?.readabilityHandler = nil
        output = nil
        PeerApproval.shared.abortRequest()
    }
}

// ---------- en-tête brandé du menu ----------
/// What Face ID does right now, one line per place it works in.
struct MenuHeader: View {
    var running: Bool
    var enrolled: Bool
    var lockScreen: Bool
    var terminal: Bool
    var administrator: Bool
    /// An access condition is not met: nothing is recognized, whatever is set up.
    var blocked: Bool

    private var ready: [Bool] {
        [lockScreen, running && terminal, running && administrator].map { $0 && enrolled && !blocked }
    }
    private var activeCount: Int { ready.filter { $0 }.count }
    private var accent: Color { activeCount > 0 ? Brand.statusGreen : .orange }
    private var label: String {
        if !enrolled { return L("menu.status.noface") }
        if blocked { return L("menu.status.blocked") }
        if activeCount == ready.count { return L("menu.status.ready") }
        if activeCount > 0 { return String(format: L("menu.status.partial"), activeCount, ready.count) }
        if !running { return L("menu.status.stopped") }
        return L("menu.status.setup")
    }

    private func capability(_ title: String, glyph: MugshotGlyph, setUp: Bool, ready: Bool) -> some View {
        HStack(spacing: 8) {
            MugshotIcon(glyph: glyph, size: 16)
                .foregroundStyle(ready ? Brand.statusGreen : Color.secondary)
            Text(title).font(.system(size: 12, weight: .medium))
            Spacer(minLength: 8)
            Text(ready ? L("menu.capability.ready") : setUp ? L("home.privileged.paused") : L("menu.capability.setup"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                MugshotMascot(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mugshot").font(.system(size: 15, weight: .bold))
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Circle().fill(accent).frame(width: 7, height: 7)
                        Text(label)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            Divider().opacity(0.7)
            VStack(spacing: 7) {
                capability(L("menu.capability.lock"), glyph: .session, setUp: lockScreen, ready: ready[0])
                capability(L("menu.capability.terminal"), glyph: .terminal, setUp: terminal, ready: ready[1])
                capability(L("components.admin.title"), glyph: .admin, setUp: administrator, ready: ready[2])
            }
        }
        .padding(.leading, 17)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(width: 282)
        .overlay(alignment: .leading) {
            Capsule().fill(accent).frame(width: 3).padding(.vertical, 14).padding(.leading, 4)
        }
    }
}

// ---------- mises à jour ----------
extension AppController: SPUUpdaterDelegate {
    // The installer waits for the app to quit. An open sheet (the setup) makes AppKit decline, and
    // the "sudo will ask for the password" warning would hold it back too.
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { AppController.prepareToQuitForUpdate() }
    }
    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { AppController.prepareToQuitForUpdate() }
    }
    private static func prepareToQuitForUpdate() {
        suppressQuitWarning = true
        for window in NSApp.windows { window.attachedSheet?.preventsApplicationTerminationWhenModal = false }
    }
}

// ---------- contrôleur principal ----------
@MainActor final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let daemon = DaemonController()
    let lockScreenUnlock = LockScreenUnlockCoordinator()
    let enroll = EnrollController()
    /// Updates from the GitHub releases (scripts/release.sh). nil in local builds, which have no feed.
    private(set) lazy var updater: SPUStandardUpdaterController? =
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil ? nil :
        SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    var onboardingWC: NSWindowController?
    var settingsWC: NSWindowController?

    private var loginLaunch = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // keyAEPropData ('prdt') carries keyAELaunchedAsLogInItem ('lgit').
        loginLaunch = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: 0x70726474)?.enumCodeValue == 0x6c676974
    }

    func applyMenuIcon() {
        guard let button = statusItem.button else { return }
        let icon = UserDefaults.standard.string(forKey: "faceid.menuIcon") ?? "default"
        let symbols = ["face": "faceid", "shield": "checkmark.shield", "camera": "camera"]
        let image = symbols[icon].flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: "Mugshot") }
            ?? Bundle.main.path(forResource: "menubar-icon", ofType: "png").flatMap { NSImage(contentsOfFile: $0) }
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        menuImage = image
        button.image = image
        showPromptNotice(SecurityDialogFace.shared.reviewNotice)
    }

    private func promptMessage(_ notice: DialogSignals.ReviewNotice) -> String {
        switch notice {
        case .multiple(let count): return String(format: L("dialog.review.multiple"), count)
        case .needsAttention: return L("dialog.review.focus")
        }
    }

    private func showPromptNotice(_ notice: DialogSignals.ReviewNotice?) {
        guard let button = statusItem.button else { return }
        switch notice {
        case .multiple(let count): button.title = " \(count)"
        case .needsAttention: button.title = " !"
        case nil: button.title = ""
        }
        button.imagePosition = notice == nil ? .imageOnly : .imageLeading
        button.toolTip = notice.map(promptMessage) ?? "Mugshot"
        button.setAccessibilityLabel(button.toolTip)
    }

    private var menuImage: NSImage?
    private var scans = 0
    private var pulse: Timer?

    /// The icon breathes while the engine scans; with Reduce Motion it is only dimmed.
    /// `nil` forgets all scans.
    func scanChanged(_ delta: Int?) {
        scans = delta.map { max(0, scans + $0) } ?? 0
        guard scans > 0 else { return stopPulse() }
        guard pulse == nil, let base = menuImage else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            statusItem.button?.image = Self.faded(base, 0.5)
            return
        }
        let frames = (0..<16).map { Self.faded(base, 0.65 + 0.35 * cos(Double($0) / 16 * 2 * .pi)) }
        var next = 0
        let started = Date()
        let timer = Timer(timeInterval: 1.0 / 16, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // No scan lasts this long: a lost end must not leave the icon moving.
                guard let self, Date().timeIntervalSince(started) < 90 else { self?.scanChanged(nil); return }
                next = (next + 1) % frames.count
                self.statusItem.button?.image = frames[next]
            }
        }
        // Also while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        pulse = timer
    }

    private func stopPulse() {
        pulse?.invalidate()
        pulse = nil
        statusItem.button?.image = menuImage
    }

    private static func faded(_ image: NSImage, _ alpha: Double) -> NSImage {
        let copy = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            return true
        }
        copy.isTemplate = true
        return copy
    }

    func applyVisibility() {
        let defaults = UserDefaults.standard
        let dock = defaults.bool(forKey: "faceid.showDock")
        statusItem.isVisible = !dock || defaults.bool(forKey: "faceid.showMenuBar")
        NSApp.setActivationPolicy(dock ? .regular : .accessory)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        UserDefaults.standard.register(defaults: ["faceid.showMenuBar": true])
        applyVisibility()
        let menu = NSMenu()
        let appMenu = NSMenu()
        let root = NSMenuItem()
        menu.addItem(root)
        root.submenu = appMenu
        appMenu.addItem(withTitle: L("menu.open"), action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: L("onb.close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        HelperManager.shared.refreshSealState()
        // Let Launch Services finish launching us before the old instance quits.
        // Start only one recognition daemon and lock-screen observer at a time.
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--resume-from"), index + 1 < args.count,
           let pid = Int32(args[index + 1]), pid != ProcessInfo.processInfo.processIdentifier,
           let previous = NSRunningApplication(processIdentifier: pid),
           previous.bundleURL == Bundle.main.bundleURL {
            Task { @MainActor in
                for _ in 0..<100 where !previous.isTerminated {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard previous.isTerminated else {
                    AppController.suppressQuitWarning = true
                    NSApp.terminate(nil)
                    return
                }
                startApplication(n)
            }
            return
        }
        startApplication(n)
    }

    private func startApplication(_ n: Notification) {
        guard warnIfRunningFromAnUnstableLocation() else {
            AppController.suppressQuitWarning = true
            NSApp.terminate(nil)
            return
        }
        // Only an unexpected exit reaches here (stop() detaches first): bring the engine back so
        // Face ID does not silently stay off until the app is relaunched.
        daemon.onExit = { [weak self] in self?.refresh(); self?.recoverDaemon() }
        SecurityDialogFace.shared.noticeChanged = { [weak self] in self?.showPromptNotice($0) }
        applyMenuIcon()
        let environment = RecognitionEnvironment.shared
        environment.changed = { [weak self] allowed in
            guard let self else { return }
            if allowed && !self.daemon.uninstalling {
                if self.daemon.isStopping { self.startWhenStopped(attempts: 30) }
                else { self.startDaemon() }
                self.lockScreenUnlock.start()
            } else {
                self.pendingRestart?.cancel()
                self.lockScreenUnlock.stop()
                self.stopDaemon()
            }
        }
        LockScreenSetupFlow.sealEnrollment = { reply in
            HelperManager.shared.sealEnrollment(threshold: Settings.shared.threshold, completion: reply)
        }
        LockScreenSetupFlow.sealIsCurrent = {
            HelperManager.shared.refreshSealState()
            return HelperManager.shared.sealUsable
        }
        LockScreenSetupFlow.installIsProtected = { InstallIntegrity.isProtected() }
        LockScreenUnlockCoordinator.peerStepRequired = { PeerApproval.sealRequiresPeer }
        PeerApproval.shared.start()
        if #available(macOS 15.0, *) { LAEnvironment.currentUser.addObserver(self) }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(pauseInteractiveWork), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resumeInteractiveWork), name: name, object: nil)
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(pauseInteractiveWork),
                                name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(resumeInteractiveWork),
                                name: .init("com.apple.screenIsUnlocked"), object: nil)
        // The engine only trusts peer approvals for this Mac's own sealed key: a seal from before
        // that pin (or for another key) is resealed once, with an administrator confirmation.
        // Without a readable key a new seal would be no better, only another password prompt at login.
        if PeerApproval.sealRequiresPeer, !PeerApproval.shared.ownPublicKey.isEmpty,
           HelperManager.sealEntry()?["requesterKey"] as? String != PeerApproval.shared.ownPublicKey {
            HelperManager.shared.scheduleSeal()
        }
        resumeInteractiveWork()
        NotchHaptics.shared.start()
        _ = updater   // starts the scheduled checks
        environment.start()
        // iCloud can deliver several changes in a row, often ones that do not touch the engine:
        // restart only when its environment changed, once the burst settles.
        PreferenceSync.shared.applied = { [weak self] in self?.restartDaemonIfChanged() }
        PreferenceSync.shared.start()
        HistorySync.shared.start()
        ProfileAutoSync.shared.start()
        refresh()

        // Capture before first-time registration so a manual first launch still offers setup.
        let wasLoginItem = loginEnabled
        // Auto-inscription au démarrage (une seule fois) : l'app + le daemon se
        // lanceront à l'ouverture de session. Réversible via le menu.
        if #available(macOS 13.0, *) {
            let key = "faceid.autoLoginRegistered"
            if !UserDefaults.standard.bool(forKey: key) {
                try? SMAppService.mainApp.register()
                UserDefaults.standard.set(SMAppService.mainApp.status == .enabled, forKey: key)
            }
        }

        // SMAppService may send a default open event without the login marker.
        // Registered launches stay quiet. Reopen, the menu and explicit setup still work.
        let userLaunched = !wasLoginItem && !loginLaunch &&
            !CommandLine.arguments.contains("--resume-from") &&
            (n.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? false)
        if CommandLine.arguments.contains("--setup") || (userLaunched && !Status.enrolled) {
            UserDefaults.standard.set(true, forKey: LockScreenSetupFlow.pendingKey)
        }
        if userLaunched || CommandLine.arguments.contains("--setup") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                // Sans visage enrôlé, l'enrôlement est la seule chose à faire : on y va
                // directement plutôt que d'afficher des réglages inertes.
                if Status.enrolled { self.openSettings() } else { self.openOnboarding() }
            }
        }
        // Drapeaux internes pour régénérer les captures de la documentation. Sans eux,
        // l'écran d'enrôlement ne s'ouvre qu'en l'absence de visage enregistré, donc
        // impossible à photographier sur une machine où l'app est déjà configurée.
        if CommandLine.arguments.contains("--open-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.openSettings() }
        }
        if CommandLine.arguments.contains("--open-enrollment") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.openOnboarding() }
        }
    }

    private var interactive = false
    private var pendingResume: Task<Void, Never>?

    func applicationDidBecomeActive(_ notification: Notification) {
        if !interactive, LockScreenDestination.peerSessionActive { resumeInteractiveWork() }
    }

    @objc private func pauseInteractiveWork() {
        pendingResume?.cancel()
        interactive = false
        NotificationCenter.default.post(name: .mugshotSessionInactive, object: nil)
        SecurityDialogFace.shared.stop()
        // Closing the panel cancels capture and invalidates pending camera permission callbacks.
        switch enroll.phase {
        case .intro, .scanning, .betweenPasses: onboardingWC?.close()
        default: break
        }
    }

    @objc private func resumeInteractiveWork() {
        guard !daemon.uninstalling, !interactive else { return }
        pendingResume?.cancel()
        // Workspace and distributed notifications can precede the console handoff.
        // Coalesce them and bound retries while the desktop is still locked.
        pendingResume = Task { @MainActor [weak self] in
            for delay in [0, 200, 500, 1000, 2000, 3000] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self, !self.daemon.uninstalling else { return }
                guard LockScreenDestination.peerSessionActive else { continue }
                self.interactive = true
                SecurityDialogFace.shared.invalidateBiometry()
                SecurityDialogFace.shared.start()
                NotificationCenter.default.post(name: .mugshotAuthenticationChanged, object: nil)
                return
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        if #available(macOS 15.0, *) { LAEnvironment.currentUser.removeObserver(self) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        stopServices()
    }

    func finishSetupRestart() -> Never {
        // AppKit can decline termination while a SwiftUI sheet is attached.
        // Only reached after Launch Services confirms the replacement instance.
        stopServices()
        exit(EXIT_SUCCESS)
    }

    func prepareForRemoval(_ ready: @escaping (Bool) -> Void) {
        daemon.uninstalling = true
        pendingRestart?.cancel()
        pendingSyncRestart?.cancel()
        NotchHaptics.shared.stop()
        stopServices()
        func waitForExit(_ remaining: Int) {
            guard daemon.isStopping else { ready(true); return }
            guard remaining > 0 else { ready(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { waitForExit(remaining - 1) }
        }
        waitForExit(30)
    }

    // Failure after shutdown must not permanently inhibit the engine. Never
    // restore credentials, enrollment, or permissions that were already removed.
    func removalFailed() {
        guard daemon.uninstalling else { return }
        daemon.uninstalling = false
        PeerApproval.shared.start()
        resumeInteractiveWork()
        NotchHaptics.shared.start()
        if RecognitionEnvironment.shared.allowed {
            lockScreenUnlock.start()
            if daemon.isStopping { startWhenStopped(attempts: 30) }
            else { startDaemon() }
        }
        refresh()
    }

    private func stopServices() {
        pendingResume?.cancel()
        interactive = false
        SecurityDialogFace.shared.stop()
        PeerApproval.shared.stop()
        lockScreenUnlock.stop()
        daemon.stop()
    }

    /// Quitter Mugshot arrête le moteur, donc `sudo` redemande le mot de passe — sans
    /// que rien ne le dise. Le moteur doit rester un processus enfant de l'app : lancé
    /// par launchd, macOS attribuerait la demande caméra au binaire du moteur, qui n'a
    /// pas de `NSCameraUsageDescription`, et la refuserait sans même afficher de
    /// dialogue (c'est le problème que documente scripts/fix-camera-launchd.sh). La
    /// seule chose qu'on puisse corriger, c'est le silence.
    func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
        guard Status.sudoActive, !AppController.suppressQuitWarning else { return .terminateNow }
        // Ne jamais interroger l'utilisateur quand c'est macOS qui ferme la session : une
        // alerte modale à ce moment-là bloque la déconnexion ou l'extinction, et macOS
        // finit par accuser l'app d'empêcher la fermeture.
        guard !isSystemInitiatedQuit else { return .terminateNow }
        let a = NSAlert()
        a.messageText = L("quit.title")
        a.informativeText = L("quit.body")
        a.addButton(withTitle: L("quit.confirm"))
        a.addButton(withTitle: L("quit.cancel"))
        return a.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    /// La désinstallation quitte volontairement : elle ne doit pas déclencher la mise
    /// en garde ci-dessus, puisqu'elle vient précisément de retirer la règle sudo.
    static var suppressQuitWarning = false

    /// Vrai quand la demande d'arrêt vient d'une déconnexion, d'un redémarrage ou d'une
    /// extinction. L'AppleEvent qui accompagne `quit` porte alors une raison ; un
    /// « Quitter » ordinaire n'en porte aucune.
    private var isSystemInitiatedQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        else { return false }
        let systemReasons: [OSType] = [
            OSType(kAELogOut), OSType(kAEReallyLogOut),
            OSType(kAEShowRestartDialog), OSType(kAERestart),
            OSType(kAEShowShutdownDialog), OSType(kAEShutDown),
        ]
        return systemReasons.contains(reason.enumCodeValue)
    }

    /// Recliquer sur l'icône dans le Dock, Spotlight ou le Finder alors que l'app
    /// tourne déjà. Sans ceci, le second lancement ne produisait rien du tout.
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openSettings() }
        return true
    }

    // App menu bar : ne jamais quitter parce qu'une fenêtre se ferme.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }

    // ---------- menu ----------
    func refresh() { buildMenu(running: daemon.isRunning) }

    /// Running from the mounted disk image or the Downloads folder half-works: enrolment
    /// and settings behave, but the privileged helper gets registered from a path that
    /// moves or disappears, and sudo then quietly falls back to the password. Say so
    /// before the user spends time setting things up.
    private func warnIfRunningFromAnUnstableLocation() -> Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let inApplications = path.hasPrefix("/Applications/")
            || path.hasPrefix(NSHomeDirectory() + "/Applications/")
        guard !inApplications else { return true }
        if CommandLine.arguments.contains("--allow-development-location") { return true }

        // Plus de copie vers /Applications depuis l'app : une copie faite par l'utilisateur
        // lui appartient, et le moteur refuse alors sudo, l'écran verrouillé et les invites
        // administrateur (« untrusted-install »). Seul le paquet installe un bundle root.
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("install.untrusted.title")
        a.informativeText = L("install.untrusted.location")
        a.addButton(withTitle: L("move.reveal"))
        a.addButton(withTitle: L("onb.close"))
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
        // Do not start another daemon or request TCC permissions for this copy.
        return false
    }

    func buildMenu(running: Bool) {
        let m = NSMenu()
        m.delegate = self
        populateMenu(m, running: running)
        statusItem.menu = m
    }

    /// Les autorisations peuvent changer dans Réglages Système pendant que Mugshot
    /// tourne. Recomposer juste avant l'affichage empêche le menu de mentir sur l'état.
    func menuWillOpen(_ menu: NSMenu) {
        HelperManager.shared.refreshSealState()
        populateMenu(menu, running: daemon.isRunning)
    }

    private func populateMenu(_ m: NSMenu, running: Bool) {
        m.removeAllItems()
        let enrolled = Status.enrolled
        // sudo, administrator prompts and the lock screen are only ready when the engine
        // would accept a privileged check: protected install and current seal.
        let protectedInstall = InstallIntegrity.isProtected()
        let privilegedReady = protectedInstall && HelperManager.shared.sealUsable
        let lockScreenReady = enrolled
            && Settings.shared.screenUnlockEnabled
            && LoginPasswordStore.isConfigured
            && LockScreenAccessibility.isTrusted
            && privilegedReady

        let header = NSMenuItem()
        let hv = NSHostingView(rootView: MenuHeader(
            running: running,
            enrolled: enrolled,
            lockScreen: lockScreenReady,
            terminal: Status.sudoActive && privilegedReady,
            administrator: Status.adminActive && privilegedReady,
            blocked: !RecognitionEnvironment.shared.allowed
        ))
        hv.frame = NSRect(origin: .zero, size: hv.fittingSize)   // as tall as the language needs
        header.view = hv
        m.addItem(header)
        m.addItem(.separator())

        if let notice = SecurityDialogFace.shared.reviewNotice {
            let guidance = NSMenuItem(title: promptMessage(notice), action: nil, keyEquivalent: "")
            guidance.isEnabled = false
            m.addItem(guidance)
            m.addItem(.separator())
        }

        if !protectedInstall {
            m.addItem(item(L("install.untrusted.menu"), #selector(openSettings), "", "exclamationmark.triangle.fill"))
        } else if HelperManager.shared.sealNeedsAttention {
            m.addItem(item(HelperManager.shared.sealMessage, #selector(openSettings), "", "exclamationmark.triangle.fill"))
        }
        // Icons only where they say something: a warning, or what starts the camera.
        m.addItem(item(L("menu.open"), #selector(openSettings), ","))
        if enrolled {
            m.addItem(item(L("menu.test"), #selector(testRecognition), "", "faceid"))
            m.addItem(item(L("set.face.append"), #selector(addAppearance), "",
                           "person.crop.circle.badge.plus"))
        } else {
            m.addItem(item(L("menu.enroll.setup"), #selector(openOnboarding), "f", "faceid"))
        }

        if !running {
            m.addItem(.separator())
            m.addItem(item(L("menu.restart"), #selector(startDaemon), "",
                           "arrow.clockwise.circle"))
        }

        m.addItem(.separator())

        let login = item(L("menu.login"), #selector(toggleLogin))
        login.state = loginEnabled ? .on : .off
        m.addItem(login)

        // Item géré par Sparkle (activation/désactivation auto pendant un check).
        if let updater {
            let upd = NSMenuItem(title: L("menu.update"),
                                 action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                 keyEquivalent: "")
            upd.target = updater
            m.addItem(upd)
        }

        m.addItem(.separator())
        m.addItem(item(L("menu.quit"), #selector(quit), "q"))
    }

    private func menuSymbol(_ name: String) -> NSImage? {
        switch name {
        case "gearshape": return MugshotGlyph.preferences.menuImage()
        default: break
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    func item(_ title: String, _ sel: Selector, _ key: String = "",
              _ symbol: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        if let symbol { i.image = menuSymbol(symbol) }
        return i
    }

    // ---------- fenêtres ----------
    @objc func openOnboarding() { openEnrollment(appending: false) }
    @objc func addAppearance() { openEnrollment(appending: true) }

    @objc func testRecognition() {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Run.faceid(["verify"], env: Settings.shared.env)
            let recognized = result.code == 0
                && result.out.split(whereSeparator: \.isWhitespace).contains("OK")
            DispatchQueue.main.async {
                // The test is a non-privileged check: say whether sudo and the lock
                // screen would also accept it (seal and install).
                HelperManager.shared.refreshSealState()
                let seal = HelperManager.shared.sealSummary
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = recognized ? .informational : .warning
                alert.messageText = L("notify.test.title")
                alert.informativeText = (recognized ? L("notify.test.ok") : L("notify.test.fail")) + "\n\n" + seal
                alert.runModal()
            }
        }
    }

    func openEnrollment(appending: Bool) {
        enroll.reset(appending: appending)
        if onboardingWC == nil {
            guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
                    ?? NSScreen.main ?? NSScreen.screens.first else { return }
            let geometry = EnrollmentIslandGeometry(screen: screen)
            let view = OnboardingView(c: enroll, attachment: geometry.attachment, onCancel: { [weak self] in
                self?.onboardingWC?.close()
            }) { [weak self] in
                guard let self else { return }
                self.onboardingWC?.close()
                self.refresh()
                // Enchaîner sur la fenêtre principale : une fois le visage enregistré,
                // il reste à brancher sudo, et le bandeau d'état le dit avec le bouton
                // qui le fait. L'écran de fin se contentait d'écrire « vous pouvez
                // maintenant activer Face ID dans les réglages » et laissait chercher.
                if Status.enrolled {
                    self.openSettings()
                    NotificationCenter.default.post(name: .mugshotContinueSetup, object: nil)
                }
            }
            let win = EnrollmentPanel(contentRect: geometry.frame, styleMask: [.borderless],
                                      backing: .buffered, defer: false)
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = true
            win.appearance = NSAppearance(named: .darkAqua)   // the island is black in both modes
            win.level = .statusBar
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.hidesOnDeactivate = false
            win.isReleasedWhenClosed = false
            win.title = L("onb.title")
            win.contentView = NSHostingView(rootView: view)
            win.delegate = self
            onboardingWC = NSWindowController(window: win)
        }
        NSApp.activate(ignoringOtherApps: true)
        onboardingWC?.showWindow(nil)
        onboardingWC?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openSettings() {
        if settingsWC == nil {
            let view = SettingsView(onEnroll: { [weak self] appending in
                                        self?.openEnrollment(appending: appending)
                                    },
                                    onApply: { [weak self] in self?.restartDaemon() })
            let win = brandedWindow(width: SettingsView.size.width, height: SettingsView.size.height, titled: true)
            win.isRestorable = false
            win.title = "Mugshot"
            // The full-height layout of macOS 26: the sidebar is a glass panel reaching the top, the
            // page title and the sidebar button sit in the toolbar and content scrolls under it.
            win.styleMask.insert([.resizable, .miniaturizable, .fullSizeContentView])
            win.toolbarStyle = .unified
            win.contentMinSize = SettingsView.minimum
            let host = NSHostingController(rootView: view)
            host.sceneBridgingOptions = [.title, .toolbars]
            host.sizingOptions = []   // the window keeps its own, saved size
            win.contentViewController = host
            win.setContentSize(SettingsView.size)
            win.center()
            win.setFrameAutosaveName("MugshotSettingsGlass")
            win.delegate = self
            settingsWC = NSWindowController(window: win)
        }
        present(settingsWC)
    }

    // The package sends a URL so an already running app receives setup as well.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "mugshot" && $0.host == "setup" }) else { return }
        UserDefaults.standard.set(true, forKey: LockScreenSetupFlow.pendingKey)
        if Status.enrolled {
            openSettings()
            NotificationCenter.default.post(name: .mugshotContinueSetup, object: nil)
        } else {
            openOnboarding()
        }
    }

    /// Fermer la fenêtre d'enrôlement arrête le scan. La croix se contentait de
    /// masquer la fenêtre — `isReleasedWhenClosed` est faux — et le moteur continuait
    /// à filmer derrière, jusqu'à la fin de la session.
    func windowWillClose(_ n: Notification) {
        if let window = n.object as? NSWindow, window === settingsWC?.window {
            NotificationCenter.default.post(name: .mugshotSettingsDismissed, object: nil)
            settingsWC = nil
            return
        }
        guard (n.object as? NSWindow) === onboardingWC?.window else { return }
        enroll.cancel()
        // Recreate the island on the current display, including its opening animation.
        onboardingWC = nil
    }

    func brandedWindow(width: CGFloat, height: CGFloat, titled: Bool) -> NSWindow {
        let style: NSWindow.StyleMask = titled
            ? [.titled, .closable]
            : [.titled, .closable, .fullSizeContentView]
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                           styleMask: style, backing: .buffered, defer: false)
        if !titled {
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isMovableByWindowBackground = true
        }
        win.center()
        win.isReleasedWhenClosed = false
        return win
    }

    func present(_ wc: NSWindowController?) {
        NSApp.activate(ignoringOtherApps: true)
        wc?.showWindow(nil)
        wc?.window?.makeKeyAndOrderFront(nil)
    }

    // ---------- actions daemon ----------
    @objc func startDaemon() {
        daemon.env = Settings.shared.env
        daemon.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refresh() }
    }
    @objc func stopDaemon() { daemon.stop(); refresh() }   // conservé pour --refresh-helper

    /// Redémarrage sérialisé : un appel rapproché annule le démarrage encore en
    /// attente. Sans cela, plusieurs `start` différés se déclenchaient à la suite et
    /// plusieurs moteurs se disputaient la même socket.
    private var pendingRestart: DispatchWorkItem?

    func restartDaemon() {
        pendingRestart?.cancel()
        daemon.stop()
        startWhenStopped(attempts: 30)
    }

    /// Waits for the old engine to exit (3 s at most; the engine's own lock covers the rest).
    private func startWhenStopped(attempts: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.daemon.isStopping && attempts > 0 { return self.startWhenStopped(attempts: attempts - 1) }
            self.daemon.env = Settings.shared.env
            self.daemon.start()
            self.refresh()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private var pendingSyncRestart: DispatchWorkItem?
    func restartDaemonIfChanged() {
        pendingSyncRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, Settings.shared.env != self.daemon.env
                    || PeerApproval.shared.required != self.daemon.startedPeerRequired else { return }
            // Someone is waiting for its answer: a restart now would drop it.
            if self.lockScreenUnlock.scanning || SecurityDialogFace.shared.engineBusy || PeerApproval.shared.busy {
                return self.restartDaemonIfChanged()
            }
            self.restartDaemon()
        }
        pendingSyncRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// Restarts a crashed engine with backoff (1, 2, 4 … 30 s). One that ran for a minute counts as
    /// healthy and starts the backoff over. Meanwhile PAM and the plugin find no socket and macOS
    /// shows its own prompt at once.
    private var daemonFailures = 0
    private var daemonStartedAt = Date()
    private func recoverDaemon() {
        if Date().timeIntervalSince(daemonStartedAt) > 60 { daemonFailures = 0 }
        daemonFailures += 1
        let delay = min(30, pow(2, Double(min(daemonFailures, 6) - 1)))
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.daemon.isRunning, RecognitionEnvironment.shared.allowed else { return }
            self.daemonStartedAt = Date()
            self.daemon.env = Settings.shared.env
            self.daemon.start()
            self.refresh()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // ---------- login item ----------
    var loginEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }
    @objc func toggleLogin() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch {
                // Une alerte plutôt qu'une notification : NSUserNotification est
                // dépréciée et n'affiche rien si les notifications ne sont pas
                // autorisées — l'erreur disparaissait donc en silence.
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = L("menu.login")
                a.informativeText = error.localizedDescription
                a.runModal()
            }
            refresh()
        }
    }

    @objc func quit() { NSApp.terminate(nil) }
}

@main
struct FaceIDMain {
    @MainActor static func main() {
        // Writing to a child that just exited (daemon, enroll, library import) must fail the
        // write, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        // Run by `mugshotctl uninstall --all` as the console user: only this signed app
        // may delete its Data Protection Keychain item and its login/helper registrations.
        if CommandLine.arguments.contains("--uninstall-user") {
            exit(Uninstaller.removeUserState(deleteData: CommandLine.arguments.contains("--delete-data")) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--refresh-helper") {
            switch HelperManager.shared.refreshRegistration() {
            case .enabled:
                print("helper registered and enabled")
                exit(0)
            case .needsApproval:
                print("helper registered; approval required in System Settings > General > Login Items")
                exit(3)
            case .failed(let message):
                fputs("helper registration failed: \(message)\n", stderr)
                exit(1)
            }
        }
        if CommandLine.arguments.contains("--probe-helper") {
            var result: Int32?
            HelperManager.shared.probe { ok, message in
                print(message)
                result = ok ? 0 : 1
            }
            let deadline = Date().addingTimeInterval(8)
            while result == nil && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
            }
            if result == nil { fputs("helper probe timeout\n", stderr) }
            exit(result ?? 2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = AppController()
        app.delegate = controller
        app.run()
    }
}
