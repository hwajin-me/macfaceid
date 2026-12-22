// SetupSheet.swift — les trois autorisations macOS, montrées d'un seul tenant.
//
// macOS en exige trois pour brancher Face ID sur sudo, et aucune ne peut être supprimée
// depuis l'app : autoriser le daemon privilégié, lui donner l'Accès complet au disque,
// écrire la règle PAM. Ce qu'on peut supprimer, c'est l'impression d'échec entre les
// trois — l'utilisateur voit la liste entière dès le départ, chaque ligne se coche seule
// quand il revient des Réglages système, et il n'a jamais à relancer ce qu'il a déjà fait.
import SwiftUI

struct SetupSheet: View {
    @ObservedObject var flow: SetupFlow
    var onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                MugshotIcon(glyph: .terminal, size: 25)
                    .foregroundStyle(Brand.statusGreen)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                Text(L("setup.title")).font(.system(size: 23, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(L("setup.intro"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 18)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(SetupFlow.Step.allCases) { step in
                        row(step).accessibilityElement(children: .combine)
                        if step != SetupFlow.Step.allCases.last { Divider().padding(.leading, 38) }
                    }
                }
                .padding(.horizontal, 12)
            }
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 24)

            HStack {
                if SetupFlow.Step.allCases.contains(where: { if case .failed = flow.state($0) { return true }; return false }) {
                    Button(L("onb.retry")) { flow.reset(); flow.start() }
                        .tint(Brand.statusGreen)
                }
                Spacer()
                if flow.finished {
                    Button(L("setup.done"), action: onClose)
                        .buttonStyle(MugshotPrimaryButton())
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(L("onb.close"), action: onClose)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.top, 16)
            .padding(.horizontal, 24).padding(.bottom, 22)
        }
        .frame(width: 460, height: 444)
        .background(Brand.surface.ignoresSafeArea())
        .tint(Brand.statusGreen)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: flow.finished)
        .onDisappear { flow.stop() }
    }

    @ViewBuilder private func row(_ step: SetupFlow.Step) -> some View {
        let state = flow.state(step)
        HStack(alignment: .top, spacing: 14) {
            marker(state)
                .frame(width: 24, height: 24)
                .padding(.top, 2)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: state)

            VStack(alignment: .leading, spacing: 3) {
                Text(L(step.titleKey))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isDone(state) ? .secondary : .primary)
                Text(detail(step, state))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            // Le raccourci n'apparaît que sur l'étape en attente : proposer d'ouvrir
            // des Réglages qu'on n'a pas encore à toucher est un piège.
            if step != .rule && (state == .active || { if case .failed = state { return true }; return false }()) {
                Button(L("setup.open")) { flow.openSystemSettings(for: step) }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder private func marker(_ state: SetupFlow.StepState) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19)).foregroundStyle(Brand.statusGreen)
        case .active:
            ProgressView().controlSize(.small)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18)).foregroundStyle(mugshotWarning)
        case .pending:
            Image(systemName: "circle.dashed")
                .font(.system(size: 18)).foregroundStyle(.tertiary)
        }
    }

    private func isDone(_ s: SetupFlow.StepState) -> Bool {
        if case .done = s { return true }
        return false
    }

    private func detail(_ step: SetupFlow.Step, _ state: SetupFlow.StepState) -> String {
        switch state {
        case .failed(let msg): return msg
        case .active where step == .helper:   return L("setup.step.helper.waiting")
        case .active where step == .fullDisk: return L("setup.step.fda.waiting")
        default: return L(step.detailKey)
        }
    }
}

struct LockScreenSetupSheet: View {
    @ObservedObject var flow: LockScreenSetupFlow
    var onClose: () -> Void
    @State private var password = ""
    @State private var restarting = false
    @State private var restartError = ""
    @FocusState private var passwordFocused: Bool
    @State private var cardHeight: CGFloat = 360
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            // Long locales (de, ru) can outgrow the fixed width: the body scrolls past a bounded height
            // while the buttons stay visible.
            ScrollView {
                card.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { cardHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(cardHeight, 520))
            buttons
        }
        .padding(26).frame(width: 430)
        .disabled(restarting)
        .interactiveDismissDisabled(restarting || flow.saving)
        .background(Brand.surface.ignoresSafeArea())
        .tint(Brand.statusGreen)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: flow.step)
        .onAppear { flow.start() }
        .onDisappear { if flow.step == .done { flow.stop() } else { flow.cancel() }; password = "" }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            flow.refresh()
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 15) {
            MugshotIcon(glyph: .session, size: 27)
                .foregroundStyle(Brand.statusGreen)
                .accessibilityHidden(true)
            Text(L("lock.setup.title")).font(.system(size: 23, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text(L("lock.setup.intro")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 12) {
                row(L("lock.setup.camera"), done: flow.step != .camera && flow.step != .reinstall)
                row(L("lock.setup.accessibility"), done: [.password, .seal, .done].contains(flow.step))
                row(L("set.lockscreen.password.placeholder"), done: flow.step == .seal || flow.step == .done)
                row(L("lock.setup.seal"), done: flow.step == .done)
                Divider()
                content
                if flow.saving { ProgressView(L("ui.saving")) }
                if !restartError.isEmpty {
                    Text(restartError).font(.caption).foregroundStyle(.red)
                }
                if !flow.message.isEmpty {
                    Text(flow.message).font(.callout).foregroundStyle(mugshotWarning)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var buttons: some View {
        HStack {
            if flow.step != .done {
                Button(L("lock.setup.later")) { flow.cancel(); password = ""; onClose() }.keyboardShortcut(.cancelAction)
                    .disabled(flow.saving)
            }
            Spacer()
            if flow.step == .done {
                Button(L("onb.close"), action: onClose)
                    .buttonStyle(MugshotPrimaryButton())
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func row(_ title: String, done: Bool) -> some View {
        Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(done ? Brand.statusGreen : Color.secondary)
            .accessibilityValue(L(done ? "ui.done" : "ui.pending"))
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .reinstall:
            Button(L("ui.show-finder")) { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
        case .seal:
            Button(L("onb.retry")) { flow.retrySeal() }
                .buttonStyle(MugshotPrimaryButton()).disabled(flow.saving)
        case .camera:
            Button(L("set.behavior.camera.system")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(MugshotPrimaryButton())
        case .accessibility:
            Text(L("lock.setup.waiting")).font(.callout).fixedSize(horizontal: false, vertical: true)
            Button(L("set.lockscreen.accessibility")) { LockScreenAccessibility.openSettings() }
                .buttonStyle(MugshotPrimaryButton())
            // Troubleshooting stays folded: most people never need it.
            DisclosureGroup(L("lock.setup.repair.title")) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("lock.setup.repair")).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { restartControls }
                        VStack(alignment: .leading) { restartControls }
                    }
                    Text(Bundle.main.bundlePath + "  ·  " + (Bundle.main.bundleIdentifier ?? "")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                }
                .padding(.top, 6)
            }
        case .password:
            Text(L("set.lockscreen.password.desc")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField(L("set.lockscreen.password.placeholder"), text: $password)
                .focused($passwordFocused)
                .onAppear { passwordFocused = true }
                .onSubmit(save)
                .disabled(flow.saving)
            Button(L("set.lockscreen.enable"), action: save)
                .buttonStyle(MugshotPrimaryButton()).disabled(password.isEmpty || flow.saving)
        case .done:
            Text(L("set.lockscreen.enabled")).foregroundStyle(Brand.statusGreen)
        }
    }

    @ViewBuilder private var restartControls: some View {
        Button(action: restart) {
            Text(L("lock.setup.restart")).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        }
        if restarting { ProgressView().controlSize(.small) }
        Button { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } label: {
            Text(L("ui.show-finder")).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        }
    }

    private func save() {
        flow.save(password)
        password = ""
    }

    private func restart() {
        guard !restarting else { return }
        restarting = true
        restartError = ""
        flow.stop()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--setup", "--resume-from", String(ProcessInfo.processInfo.processIdentifier)]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { app, error in
            DispatchQueue.main.async {
                guard let controller = NSApp.delegate as? AppController,
                      let app, !app.isTerminated,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                    restarting = false
                    restartError = error?.localizedDescription ?? L("ui.mugshot-could-not-restart-please-try-again")
                    flow.start()
                    return
                }
                controller.finishSetupRestart()
            }
        }
    }
}
