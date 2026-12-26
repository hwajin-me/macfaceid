// SecuritySettings.swift — Settings › Security: password dialogs, the smart card and the lid. Scans are under Face.
import SwiftUI
import Combine
import LocalAuthentication
import Security
import AVFoundation

struct SecurityOptions: View {
    @ObservedObject var settings = Settings.shared
    /// The smart card exists in this build or is paired.
    let token: Bool

    /// Sealed as well (SealLimits), so nothing running as the user can switch them off.
    private func seal() { HelperManager.shared.scheduleSeal(threshold: settings.threshold) }

    var body: some View {
        if token {
            Section {
                Picker(selection: settings.sealed(\.tokenIdle)) {
                    ForEach([5, 10, 30], id: \.self) { Text(Self.duration($0)).tag($0) }
                } label: {
                    SettingLabel(title: L("security.token.idle.title"), detail: L("security.token.idle.desc"))
                }
                // With the check on everywhere the smart card has it already.
                let covered = settings.parallax || settings.limits.adminTurn
                Toggle(isOn: covered ? .constant(true) : settings.sealed(\.tokenLiveness)) {
                    SettingLabel(title: L("security.token.liveness.title"), detail: L("security.token.liveness.desc"))
                }
                .disabled(covered)
            } header: {
                Text(L("token.title"))
            } footer: {
                Text(L("face.sealed"))
            }
        } else {
            Section {
                Toggle(isOn: $settings.dialogConfirm.onChange(seal)) {
                    SettingLabel(title: L("security.confirm.title"), detail: L("security.confirm.desc"))
                }
                if settings.dialogKeychain {
                    seconds(L("security.keychain.title"), L("security.keychain.desc"), $settings.keychainGrace.onChange(seal))
                }
                if settings.dialogMode == "together" || settings.dialogKeychain {
                    seconds(L("dialog.grace.title"), L("dialog.grace.desc"), $settings.dialogGrace)
                }
            } header: {
                Text(L("prefs.confirm"))
            }
        }
    }

    private func seconds(_ title: String, _ detail: String, _ value: Binding<Double>) -> some View {
        // A value from an older slider stays selectable.
        let choices = Set([0, 1, 2, 3, 5, 10] + [Int(value.wrappedValue)]).sorted()
        return Picker(selection: Binding(get: { Int(value.wrappedValue) }, set: { value.wrappedValue = Double($0) })) {
            ForEach(choices, id: \.self) { Text($0 == 0 ? L("security.wait.none") : Self.duration($0)).tag($0) }
        } label: {
            SettingLabel(title: title, detail: detail)
        }
    }

    static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}


/// Whether macOS offers Touch ID to sudo: Apple's rule in one of the two files sudo reads.
enum SudoTouchID: Equatable {
    case installed, missing, unavailable
    static var current: SudoTouchID {
        func read(_ name: String) -> String { (try? String(contentsOfFile: "/etc/pam.d/" + name, encoding: .utf8)) ?? "" }
        let sudo = read("sudo")
        // Without the include sudo never reads sudo_local: a rule there does nothing.
        if PAMConfig.hasTouchID(sudo) || (PAMConfig.hasSudoLocalInclude(sudo) && PAMConfig.hasTouchID(read("sudo_local"))) { return .installed }
        // The type is known even with the lid closed or no finger enrolled.
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType == .touchID ? .missing : .unavailable
    }
}

/// Each run is explicitly started. Engine checks never type a password, sign a
/// challenge, run sudo or lock the session. Native rights are discarded immediately.
struct AuthenticationDiagnostics: View {
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var environment = RecognitionEnvironment.shared
    @State private var expanded = false
    @State private var running: Probe?
    @State private var cycle = DiagnosticCycle()
    @State private var request: EngineRequest?
    @State private var context: LAContext?
    @State private var results: [Probe: ResultRow] = [:]
    @State private var snapshot: Installation?
    @State private var settingsRevision = 0
    private var refreshing: Bool { cycle.refreshing }
    // AuthorizationCopyRights is modal and cannot be cancelled by removing a SwiftUI row.
    @MainActor private static var pendingRight = false

    private struct Installation: Equatable {
        let sudo = Status.sudoOrder
        let admin = Status.adminActive
        let token = Status.tokenActive
        let trusted = LockScreenAccessibility.controlsAllApps
        let enrolled = Status.enrolled
        let protected = InstallIntegrity.isProtected()
        let camera = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        let password = LoginPasswordStore.isConfigured
        let peer = PeerApproval.sealRequiresPeer
        let adminUser = SecurityDialogFace.userIsAdmin
        let lockAccess = LockScreenAccessibility.isTrusted
        let limits = HelperManager.sealedLimits
        var concurrent: Bool { trusted && password && adminUser }
    }

    private struct ResultRow {
        let ok: Bool
        let text: String
        let time = Date()
    }

    let probes: [Probe]?
    private let restart: () -> Void, open: (String) -> Void
    init(probes: [Probe]) { (self.probes, restart, open) = (probes, {}, { _ in }) }
    /// The whole page: every feature first, then the tests that need a face, a finger or a prompt.
    init(restart: @escaping () -> Void, open: @escaping (String) -> Void) {
        (probes, self.restart, self.open) = (nil, restart, open)
    }

    enum Probe: String, CaseIterable {
        case engine, face, touch, lock, sudo, admin, keychain, system, token, privacy
        var command: String? {
            switch self {
            case .engine: return "PING"
            case .face, .lock, .keychain, .system, .token: return "DIAGNOSE " + rawValue
            case .sudo: return "SUDO_MODE"
            case .touch, .admin, .privacy: return nil
            }
        }
    }

    private func installationChanged() {
        if cycle.requestUpdate(running: running != nil) { refresh(clear: false) }
    }

    private func refresh(clear: Bool, then probe: Probe? = nil) {
        guard running == nil, !refreshing else { return }
        if clear { results.removeAll() }
        let id = cycle.beginRefresh()
        DispatchQueue.global(qos: .userInitiated).async {
            let value = Installation()
            DispatchQueue.main.async {
                guard cycle.acceptRefresh(id) else { return }
                // A notification superseded this read. Keep an explicit test request,
                // but only start it after reading the new state.
                if cycle.refreshPending {
                    refresh(clear: clear, then: probe)
                    return
                }
                if snapshot != value { results.removeAll() }
                snapshot = value
                if let probe { start(probe) }
            }
        }
    }

    private func approvalPath(_ probe: Probe, _ installation: Installation) -> SettingsPolicy.ApprovalPath? {
        switch probe {
        case .sudo: return .sudo(installed: installation.sudo.installed, mode: settings.sudoMode)
        case .admin: return .admin(installed: installation.admin, mode: settings.dialogMode)
        case .lock: return .lock(enabled: settings.screenUnlockEnabled, access: installation.lockAccess,
                                 password: installation.password)
        default: return nil
        }
    }

    private func order(_ probe: Probe, _ installation: Installation) -> String {
        switch probe {
        case .engine: return L("diag.engine.steps")
        case .face: return L("diag.face.steps")
        case .touch: return L("diag.touch.steps")
        case .lock:
            guard approvalPath(probe, installation)?.usesFace == true else { return L("diag.disabled") }
            let triggers = [(settings.scanOnLidOpen, "diag.lid"), (settings.scanOnHover && settings.hud, "diag.hover"),
                            (settings.scanOnLockInput, "diag.input")].filter { $0.0 }.map { L($0.1) }
            return (triggers.isEmpty ? L("diag.manual") : triggers.joined(separator: " / ")) + " → " + L("diag.lock.steps")
        case .sudo:
            guard installation.sudo.installed else { return L("diag.disabled") }
            return (installation.sudo.applied ? "pam_reattach → " : "") + L("diag.sudo." + settings.sudoMode)
        case .admin:
            guard installation.admin else { return L("diag.native") }
            if settings.dialogMode == "together", !installation.concurrent { return L("diag.admin.face-first") }
            return L("diag.admin." + settings.dialogMode)
        case .keychain:
            return installation.trusted && installation.password && settings.dialogKeychain && !installation.limits.skipKeychain
                ? L("diag.keychain.steps") : L("diag.disabled")
        case .system:
            return installation.trusted && installation.password && settings.autofillSystem && !installation.limits.skipSystem
                ? L("diag.system.steps") : L("diag.disabled")
        case .token: return installation.token ? L("diag.token.steps") : L("diag.disabled")
        case .privacy:
            guard installation.token, installation.trusted, settings.dialogMode == "together",
                  settings.autofillSystem, !installation.limits.skipSystem else { return L("diag.native") }
            return L(SecurityDialogFace.submits ? "diag.privacy.steps" : "diag.privacy.manual")
        }
    }

    var body: some View {
        Group {
            if let snapshot {
                sections(snapshot)
            } else {
                ProgressView(L("diag.checks"))
            }
        }
        .onAppear { if snapshot == nil && !refreshing { refresh(clear: false) } }
        // Drop both a queued probe and a running one before new captions appear.
        // Coalesce slider edits instead of re-reading installation state on each tick.
        .onReceive(settings.objectWillChange) { _ in invalidateSettings() }
        .onChange(of: environment.denial) { _, _ in invalidateSettings() }
        .onChange(of: environment.configuration.selectedID) { _, _ in invalidateSettings() }
        .task(id: settingsRevision) {
            guard settingsRevision > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled else { return }
            refresh(clear: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: HelperManager.sealChanged)) { _ in
            installationChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            installationChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSessionInactive)
            .merge(with: NotificationCenter.default.publisher(for: .mugshotSettingsDismissed))) { _ in cancel() }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotAuthenticationChanged)) { _ in
            results[.touch] = nil
        }
        .onDisappear { cancel() }
    }

    @ViewBuilder private func sections(_ installation: Installation) -> some View {
        if probes == nil {
            FeatureChecklist(restart: restart, open: open)
        } else {
            Section {
                DisclosureGroup(isExpanded: $expanded) {
                    if !environment.allowed {
                        Label(L("prefs.blocked"), systemImage: "pause.circle").foregroundStyle(mugshotWarning)
                    }
                    probeRows(installation)
                    Button(L("diag.refresh")) { refresh(clear: true) }.disabled(running != nil || refreshing)
                } label: {
                    Label(([L("prefs.preview")] + (probes?.first.map { [L("diag." + $0.rawValue)] } ?? [])).joined(separator: " · "),
                          systemImage: "play.rectangle")
                }
                .onChange(of: expanded) { _, open in
                    // Hidden, a test must not keep the camera on.
                    if open { refresh(clear: true) } else if running != nil { cancel(resumeUpdates: true) }
                }
            }
        }
        if probes == nil {
            Section { probeRows(installation) } header: { Text(L("diag.sequence")) }
        }
    }

    @ViewBuilder private func probeRows(_ installation: Installation) -> some View {
        Text(L("diag.scope")).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        ForEach(probes ?? Probe.allCases, id: \.self) { probe in
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(L("diag." + probe.rawValue)).fontWeight(.medium)
                    Spacer()
                    if running == probe {
                        ProgressView().controlSize(.small)
                        if request != nil || context != nil {
                            Button(L("ui.cancel-action")) { cancel(resumeUpdates: true) }
                                .accessibilityLabel(Text(L("ui.cancel-action") + " · " + L("diag." + probe.rawValue)))
                        }
                    } else {
                        Button(L(probe == .privacy || probe == .admin ? "diag.authorize" : "diag.test")) {
                            refresh(clear: false, then: probe)
                        }
                        .accessibilityLabel(Text(L("diag." + probe.rawValue) + " · " +
                            L(probe == .privacy || probe == .admin ? "diag.authorize" : "diag.test")))
                        .disabled(running != nil || refreshing)
                    }
                }
                if running == probe {
                    Text(L(probe.command == nil ? "diag.waiting" :
                        (probe == .engine || probe == .sudo ? "diag.querying" : "diag.scanning")))
                        .font(.callout).foregroundStyle(Color.accentColor)
                }
                let steps = order(probe, installation).components(separatedBy: " → ")
                ForEach(steps.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: steps.count > 1 ? "\(index + 1).circle" : "info.circle")
                            .accessibilityHidden(true)
                        Text(steps[index]).fixedSize(horizontal: false, vertical: true)
                    }.font(.callout).foregroundStyle(.secondary)
                }
                if installation.peer, approvalPath(probe, installation)?.usesFace
                    ?? [.keychain, .system, .token].contains(probe) {
                    Label(L("prefs.required"), systemImage: "desktopcomputer").font(.caption)
                }
                if probe == .privacy || probe == .admin {
                    Text(probe == .privacy ? "system.preferences.security" : "system.privilege.admin")
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                if !refreshing, !cycle.refreshPending, let result = results[probe] {
                    HStack {
                        Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .foregroundStyle(result.ok ? Brand.statusGreen : mugshotWarning)
                        Spacer()
                        Text(result.time, style: .time).foregroundStyle(.secondary)
                    }.font(.caption)
                }
            }.padding(.vertical, 4)
        }
    }

    private func invalidateSettings() {
        cancel()
        results.removeAll()
        settingsRevision &+= 1
    }

    private func cancel(resumeUpdates: Bool = false) {
        let update = resumeUpdates && cycle.refreshPending
        cycle.cancel()
        if let running { results[running] = ResultRow(ok: false, text: L("diag.cancelled")) }
        request?.cancel()
        context?.invalidate()
        request = nil
        context = nil
        running = nil
        if update { refresh(clear: false) }
    }

    private func finish(_ probe: Probe, _ id: UUID, _ ok: Bool, _ message: String) {
        guard id == cycle.generation, running == probe else { return }
        results[probe] = ResultRow(ok: ok, text: message)
        announce(message)
        running = nil
        context = nil
        request = nil
        if cycle.refreshPending { refresh(clear: false) }
    }

    private func start(_ probe: Probe) {
        guard running == nil, !refreshing else { return }
        if Self.pendingRight {
            results[probe] = ResultRow(ok: false, text: L("diag.pending"))
            return
        }
        let id = cycle.generation
        running = probe
        results[probe] = nil
        if let command = probe.command {
            let engine = EngineRequest()
            request = engine
            engine.start(command, timeout: probe == .engine || probe == .sudo ? 4 : 55) { reply in
                DispatchQueue.main.async {
                    guard cycle.generation == id, running == probe else { return }
                    if probe == .sudo {
                        let ok = Status.sudoOrder.installed && reply == "MODE " + settings.sudoMode
                        finish(probe, id, ok, L(ok ? "diag.modeOK" : reply == nil ? "diag.disconnected" : "diag.modeFail"))
                    } else {
                        let ok = reply == (probe == .engine ? "PONG" : "MATCH")
                        let label = reply == "CANCEL" ? "diag.cancelled" : ok ? (probe == .engine ? "diag.connected" : "diag.matched")
                            : (reply == nil ? "diag.disconnected" : "diag.failed")
                        let reason = reply?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                        let safe = ["paused", "unsealed", "untrusted-install", "no-enrollment", "not-at-the-mac",
                                    "busy", "camera", "camera-unavailable", "camera-busy", "noface", "mismatch", "peer",
                                    "cancelled", "timeout", "spoof", "lighting", "attention", "turn", "crowd", "unknown"]
                        let detail = !ok && safe.contains(reason) ? " (\(reason))" : ""
                        finish(probe, id, ok, L(label) + detail)
                    }
                }
            }
        } else if probe == .touch {
            let auth = LAContext()
            context = auth
            auth.localizedFallbackTitle = ""
            var problem: NSError?
            guard auth.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &problem),
                  auth.biometryType == .touchID else {
                finish(probe, id, false, problem?.localizedDescription ?? L("diag.blocked"))
                return
            }
            auth.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: L("diag.touch.steps")) { ok, error in
                DispatchQueue.main.async {
                    finish(probe, id, ok, error?.localizedDescription ?? L(ok ? "diag.authorized" : "diag.failed"))
                }
            }
        } else {
            Self.pendingRight = true
            let name = probe == .admin ? "system.privilege.admin" : "system.preferences.security"
            DispatchQueue.global(qos: .userInitiated).async {
                let status = Self.checkRight(name)
                DispatchQueue.main.async {
                    Self.pendingRight = false
                    let ok = status == errAuthorizationSuccess
                    finish(probe, id, ok, ok ? L("diag.rightGranted") : L("diag.denied") + " (\(status))")
                }
            }
        }
    }

    nonisolated private static func checkRight(_ name: String) -> OSStatus {
        var ref: AuthorizationRef?
        let status = AuthorizationCreate(nil, nil, [], &ref)
        guard status == errAuthorizationSuccess else { return status }
        guard let ref else { return errAuthorizationInternal }
        defer { AuthorizationFree(ref, [.destroyRights]) }
        return name.withCString { key in
            var item = AuthorizationItem(name: key, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(ref, &rights, nil, [.extendRights, .interactionAllowed], nil)
            }
        }
    }
}
