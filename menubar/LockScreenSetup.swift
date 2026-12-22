import SwiftUI
import AVFoundation

/// One resumable setup for the per-user permissions. The installer handles sudo;
/// camera and Accessibility consent must come from the logged-in user.
@MainActor
final class LockScreenSetupFlow: ObservableObject {
    /// `reinstall`: the bundle is not root-owned, so the engine refuses every lock-screen
    /// check. `seal`: the enrollment confirmation was cancelled or failed; Retry asks again.
    enum Step: Equatable { case reinstall, camera, accessibility, password, seal, done }
    nonisolated static let pendingKey = "faceid.lockSetupPending"

    @Published private(set) var step: Step = .camera
    @Published private(set) var message = ""
    @Published private(set) var saving = false
    private var poll: Timer?
    private var running = false
    private var requestingCamera = false
    private var requestedAccessibility = false
    private var generation = 0
    /// This run stored the login password: abandoning it must not leave it behind.
    private var savedPassword = false

    static var sealEnrollment: (@escaping (Bool, String) -> Void) -> Void = { $0(false, L("seal.paused")) }
    /// Set by the app: the root seal already matches the enrollment and settings.
    static var sealIsCurrent: () -> Bool = { false }
    /// Set by the app: InstallIntegrity.isProtected().
    static var installIsProtected: () -> Bool = { true }

    struct Services {
        var cameraGranted: () -> Bool
        var requestCamera: (@escaping (Bool) -> Void) -> Void
        var canPostEvents: () -> Bool
        var requestEvents: () -> Void
        var passwordConfigured: () -> Bool
        var savePassword: (String) throws -> Void
        var enable: () -> Void
        var setPending: (Bool) -> Void

        var seal: (@escaping (Bool, String) -> Void) -> Void = { $0(true, "") }
        var sealCurrent: () -> Bool = { false }
        var protectedInstall: () -> Bool = { true }
        var unlockEnabled: () -> Bool = { false }
        var deletePassword: () -> Void = {}

        static var live: Services {
            Services(
                cameraGranted: { AVCaptureDevice.authorizationStatus(for: .video) == .authorized },
                requestCamera: { completion in
                    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .video) { granted in completion(granted) }
                    } else {
                        completion(AVCaptureDevice.authorizationStatus(for: .video) == .authorized)
                    }
                },
                canPostEvents: { LockScreenAccessibility.isTrusted },
                requestEvents: { _ = LockScreenAccessibility.request() },
                passwordConfigured: { LoginPasswordStore.isConfigured },
                savePassword: { try LoginPasswordStore.verifyAndSave($0) },
                enable: { Settings.shared.screenUnlockEnabled = true },
                setPending: { UserDefaults.standard.set($0, forKey: pendingKey) },
                seal: { reply in MainActor.assumeIsolated { LockScreenSetupFlow.sealEnrollment(reply) } },
                sealCurrent: { MainActor.assumeIsolated { LockScreenSetupFlow.sealIsCurrent() } },
                protectedInstall: { MainActor.assumeIsolated { LockScreenSetupFlow.installIsProtected() } },
                unlockEnabled: { Settings.shared.screenUnlockEnabled },
                deletePassword: { _ = LoginPasswordStore.delete() }
            )
        }
    }
    private let services: Services
    private let automaticallyPoll: Bool

    init(services: Services = .live, automaticallyPoll: Bool = true) {
        self.services = services
        self.automaticallyPoll = automaticallyPoll
    }

    func start() {
        guard !running else { return }
        running = true
        step = .camera
        message = ""
        requestedAccessibility = false
        savedPassword = false
        services.setPending(true)
        refresh()
        guard automaticallyPoll, running else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        poll = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        running = false
        generation += 1
        requestingCamera = false
        saving = false
        poll?.invalidate()
        poll = nil
    }

    func cancel() {
        // Abandoned before the end: a password this run stored, or one nothing uses
        // (unlock still off), must not stay in the Keychain.
        if step != .done, savedPassword || !services.unlockEnabled() { services.deletePassword() }
        savedPassword = false
        stop()
        services.setPending(false)
    }

    func retrySeal() {
        guard running, step == .seal, !saving else { return }
        message = ""
        complete()
    }

    func refresh() {
        guard running, !saving else { return }
        // Waiting for Retry: never re-prompt for the administrator password on a poll.
        if step == .seal { return }
        // A @Published assignment redraws the sheet even when the value is unchanged: on a
        // twice-a-second poll, only real changes are assigned.
        guard services.protectedInstall() else {
            if step != .reinstall { step = .reinstall }
            let detail = L("install.untrusted.detail")
            if message != detail { message = detail }
            return
        }
        if step == .reinstall { step = .camera; message = "" }
        if !services.cameraGranted() {
            if step != .camera { message = ""; requestedAccessibility = false; step = .camera }
            guard !requestingCamera else { return }
            requestingCamera = true
            let expected = generation
            services.requestCamera { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.running, self.generation == expected, self.step == .camera else { return }
                    if granted { self.requestingCamera = false; self.refresh() }
                    else { self.message = L("onb.cam.denied.full") }
                }
            }
            return
        }
        requestingCamera = false
        if !services.canPostEvents() {
            if step != .accessibility { step = .accessibility }
            if !message.isEmpty { message = "" }
            if !requestedAccessibility {
                requestedAccessibility = true
                services.requestEvents()
            }
            return
        }
        requestedAccessibility = false
        // Avoid repeated Keychain queries while the user is typing.
        if step == .password { return }
        if services.passwordConfigured() {
            complete()
        } else {
            if step != .password { message = "" }
            step = .password
        }
    }

    func save(_ password: String) {
        guard running, step == .password, !saving else { return }
        // Consent may have been revoked while the password form was open.
        guard services.cameraGranted(), services.canPostEvents() else { refresh(); return }
        saving = true
        message = ""
        let expected = generation
        let savePassword = services.savePassword
        // OpenDirectory password verification can block; keep the window responsive.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { try savePassword(password) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.saving = false
                guard self.running, self.generation == expected else { return }
                switch result {
                case .success:
                    self.savedPassword = true
                    if self.services.cameraGranted(), self.services.canPostEvents(),
                       self.services.passwordConfigured() { self.complete() }
                    else { self.step = .camera; self.refresh() }
                case .failure(let error): self.message = error.localizedDescription
                }
            }
        }
    }

    private func complete() {
        guard !saving else { return }
        // Already sealed for this enrollment and these settings: no password prompt.
        if services.sealCurrent() { enable(); return }
        saving = true
        let token = generation
        services.seal { [weak self] ok, detail in
            guard let self, self.running, self.generation == token else { return }
            self.saving = false
            guard ok else {
                // Cancelled or failed confirmation: stay on a Retry step instead of a
                // sheet with nothing left to click.
                self.message = detail.isEmpty ? L("seal.paused") : detail
                self.services.setPending(true)
                self.step = .seal
                return
            }
            self.enable()
        }
    }

    private func enable() {
        services.enable()
        services.setPending(false)
        savedPassword = false
        message = ""
        step = .done
        stop()
    }
}

extension Notification.Name {
    static let mugshotContinueSetup = Notification.Name("MugshotContinueSetup")
}
