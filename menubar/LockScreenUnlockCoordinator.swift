// Déverrouillage de session à la manière de Sapphire : Mugshot reconnaît le visage
// dans la session utilisateur, puis saisit le mot de passe dans loginwindow au moyen
// d'événements clavier HID. Ce n'est pas une intégration au Face ID système.
import AppKit
import ApplicationServices
import Combine
import IOKit
import IOKit.pwr_mgt
import Foundation
import Security
import Darwin

@_silgen_name("CGSessionCopyCurrentDictionary")
private func CGSessionCopyCurrentDictionary() -> CFDictionary?

enum LockScreenDestination {
    static var peerSessionActive: Bool {
        guard let values = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return activeConsoleSession(values)
    }

    static func activeConsoleSession(_ values: [String: Any], userID: uid_t = getuid()) -> Bool {
        return values["CGSSessionScreenIsLocked"] as? Bool != true
            && values[kCGSessionOnConsoleKey as String] as? Bool == true
            && values[kCGSessionLoginDoneKey as String] as? Bool == true
            && (values[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == userID
    }

    static func sessionIsEligible(_ values: [String: Any], userID: uid_t = getuid()) -> Bool {
        values["CGSSessionScreenIsLocked"] as? Bool == true
            && values[kCGSessionOnConsoleKey as String] as? Bool == true
            && values[kCGSessionLoginDoneKey as String] as? Bool == true
            && (values[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == userID
    }

    static var sessionIsEligible: Bool {
        guard let values = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return sessionIsEligible(values)
    }

    static func current() -> pid_t? {
        guard sessionIsEligible else { return nil }
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow")
            .filter { !$0.isTerminated && $0.executableURL?.path == "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow" }
        guard candidates.count == 1, let application = candidates.first else { return nil }
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple and identifier \"com.apple.loginwindow\"" as CFString,
                                             [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: application.processIdentifier] as CFDictionary,
                                            [], &code) == errSecSuccess,
              let code,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return application.processIdentifier
    }
}

/// Re-check after Keychain retrieval: consent, session or target may have changed
/// while the secret was being read. The sender receives an explicit process ID.
/// Stops auto-typing a stored password that loginwindow keeps rejecting (for example
/// after a password change), so Mugshot never adds failed attempts toward a lockout.
enum StalePasswordGuard {
    static let key = "faceid.lockPasswordRejected"
    static let limit = 2
    private static var pending: DispatchWorkItem?
    private static var delivery: (at: TimeInterval, keys: UInt32)?

    static var paused: Bool { pending != nil || rejected }
    /// The saved password no longer works anywhere: dialogs stop filling it too.
    static var rejected: Bool { UserDefaults.standard.integer(forKey: key) >= limit }
    /// Refused once already: it may still go into a new prompt, never again into the same one.
    static var doubtful: Bool { UserDefaults.standard.integer(forKey: key) > 0 }

    /// A submitted dialog a few seconds later: it asks again (`open`), or it went away. One closed by
    /// hand says nothing.
    static func dialog(open: Bool, touched: Bool) {
        if open { recordRejection() } else if !touched { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Call right after the password was typed; `stillLocked` is read a few seconds later.
    static func delivered(stillLocked: @escaping () -> Bool) {
        guard pending == nil else { return }
        let check = DispatchWorkItem {
            pending = nil
            if stillLocked() { recordRejection() }
        }
        pending = check
        delivery = (ProcessInfo.processInfo.systemUptime, LockScreenInput.keyPressCount)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: check)
    }

    private static func recordRejection() {
        let count = UserDefaults.standard.integer(forKey: key) + 1
        UserDefaults.standard.set(count, forKey: key)
        if count >= limit {
            NSLog("Mugshot: the saved login password was rejected \(count) times; auto-typing paused until it is saved again")
        }
    }

    /// Only an unlock right after our own delivery, with no key pressed since, proves the stored
    /// password works. One that needed typing means it was rejected: it counts, or a password
    /// changed elsewhere would cost a failed attempt at every single lock.
    static func unlocked() {
        guard let check = pending, !check.isCancelled else { return }
        check.cancel()
        pending = nil
        if let d = delivery, ProcessInfo.processInfo.systemUptime - d.at < 3,
           LockScreenInput.keyPressCount == d.keys {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            recordRejection()
        }
    }

    /// The session left the screen (fast user switching): says nothing about the password.
    static func abandon() {
        pending?.cancel()
        pending = nil
    }
}

enum LockScreenPasswordDelivery {
    @discardableResult
    static func deliver(load: () -> Data?, target: () -> pid_t?,
                        canDeliver: () -> Bool = { true }, post: (Data, pid_t) -> Void) -> Bool {
        guard let destination = target(), canDeliver(), var data = load() else { return false }
        defer { data.resetBytes(in: 0..<data.count) }
        guard target() == destination, canDeliver() else { return false }
        post(data, destination)
        return true
    }
}

enum LockScreenAccessibility {
    private static var didRequest = false
    // macOS can report AX=true while PostEvent=false for a valid Accessibility
    // grant. Either positive authorization is sufficient; two negatives block.
    static var isTrusted: Bool { controlsAllApps || CGPreflightPostEventAccess() }

    /// macOS 27.3 grants Accessibility per application. The lock screen and Apple's password dialogs
    /// belong to system processes, so only the grant for all applications helps, and it must be asked
    /// for by name. macOS may show no prompt: it then offers the app under + in that list instead.
    /// Looked up at run time for older SDKs.
    private static let allApps: [String: Any]? = {
        func constant(_ name: String) -> String? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
                .map { $0.assumingMemoryBound(to: CFString.self).pointee as String }
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return [key: all]
    }()

    static var perApp: Bool { allApps != nil }

    static var controlsAllApps: Bool {
        guard let allApps else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions(allApps as CFDictionary)
    }

    @discardableResult
    static func request() -> Bool {
        if isTrusted { return true }
        // A rejected/stale TCC entry must not cause a fresh system alert on every
        // Configure click. Polling uses preflight only; one request per process.
        guard !didRequest else { return false }
        didRequest = true
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions((allApps ?? [:]).merging([prompt: true]) { $1 } as CFDictionary)
    }

    /// The person asked for it, so ask macOS again even if this process already did:
    /// the request is what puts Mugshot in the list that is about to open.
    static func openSettings() {
        didRequest = false
        request()
        guard let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        else { return }
        NSWorkspace.shared.open(url)
    }

    static var diagnostic: String {
        "Accessibility AX=\(controlsAllApps); keyboard posting=\(CGPreflightPostEventAccess()); accepted=\(isTrusted)"
    }
}

extension LockScreenInput {
    static var keyPressCount: UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) }

    fileprivate static var current: Self {
        let flags = CGEventSource.flagsState(.hidSystemState).intersection(LockScreenShortcut.modifierMask)
        return Self(keyPresses: keyPressCount,
                    clicks: CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                        &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .rightMouseDown)
                        &+ CGEventSource.counterForEventType(.hidSystemState, eventType: .otherMouseDown),
                    modifiers: flags)
    }
}

final class LockScreenUnlockCoordinator {
    /// The seal makes VERIFY_LOCK wait for a paired Mac (the engine extends its budget
    /// by up to 35 s). Injected so the lock-screen logic builds and tests without the peer stack.
    static var peerStepRequired: () -> Bool = { false }
    /// Held while a scan may wait for a paired Mac: a display going to sleep during
    /// that wait would invalidate the attempt and waste the approval.
    private var displayAssertion: IOPMAssertionID = 0
    // IOPM.h declares kIOPMMessageClamshellStateChange and kClamshellStateBit,
    // but the Swift SDK module does not import these symbols.
    private static let clamshellStateChange: UInt32 = 0xe0034100
    private static let clamshellClosedBit: UInt = 1
    private var policy = LockScreenTriggerPolicy()
    private var running = false
    private var systemSleeping = false
    private var wakeGraceUntil: TimeInterval = 0
    private var lidService: io_service_t = 0
    private var lidObserver: io_object_t = 0
    private var lidNotifications: IONotificationPortRef?
    private var settingsObserver: AnyCancellable?
    private var refreshWork: DispatchWorkItem?
    private var standby: (process: Process, input: Pipe, preference: String, hover: Bool)?
    private var rearmAfter: TimeInterval = 0
    private var lockInputTrigger: LockScreenInputTrigger?
    private var lockInputTimer: Timer?
    private var lockRequest: EngineRequest?
    /// The engine is answering the lock screen: not the moment to restart it.
    var scanning: Bool { lockRequest != nil }
    /// The key counter when the screen locked: keys pressed since may be in the password field.
    private var keysAtLock: UInt32?

    func start() {
        guard !running else { return }
        running = true
        systemSleeping = false
        wakeGraceUntil = 0
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(receivedSessionLocked),
                                name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(receivedScreenUnlocked),
                                name: .init("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(receivedSystemSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(receivedSystemWake),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(receivedDisplaySleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(receivedScreenLocked),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(receivedSessionResigned),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(receivedScreenLocked),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(receivedDisplayChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        settingsObserver = Settings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        startObservingLid()
        // Locks and unlocks while stopped were not seen, nor was a lock before the app started: what
        // was kept may be from an earlier lock. Without a key count, all that may be typed is erased.
        keysAtLock = nil
        resetLockInput()
        if LockScreenDestination.sessionIsEligible { watchLockInput() }
        refresh()
    }

    func stop() {
        running = false
        holdDisplayAwake(false)
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        settingsObserver = nil
        refreshWork?.cancel()
        stopStandby()
        stopLockInputTimer()
        if !LockScreenDestination.sessionIsEligible { resetLockInput() }
        policy.setLocked(false)
        policy.invalidate()
        lockRequest?.cancel()
        if lidObserver != 0 { IOObjectRelease(lidObserver); lidObserver = 0 }
        if let lidNotifications { IONotificationPortDestroy(lidNotifications) }
        lidNotifications = nil
        if lidService != 0 { IOObjectRelease(lidService); lidService = 0 }
    }

    private func startObservingLid() {
        lidService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard lidService != 0 else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            IOObjectRelease(lidService)
            lidService = 0
            return
        }
        lidNotifications = port
        IONotificationPortSetDispatchQueue(port, .main)
        IOServiceAddInterestNotification(port, lidService, kIOGeneralInterest, { context, _, type, argument in
            guard type == LockScreenUnlockCoordinator.clamshellStateChange, let context else { return }
            let coordinator = Unmanaged<LockScreenUnlockCoordinator>.fromOpaque(context).takeUnretainedValue()
            let closed = (UInt(bitPattern: argument) & LockScreenUnlockCoordinator.clamshellClosedBit) != 0
            coordinator.refresh(lidSnapshot: closed)
        }, Unmanaged.passUnretained(self).toOpaque(), &lidObserver)
    }

    private func currentLidState() -> Bool? {
        guard lidService != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(lidService, "AppleClamshellState" as CFString,
                                               kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    @objc private func receivedScreenLocked() {
        // Both loginwindow and the display may still be settling at notification time.
        DispatchQueue.main.async { self.refresh(retries: 8) }
    }

    @objc private func receivedSessionLocked() {
        DispatchQueue.main.async {
            self.keysAtLock = LockScreenInput.keyPressCount
            if self.running { self.watchLockInput() }
            self.refresh(retries: 8)
        }
    }

    @objc private func receivedDisplayChange() {
        DispatchQueue.main.async { self.refresh() }
    }

    @objc private func receivedScreenUnlocked() {
        DispatchQueue.main.async {
            StalePasswordGuard.unlocked()
            self.sessionEnded()
        }
    }

    @objc private func receivedSessionResigned() {
        DispatchQueue.main.async {
            StalePasswordGuard.abandon()
            self.sessionEnded()
        }
    }

    private func sessionEnded() {
        wakeGraceUntil = 0
        keysAtLock = nil
        policy.setLocked(false)
        invalidateAppearance()
        resetLockInput()
    }

    @objc private func receivedSystemSleep() {
        let closed = currentLidState()
        let prepare = {
            self.systemSleeping = true
            self.wakeGraceUntil = 0
            if let closed, closed || self.policy.lidClosed != true {
                self.policy.observeLid(closed: closed, now: ProcessInfo.processInfo.systemUptime)
            }
            self.invalidateAppearance()
        }
        if Thread.isMainThread { prepare() } else { DispatchQueue.main.async(execute: prepare) }
    }

    @objc private func receivedDisplaySleep() {
        DispatchQueue.main.async { self.invalidateAppearance() }
    }

    @objc private func receivedSystemWake() {
        DispatchQueue.main.async {
            if self.systemSleeping && self.policy.lidClosed == true {
                self.wakeGraceUntil = ProcessInfo.processInfo.systemUptime + 3
            }
            self.systemSleeping = false
            self.refresh(retries: 8)
        }
    }

    private func invalidateAppearance() {
        policy.invalidate()
        holdDisplayAwake(false)
        // Its answer no longer counts: free the camera now, not at the end of the scan.
        lockRequest?.cancel()
        refreshWork?.cancel()
        stopStandby()
        stopLockInputTimer()   // restarted by refresh() once a display is awake again
    }

    private var sessionCanScan: Bool {
        Settings.shared.screenUnlockEnabled && LockScreenDestination.sessionIsEligible
            && Status.enrolled && LockScreenAccessibility.isTrusted && LoginPasswordStore.isConfigured
            // Only the root-owned, protected install may type the stored password: a user copy of
            // the app could carry its own `faceid` that always answers OK.
            && InstallIntegrity.isProtected()
    }

    private func refresh(retries: Int = 0, lidSnapshot: Bool? = nil) {
        guard running else { return }
        let wasLocked = policy.isLocked
        policy.setLocked(sessionCanScan)
        if !Settings.shared.scanOnLockInput || (wasLocked && !policy.isLocked) {
            resetLockInput()
        } else if policy.isLocked {
            // Wake, user switching or a synced setting may arrive without a new lock notification.
            watchLockInput()
        }
        startLockInputTimerIfNeeded()
        let now = ProcessInfo.processInfo.systemUptime
        let closed = lidSnapshot ?? currentLidState()
        if policy.observeLid(closed: closed, now: now, resuming: systemSleeping || now < wakeGraceUntil),
           closed == true { stopStandby() }
        policy.expireOpening(now: now)
        guard policy.isLocked, !systemSleeping, FusionDisplay.hasAwakeScreen else {
            stopStandby()
            if retries > 0 || policy.hasPendingOpening { scheduleRefresh(retries: max(0, retries - 1), delay: 0.25) }
            return
        }
        guard !policy.isBusy else { return }
        if !Settings.shared.scanOnLidOpen { policy.discardOpening() }
        if let attempt = policy.beginAutomatic(now: now) {
            scan(attempt)
        } else if now < rearmAfter {
            scheduleRefresh(delay: rearmAfter - now)
        } else {
            showStandby()
        }
    }

    private func scheduleRefresh(retries: Int = 0, delay: TimeInterval) {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh(retries: retries) }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pollLockInput() {
        guard Settings.shared.scanOnLockInput, LockScreenDestination.sessionIsEligible else {
            resetLockInput()
            return
        }
        let input = LockScreenInput.current
        let now = ProcessInfo.processInfo.systemUptime
        let canScan = !systemSleeping && !policy.isBusy && !policy.hasPendingOpening
            && now >= rearmAfter && FusionDisplay.hasAwakeScreen
        let requested = lockInputTrigger?.observe(input, now: now, canScan: canScan) == true
        if lockInputTrigger?.isWaiting != true { stopLockInputTimer() }
        guard requested, sessionCanScan, let attempt = policy.beginManual() else { return }
        scan(attempt, protectingKeyPressCount: input.keyPresses)
    }

    private func startLockInputTimerIfNeeded() {
        // Nothing to poll while the Mac or every display sleeps (energy).
        guard policy.isLocked, !policy.isBusy, !systemSleeping, FusionDisplay.hasAwakeScreen,
              lockInputTrigger?.isWaiting == true, lockInputTimer == nil else { return }
        // 20 Hz: a key press still starts the scan within 50 ms, at half the wake-ups.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.pollLockInput() }
        timer.tolerance = 0.01
        lockInputTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopLockInputTimer() {
        lockInputTimer?.invalidate()
        lockInputTimer = nil
    }

    private func watchLockInput() {
        guard Settings.shared.scanOnLockInput, lockInputTrigger == nil else { return }
        let input = LockScreenInput.current
        guard keysAtLock == nil || keysAtLock == input.keyPresses else { return }
        lockInputTrigger = LockScreenInputTrigger(initial: input, shortcut: Settings.shared.lockScreenShortcut)
    }

    private func resetLockInput() {
        stopLockInputTimer()
        lockInputTrigger = nil
    }

    private func showStandby() {
        let settings = Settings.shared
        guard settings.hud else { stopStandby(); return }
        let preference = settings.lockHUDDisplay
        let hover = settings.scanOnHover
        if let standby, standby.preference == preference, standby.hover == hover { return }
        stopStandby()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Paths.helpersDir).appendingPathComponent("faceid-hud")
        process.arguments = hover ? ["--lock", "--standby", "--hover"] : ["--lock", "--standby"]
        var env = ProcessInfo.processInfo.environment
        env.merge(Paths.childEnv) { _, value in value }
        env[FusionDisplay.preferenceKey] = preference
        process.environment = env
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.terminationHandler = { [weak self] child in
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            let requested = child.terminationStatus == 0 && reply == Data("SCAN\n".utf8)
            DispatchQueue.main.async {
                guard let self, self.standby?.process === child else { return }
                self.stopStandby()
                guard requested, self.running, !self.systemSleeping, self.sessionCanScan,
                      Settings.shared.hud, FusionDisplay.hasAwakeScreen,
                      let attempt = self.policy.beginManual() else { return }
                // Fusion may receive a click before the global input timer does.
                let keyPressCount = Settings.shared.scanOnLockInput ? self.lockInputTrigger?.keyPressCountAtLock : nil
                self.scan(attempt, protectingKeyPressCount: keyPressCount)
            }
        }
        do {
            try process.run()
            standby = (process, input, preference, hover)
        } catch {
            NSLog("Mugshot: unable to open the lock-screen Fusion control: \(error)")
        }
    }

    private func stopStandby() {
        guard let standby else { return }
        self.standby = nil
        try? standby.input.fileHandleForWriting.close()
    }

    /// `protectingKeyPressCount`: the key counter while the password field was known untouched.
    /// By default that is now: what is typed during the scan is erased before the stored password.
    private func scan(_ attempt: UInt64, protectingKeyPressCount: UInt32? = nil, tries: Int = 0) {
        let keys = protectingKeyPressCount ?? LockScreenInput.keyPressCount
        stopStandby()
        stopLockInputTimer()
        if Self.peerStepRequired() { holdDisplayAwake(true) }
        // Straight to the engine (its signature is checked): no client process to start first, and
        // an unlock or a sleeping display cancels it at once.
        let request = EngineRequest()
        lockRequest = request
        request.start("VERIFY_LOCK", timeout: Self.peerStepRequired() ? 45 : 7) { reply in
            DispatchQueue.main.async {
                if self.lockRequest === request { self.lockRequest = nil }
                // The scan before it (a cancelled one, sudo) still holds the camera: this one saw nobody.
                if reply == "ERR camera-busy", tries < 12, self.running, !self.systemSleeping, self.policy.isCurrent(attempt) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        guard self.running, !self.systemSleeping, self.policy.isCurrent(attempt) else {
                            return self.completeScan(attempt, matched: false, protectingKeyPressCount: keys)
                        }
                        self.scan(attempt, protectingKeyPressCount: keys, tries: tries + 1)
                    }
                    return
                }
                self.completeScan(attempt, matched: reply == "OK", protectingKeyPressCount: keys)
            }
        }
    }

    private func completeScan(_ attempt: UInt64, matched: Bool, protectingKeyPressCount: UInt32) {
        refresh()
        let current = policy.isCurrent(attempt)
        if current, matched {
            return deliver(attempt, scanKeys: protectingKeyPressCount,
                           until: ProcessInfo.processInfo.systemUptime + DialogSignals.typingPatience)
        }
        // No second scan as a "peer fallback": a sealed peer requirement is handled by the
        // engine inside VERIFY_LOCK (PEER_UNLOCK on the daemon stream), and the engine has no
        // peer-only unlock. Another `verify --lock` was only a second face scan.
        finishScan(attempt, current: current)
    }

    /// Types the password once the user pauses. What they typed is erased first, and a key pressed
    /// meanwhile stops this one and starts it over, a few times at most.
    private func deliver(_ attempt: UInt64, scanKeys: UInt32, until limit: TimeInterval, tries: Int = 0) {
        let current = policy.isCurrent(attempt)
        guard running, current, !systemSleeping, tries < 3, ProcessInfo.processInfo.systemUptime < limit else {
            return finishScan(attempt, current: current)
        }
        guard !DialogSignals.stillTyping() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.deliver(attempt, scanKeys: scanKeys, until: limit, tries: tries)
            }
            return
        }
        let keys = LockScreenInput.keyPressCount
        let typedDuringScan = keys != scanKeys || tries > 0
        var interrupted = false
        LockScreenPasswordDelivery.deliver(load: Self.loadUnlessRejected, target: {
            guard self.policy.isCurrent(attempt), !self.systemSleeping, self.sessionCanScan,
                  FusionDisplay.hasAwakeScreen else { return nil }
            return LockScreenDestination.current()
        }, canDeliver: {
            LockScreenInput.keyPressCount == keys
                && Self.erasures(from: self.keysAtLock ?? scanKeys, to: keys) <= Self.mostErasures
        }, post: { data, pid in
            // Stop typing the moment the screen is no longer locked or the user types. (Keys
            // posted to one process do not move the hardware counter.)
            let erasing = typedDuringScan ? Self.mostErasures + (tries > 0 ? Self.utf16Count(data) : 0)
                : Self.erasures(from: self.keysAtLock, to: keys)
            guard Self.postPassword(data, to: pid, erasing: erasing, canContinue: {
                LockScreenDestination.sessionIsEligible && LockScreenInput.keyPressCount == keys
            }) else {
                interrupted = LockScreenInput.keyPressCount != keys
                return
            }
            StalePasswordGuard.delivered { [weak self] in self?.policy.isLocked ?? false }
        })
        if interrupted { return deliver(attempt, scanKeys: scanKeys, until: limit, tries: tries + 1) }
        finishScan(attempt, current: current)
    }

    private func holdDisplayAwake(_ hold: Bool) {
        if hold, displayAssertion == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Mugshot is waiting for a paired Mac" as CFString, &id) == kIOReturnSuccess {
                displayAssertion = id
            }
        } else if !hold, displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
        }
    }

    private func finishScan(_ attempt: UInt64, current: Bool) {
        holdDisplayAwake(false)
        policy.finish(attempt)
        guard running else { return }
        if lockInputTrigger?.isWaiting == true {
            lockInputTrigger?.resetGesture(after: .current)
        }
        if !current && policy.hasPendingOpening {
            refresh()
            return
        }
        // Give the daemon's success/failure animation time to retract before rearming.
        rearmAfter = ProcessInfo.processInfo.systemUptime + 1.65
        startLockInputTimerIfNeeded()
        scheduleRefresh(delay: 1.65)
    }

    static let mostErasures = 64
    /// Characters possibly left in the field by keys pressed between the lock and the scan (the
    /// key that woke the display, an abandoned attempt): the password must not be added to them.
    /// All that is possible when the lock was not seen: the app started on a locked screen.
    static func erasures(from lock: UInt32?, to scan: UInt32) -> Int {
        lock.map { Int(scan &- $0) } ?? mostErasures
    }

    private static func loadUnlessRejected() -> Data? {
        StalePasswordGuard.paused ? nil : LoginPasswordStore.load()
    }

    /// Also used by SecurityDialogFace for SecurityAgent password dialogs.
    /// UTF-16 units of a UTF-8 password, without making a String of it.
    static func utf16Count(_ data: Data) -> Int {
        var count = 0
        _ = transcode(data.makeIterator(), from: UTF8.self, to: UTF16.self, stoppingOnError: true) { _ in count += 1 }
        return count
    }

    static func postReturn(to destination: pid_t) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)?.postToPid(destination)
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)?.postToPid(destination)
    }

    /// Backspace and forward delete, wherever the cursor is; in an empty field they do nothing. Returns whether all were posted.
    static func erase(_ count: Int, in destination: pid_t, canContinue: () -> Bool) -> Bool {
        guard count > 0 else { return true }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        for _ in 0..<count {
            guard canContinue() else { return false }
            for key: CGKeyCode in [51, 117] {
                CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)?.postToPid(destination)
                CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)?.postToPid(destination)
            }
            usleep(2_000)
        }
        return true
    }

    /// Types the password and Return into `destination`. `canContinue` is asked again before
    /// every chunk and before Return: a dialog that closed, a screen that unlocked or a field
    /// that lost focus stops the typing at once (no stray characters, no Return elsewhere).
    /// Returns whether everything, Return included, was posted.
    @discardableResult
    static func postPassword(_ data: Data, to destination: pid_t, submit: Bool = true, erasing: Int = 0,
                             canContinue: () -> Bool = { true }) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        // Decoded straight to UTF-16 units that are wiped afterwards: no immutable String copy.
        var characters: [UInt16] = []
        characters.reserveCapacity(data.count)
        defer { for index in characters.indices { characters[index] = 0 } }
        let invalid = transcode(data.makeIterator(), from: UTF8.self, to: UTF16.self,
                                stoppingOnError: true) { characters.append($0) }
        guard !invalid, !characters.isEmpty else { return false }

        guard erase(erasing, in: destination, canContinue: canContinue) else { return false }
        // A keyboard event carries at most 20 UTF-16 units; longer passwords were cut short.
        // Send them in chunks, never splitting a surrogate pair.
        var start = 0
        while start < characters.count {
            guard canContinue() else { return false }
            var end = min(start + 20, characters.count)
            if end < characters.count, UTF16.isLeadSurrogate(characters[end - 1]) { end -= 1 }
            var chunk = Array(characters[start..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                down.postToPid(destination)
            }
            // The key is always released, even when the next check stops the typing.
            CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)?.postToPid(destination)
            for index in chunk.indices { chunk[index] = 0 }
            start = end
            usleep(4_000)
        }
        guard submit else { return true }
        guard canContinue() else { return false }
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)?.postToPid(destination)
        CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)?.postToPid(destination)
        return true
    }

}
