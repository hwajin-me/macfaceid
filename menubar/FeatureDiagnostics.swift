// FeatureDiagnostics.swift — Settings › Diagnostics: every feature, its state, and how to put it back.
import AVFoundation
import Combine
import ServiceManagement
import SwiftUI

extension Feature {
    var title: String {
        switch self {
        case .touchID: return L("diag.sudoTouch")
        case .reattach: return L("order.reattach.title")
        case .backupCamera: return L("camera.backup")
        case .faces: return L("diag.enrollment")
        case .camera: return L("diag.camera")
        case .haptics: return L("notch.haptics")
        case .sudo: return L("components.sudo.title")
        case .admin: return L("components.admin.title")
        case .keychain: return L("dialog.keychain.title")
        case .system: return L("autofill.title")
        case .token: return L("token.title")
        case .shape: return L("shape.title")
        case .path: return L("path.title")
        case .safetyGuard: return L("components.guard.title")
        case .app: return L("diag.install")
        case .accessibility: return L("diag.access")
        case .password: return L("diag.password")
        case .conditions: return L("diag.conditions")
        case .updates: return L("settings.update")
        default: return L("feature." + rawValue)
        }
    }
}

/// Says a result to VoiceOver: it appears away from the button that was pressed.
@MainActor func announce(_ message: String) {
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
        .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
}

@MainActor final class FeatureChecker: ObservableObject {
    @Published private(set) var facts: FeatureFacts?
    @Published private(set) var checking = false
    @Published private(set) var busy: Feature?
    @Published private(set) var repairing = false
    @Published private(set) var checked: Date?
    @Published private(set) var failure: String?
    private var ping: EngineRequest?
    /// The running check was not asked for: it shows nothing and gives way to anything that was.
    @Published private(set) var quiet = false
    private var round = 0
    var idle: Bool { (!checking || quiet) && busy == nil && !repairing }

    /// Reads and asks only: no camera, no prompt, nothing changed.
    /// `models: false` keeps a passed model test: it runs a whole process, too much for each time
    /// the app comes to the front.
    func check(models: Bool = true, quiet: Bool = false) {
        guard !checking || (self.quiet && !quiet) else { return }
        (checking, self.quiet) = (true, quiet)
        round += 1
        let round = round
        let settings = Settings.shared, helper = HelperManager.shared, environment = RecognitionEnvironment.shared
        helper.refreshSealState()
        var facts = FeatureFacts()
        facts.allowed = environment.allowed
        facts.conditionsUsed = !environment.allowed || environment.configuration.profiles.contains { $0.rules.enabled }
        facts.backupSet = !settings.backupCameraID.isEmpty
        facts.standby = settings.standby.active
        facts.hud = settings.hud
        facts.hasNotch = !NotchHaptics.connectedNotches().isEmpty
        facts.haptics = NotchHaptics.enabled()
        facts.sudoOff = settings.sudoMode == "off"
        facts.adminOff = settings.dialogMode == "off"
        facts.adminTogether = settings.dialogMode == "together"
        facts.keychain = settings.dialogKeychain
        facts.system = settings.autofillSystem
        facts.lock = settings.screenUnlockEnabled
        facts.sealNeeded = helper.sealNeeded
        facts.sealed = helper.sealUsable
        facts.sealOutdated = helper.sealState == .outdated
        facts.peers = PeerApproval.shared.pairedKey != nil
        facts.cloud = PreferenceSync.shared.enabled
        facts.helperEnabled = helper.isEnabled
        let backup = settings.backupCameraID, known = facts
        let keepModels = !models && self.facts?.modelsPass == true
        Task {
            async let engine = known.allowed ? answers("PING") : true
            async let local = Task.detached(priority: .userInitiated) { Self.read(known, backup: backup) }.value
            async let models = keepModels ? true : Task.detached(priority: .userInitiated) { Run.faceid(["selftest"]).code == 0 }.value
            async let version = known.helperEnabled ? reaches(helper) : false
            var result = await local
            (result.engineAnswers, result.modelsPass, result.helperAnswers) = (await engine, await models, await version)
            guard round == self.round else { return }
            self.facts = result
            checked = Date()
            (checking, self.quiet) = (false, false)
        }
    }

    nonisolated private static func read(_ start: FeatureFacts, backup: String) -> FeatureFacts {
        var facts = start
        let files = FileManager.default, resources = Bundle.main.resourcePath ?? ""
        facts.cameraGranted = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        facts.cameraFound = !Cameras.list().isEmpty
        facts.backupFound = AVCaptureDevice(uniqueID: backup) != nil
        facts.enrolled = Status.enrolled
        facts.hudInstalled = files.isExecutableFile(atPath: Paths.helpersDir + "/faceid-hud")
        let order = Status.sudoOrder
        (facts.sudo, facts.reattachWanted, facts.reattachApplied) = (order.installed, order.preferred, order.applied)
        facts.sudoCurrent = files.contentsEqual(atPath: resources + "/pam/pam_faceid.so", andPath: "/usr/local/lib/pam/pam_faceid.so")
        let touch = SudoTouchID.current
        (facts.touchID, facts.touchIDSensor) = (touch == .installed, touch != .unavailable)
        facts.admin = Status.adminActive
        let plugin = "/MugshotAuth.bundle/Contents/MacOS/MugshotAuth"
        facts.adminCurrent = files.contentsEqual(atPath: resources + "/authorization" + plugin,
                                                 andPath: "/Library/Security/SecurityAgentPlugins" + plugin)
        (facts.tokenAvailable, facts.token) = (Status.tokenAvailable, Status.tokenActive)
        let sealed = HelperManager.sealedLimits
        (facts.shape, facts.path) = (sealed.shape != nil, sealed.path != nil)
        facts.keychain = facts.keychain && !sealed.skipKeychain
        facts.system = facts.system && !sealed.skipSystem
        if facts.shape || facts.path {
            let listener = Trackpad.shared.listen { _, _, _ in }
            facts.trackpads = Trackpad.shared.count
            if let listener { Trackpad.shared.stop(listener) }
        }
        facts.lockAccess = LockScreenAccessibility.isTrusted
        facts.accessibility = LockScreenAccessibility.controlsAllApps
        facts.password = LoginPasswordStore.isConfigured && !StalePasswordGuard.rejected
        facts.protected = InstallIntegrity.isProtected()
        facts.safetyGuard = Status.guardActive
            && files.isExecutableFile(atPath: "/Library/Application Support/Mugshot/mugshot-guard")
        facts.updates = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool
            ?? Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool ?? false
        facts.login = SMAppService.mainApp.status == .enabled
        return facts
    }

    private func answers(_ command: String) async -> Bool {
        let request = EngineRequest()
        ping = request
        return await withCheckedContinuation { reply in
            request.start(command, timeout: 4) { reply.resume(returning: $0 == "PONG") }
        }
    }
    /// A stuck helper must not leave the page checking for ever.
    private func reaches(_ helper: HelperManager) async -> Bool {
        await withCheckedContinuation { reply in
            var open = true
            func finish(_ ok: Bool) { if open { open = false; reply.resume(returning: ok) } }
            helper.probe { ok, _ in finish(ok) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(false) }
        }
    }

    func perform(_ action: FeatureAction, for feature: Feature, restart: @escaping () -> Void) {
        guard idle, let facts else { return }
        (busy, failure) = (feature, nil)
        let helper = HelperManager.shared
        let done: (Bool, String) -> Void = { [weak self] ok, message in
            self?.finish(ok ? nil : feature.title + ": " + message)
        }
        switch action {
        case .restart:
            restart()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { done(true, "") }
        case .seal: helper.sealEnrollment(threshold: HelperManager.sealedThreshold(Settings.shared.threshold), completion: done)
        case .install, .reinstall:
            switch feature {
            case .helper: renewHelper(done)
            case .touchID:
                // macOS refuses the helper's writes to /etc/pam.d without Full Disk Access, and a
                // background service cannot ask for it.
                helper.withHelper({ reply in
                    helper.checkAccess { ok, _ in
                        guard ok else {
                            helper.openFullDiskAccess()
                            return reply(false, L("setup.step.fda.detail") + " " + L("feature.touchid.access"))
                        }
                        helper.enableTouchID(reply)
                    }
                }, needsApproval: L("feature.helper.approve"), done)
            default: put(facts.parts(for: feature), done)
            }
        case .open: finish(nil)
        }
    }

    /// The helper first, since it installs the rest, then every part that is there now.
    func repairAll(restart: @escaping () -> Void) {
        guard idle, let facts else { return }
        (repairing, failure) = (true, nil)
        let parts = facts.installedParts
        let work: (@escaping (Bool, String) -> Void) -> Void = { [weak self] done in
            guard !parts.isEmpty || facts.helperEnabled else { return done(true, "") }
            self?.renewHelper { ok, message in
                guard ok else { return done(false, message) }
                self?.put(parts, done)
            }
        }
        work { [weak self] ok, message in
            restart()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.finish(ok ? nil : message) }
        }
    }

    private func finish(_ problem: String?) {
        (busy, repairing, failure) = (nil, false, problem)
        if let problem { announce(problem) }
        NotificationCenter.default.post(name: HelperManager.sealChanged, object: nil)
        check()
    }
    private func renewHelper(_ done: @escaping (Bool, String) -> Void) {
        switch HelperManager.shared.refreshRegistration() {
        case .enabled: wait(for: 10, done)
        case .needsApproval: done(false, L("feature.helper.approve"))
        case .failed(let message): done(false, message)
        }
    }
    /// launchd takes a moment to offer the service again.
    private func wait(for tries: Int, _ done: @escaping (Bool, String) -> Void) {
        HelperManager.shared.probe { [weak self] ok, message in
            guard !ok, tries > 1, let self else { return done(ok, message) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wait(for: tries - 1, done) }
        }
    }
    /// One after the other; the first failure stops, and what is installed stays.
    private func put(_ parts: [FeatureFacts.Part], _ done: @escaping (Bool, String) -> Void) {
        guard let part = parts.first else { return done(true, "") }
        let helper = HelperManager.shared
        helper.withHelper({ reply in
            switch part {
            case .sudoAndAdmin: helper.enableSudo(reply)
            case .sudo: helper.setComponent(1, enabled: true, reply)
            case .admin: helper.setComponent(2, enabled: true, reply)
            case .token: helper.setComponent(3, enabled: true, reply)
            }
        }, needsApproval: L("feature.helper.approve")) { [weak self] ok, message in
            guard ok, let self else { return done(ok, message) }
            self.put(Array(parts.dropFirst()), done)
        }
    }
}

struct FeatureChecklist: View {
    @StateObject private var checker = FeatureChecker()
    /// Restarts the engine with the current settings.
    let restart: () -> Void
    let open: (String) -> Void

    var body: some View {
        Section {
            if let facts = checker.facts {
                let states = Feature.allCases.map(facts.state)
                let problems = states.filter { if case .attention = $0 { return true } else { return false } }.count
                Label(problems == 0 ? L("feature.summary.ok") : String(format: L("feature.summary.problems"), problems),
                      systemImage: problems == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(problems == 0 ? Brand.statusGreen : mugshotWarning)
            }
            LabeledContent {
                HStack(spacing: 8) {
                    if (checker.checking && !checker.quiet) || checker.repairing { ProgressView().controlSize(.small) }
                    Button(L("feature.checkAll")) { checker.check() }
                    Button(L("feature.reinstallAll")) { checker.repairAll(restart: restart) }
                }
                .disabled(!checker.idle)
            } label: {
                SettingLabel(title: L("feature.all"), detail: L("feature.all.desc"))
            }
            if let failure = checker.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(mugshotWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: { Text(L("diag.checks")) } footer: {
            if let date = checker.checked { Text(L("feature.checked") + " " + date.formatted(date: .omitted, time: .standard)) }
        }
        .onAppear { checker.check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: .mugshotAuthenticationChanged))) { _ in
            if checker.idle { checker.check(models: false, quiet: true) }
        }
        if let facts = checker.facts {
            ForEach(Feature.Group.allCases, id: \.self) { group in
                Section {
                    ForEach(Feature.allCases.filter { $0.group == group }, id: \.self) { row($0, facts) }
                } header: { Text(L("feature.group." + group.rawValue)) }
            }
        }
    }

    private func row(_ feature: Feature, _ facts: FeatureFacts) -> some View {
        let state = facts.state(feature)
        return LabeledContent {
            if checker.busy == feature {
                ProgressView().controlSize(.small)
            } else if let action = facts.action(feature) {
                Button(title(action)) {
                    if case .open(let page) = action { open(page) }
                    else { checker.perform(action, for: feature, restart: restart) }
                }
                .disabled(!checker.idle)
                .accessibilityLabel(title(action) + ": " + feature.title)
            }
        } label: {
            Label {
                SettingLabel(title: feature.title, detail: detail(feature, state))
            } icon: {
                Image(systemName: symbol(state)).foregroundStyle(color(state)).accessibilityHidden(true)
            }
        }
    }
    private func detail(_ feature: Feature, _ state: FeatureState) -> String {
        switch state {
        case .ok: return L("diag.ready")
        case .off:
            if feature == .touchID { return L("diag.sudoTouch.desc") }
            return L([.sudo, .admin, .token, .helper, .safetyGuard].contains(feature) ? "feature.off.part" : "ui.off")
        case .unavailable: return L(feature == .touchID ? "diag.sudoTouch.none" : "feature.unavailable")
        case .attention(let key): return L(key)
        }
    }
    private func title(_ action: FeatureAction) -> String {
        switch action {
        case .install: return L("diag.sudoTouch.install")
        case .reinstall: return L("feature.reinstall")
        case .restart: return L("feature.restart")
        case .seal: return L("feature.seal.again")
        case .open: return L("feature.open")
        }
    }
    private func symbol(_ state: FeatureState) -> String {
        switch state {
        case .ok: return "checkmark.circle.fill"
        case .off: return "circle"
        case .unavailable: return "minus.circle"
        case .attention: return "exclamationmark.triangle.fill"
        }
    }
    private func color(_ state: FeatureState) -> Color {
        switch state {
        case .ok: return Brand.statusGreen
        case .attention: return mugshotWarning
        default: return .secondary
        }
    }
}
