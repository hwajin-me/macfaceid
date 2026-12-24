// FaceSettings.swift — Settings › Face: how strict scans are, the model, what was learned and what is stored.
import SwiftUI

/// The parts of the Face page, chosen at its top.
enum FaceSection: String, CaseIterable, Identifiable {
    case faces, recognition, security, data
    var id: String { rawValue }
    var title: String {
        switch self {
        case .faces: return L("face.tab.faces")
        case .recognition: return L("ui.recognition")
        case .security: return L("page.security")
        case .data: return L("face.tab.data")
        }
    }
}

extension Settings {
    /// When a scan asks for a head turn. A 2D camera has no depth: this is what a photo cannot do.
    enum HeadTurn: String, CaseIterable {
        case doubt, always, never
        init(always: Bool, doubt: Bool) { self = always ? .always : doubt ? .doubt : .never }
    }
    var headTurn: HeadTurn {
        get { HeadTurn(always: parallax, doubt: limits.stepUp) }
        set {
            limits.stepUp = newValue != .never
            parallax = newValue == .always
        }
    }

    /// Part of the root-owned seal: an administrator confirms once the changes settle.
    func sealed<Value>(_ path: WritableKeyPath<SealLimits, Value>) -> Binding<Value> {
        Binding(get: { self.limits[keyPath: path] }, set: {
            self.limits[keyPath: path] = $0
            RecognitionEnvironment.shared.saveCurrentSettings()
            HelperManager.shared.scheduleSeal(threshold: self.threshold)
        })
    }
}

struct FaceSecurityOptions: View {
    @ObservedObject var settings = Settings.shared
    let apply: () -> Void

    var body: some View {
        Section {
            AccessProfilePicker()
        } header: {
            Label(L("ui.mugshot-profiles"), systemImage: "person.crop.rectangle.stack")
        }
        Section {
            Picker(selection: Binding(get: { settings.headTurn }, set: {
                let before = settings.parallax
                settings.headTurn = $0
                RecognitionEnvironment.shared.saveCurrentSettings()
                HelperManager.shared.scheduleSeal(threshold: settings.threshold)
                // The rest is only in the seal, which the engine reads for each scan.
                if settings.parallax != before { apply() }
            })) {
                Text(L("face.turn.doubt")).tag(Settings.HeadTurn.doubt)
                Text(L("face.turn.always")).tag(Settings.HeadTurn.always)
                Text(L("face.turn.never")).tag(Settings.HeadTurn.never)
            } label: {
                SettingLabel(title: L("face.turn.title"), detail: L("face.turn.desc.\(settings.headTurn.rawValue)"))
            }
            if settings.headTurn == .never {
                Label(L("face.turn.warning"), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(mugshotWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if settings.headTurn != .always {
                Toggle(isOn: settings.sealed(\.adminTurn)) {
                    SettingLabel(title: L("face.admin.title"), detail: L("face.admin.desc"))
                }
            }
            Toggle(isOn: settings.sealed(\.attention)) {
                SettingLabel(title: L("face.attention.title"), detail: L("face.attention.desc"))
            }
            Toggle(isOn: settings.sealed(\.blink)) {
                SettingLabel(title: L("face.blink.title"), detail: L("face.blink.desc"))
            }
            Toggle(isOn: settings.sealed(\.gaze)) {
                SettingLabel(title: L("face.gaze.title"), detail: L("face.gaze.desc"))
            }
            Toggle(L("face.quick.title"), isOn: Binding(
                get: { settings.limits.quickWindow > 0 },
                set: { settings.sealed(\.quickWindow).wrappedValue = $0 ? 3 : 0 }
            ))
            if settings.limits.quickWindow > 0 {
                Picker(L("face.quick.window"), selection: settings.sealed(\.quickWindow)) {
                    ForEach(1...10, id: \.self) { Text(SecurityOptions.duration($0)).tag($0) }
                }
                Text(L("face.quick.desc")).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text(L("security.scans"))
        }

        Section {
            Picker(selection: settings.sealed(\.failures)) {
                ForEach([3, 5, 10], id: \.self) { Text(String(format: L("security.failures.count"), $0)).tag($0) }
                Text(L("security.failures.never")).tag(0)
            } label: {
                SettingLabel(title: L("security.failures.title"), detail: L("security.failures.desc"))
            }
            if settings.limits.failures > 0 {
                Picker(L("security.pause.title"), selection: settings.sealed(\.pauseMinutes)) {
                    ForEach([1, 2, 5, 15], id: \.self) { Text(SecurityOptions.duration($0 * 60)).tag($0) }
                }
            }
        } footer: {
            Text(L("face.sealed"))
        }

    }
}

/// The two networks inside the app. They cannot be replaced: they are part of its signature.
struct FaceModelSection: View {
    private enum Check { case idle, running, passed, failed }
    @State private var check = Check.idle
    @State private var sizes: [String: Int64] = [:]

    var body: some View {
        Section {
            row("YuNet", L("face.model.detect"))
            row("SFace", L("face.model.recognize"))
            LabeledContent {
                HStack(spacing: 8) {
                    if check == .running { ProgressView().controlSize(.small) }
                    Button(L("face.model.check"), action: run).disabled(check == .running)
                }
            } label: {
                switch check {
                case .passed:
                    Label(L("face.model.ok"), systemImage: "checkmark.circle.fill").foregroundStyle(Brand.statusGreen)
                case .failed:
                    Label(L("face.model.failed"), systemImage: "xmark.circle.fill").foregroundStyle(mugshotWarning)
                default: Text(L("face.model.state"))
                }
            }
        } header: {
            Text(L("face.model.title"))
        } footer: {
            Text(L("face.model.desc"))
        }
        .task {
            sizes = await Task.detached { Self.measure() }.value
        }
    }

    private func row(_ name: String, _ purpose: String) -> some View {
        LabeledContent {
            Text(sizes[name].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "")
                .monospacedDigit()
        } label: {
            SettingLabel(title: name, detail: purpose)
        }
    }

    nonisolated private static func measure() -> [String: Int64] {
        let models = Bundle.main.resourceURL?.appendingPathComponent("models")
        var result: [String: Int64] = [:]
        for name in ["YuNet", "SFace"] {
            guard let root = models?.appendingPathComponent(name + ".mlmodelc"),
                  let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey])
            else { continue }
            var total: Int64 = 0
            for case let file as URL in files {
                total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            result[name] = total
        }
        return result
    }

    private func run() {
        check = .running
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Run.faceid(["selftest"]).code == 0
            DispatchQueue.main.async { check = ok ? .passed : .failed }
        }
    }
}

/// `faceid face-data` (engine/Logic/FaceData.swift).
struct FaceData: Decodable {
    struct Look: Decodable, Identifiable {
        let id, bucket: String
        let score: Double
        let date: Double?
        let weight: Double?
    }
    struct Scan: Decodable {
        let date, seconds: Double
        let kind, outcome: String
        let diagnostic: String?
        let score: Double?
        let turn: Bool?
        let shape: Bool?
    }
    let vectors, enrollments, images, bytes: Int
    let consistency: Double
    let learned: [Look]
    let history: [Scan]
}

struct FaceDataSection: View {
    @ObservedObject var settings = Settings.shared
    @AppStorage("faceid.keepAnalysis") private var keepAnalysis = false
    /// The enrollment changed: status, engine and seal follow.
    let changed: () -> Void
    let apply: () -> Void
    @State private var data: FaceData?
    @State private var busy = false
    @State private var message = ""
    @State private var pending: Action?
    @ObservedObject private var sync = HistorySync.shared
    @State private var browsing = false
    @State private var asking = false

    private enum Action: String, Identifiable {
        case resetLearned, clearImages, clearHistory, erase
        var id: String { rawValue }
        var title: String {
            switch self {
            case .resetLearned: return L("set.face.adaptive.reset")
            case .clearImages: return L("ui.remove-saved-images")
            case .clearHistory: return L("face.history.clear")
            case .erase: return L("face.data.erase")
            }
        }
        var detail: String {
            switch self {
            case .resetLearned: return L("ui.reset-help")
            case .clearImages: return L("face.data.images.confirm")
            case .clearHistory: return L("face.history.clear.confirm")
            case .erase: return L("face.data.erase.confirm")
            }
        }
        var command: [String] {
            switch self {
            case .resetLearned: return ["adaptive-reset"]
            case .clearImages: return ["face-data", "clear-images"]
            case .clearHistory: return ["face-data", "clear-history"]
            case .erase: return ["face-data", "erase"]
            }
        }
        var changesFaces: Bool { self == .erase }
    }

    var body: some View {
        learning
        stored
        history
    }

    private var learning: some View {
        Section {
            Toggle(isOn: $settings.adaptive.onChange(apply)) {
                SettingLabel(title: L("face.learn.title"), detail: L("face.learn.desc"))
            }
            if let looks = data?.learned, !looks.isEmpty {
                ForEach(looks.reversed()) { look in
                    LabeledContent {
                        Button(L("face.learn.forget")) { run(["face-data", "forget", look.id]) }
                            .accessibilityLabel(L("face.learn.forget") + ", " + L("face.light.\(look.bucket)"))
                    } label: {
                        SettingLabel(title: L("face.light.\(look.bucket)"), detail: Self.detail(look))
                    }
                }
                Button(L("set.face.adaptive.reset"), role: .destructive) { pending = .resetLearned }
            } else if data != nil {
                Text(L("face.learn.none")).foregroundStyle(.secondary)
            }
        } header: {
            Text(L("set.face.adaptive"))
        }
        .disabled(busy)
        .onAppear { run(["face-data"]) }
        // One dialog for the whole page part: a Section cannot hold several.
        .confirmationDialog(pending?.title ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            if let action = pending {
                Button(action.title, role: .destructive) { perform(action) }
                Button(L("ui.cancel-action"), role: .cancel) {}
            }
        } message: { Text(pending?.detail ?? "") }
    }

    private var stored: some View {
        Section {
            if let data {
                LabeledContent(L("face.data.vectors"), value: "\(data.vectors)")
                LabeledContent(L("face.data.enrollments"), value: "\(data.enrollments)")
                if data.vectors > 1 {
                    LabeledContent {
                        Text(data.consistency, format: .percent.precision(.fractionLength(0)))
                    } label: {
                        SettingLabel(title: L("face.data.consistency"),
                                     detail: data.consistency < 0.6 ? L("face.data.consistency.low") : nil)
                    }
                }
                LabeledContent(L("face.data.size"),
                               value: ByteCountFormatter.string(fromByteCount: Int64(data.bytes), countStyle: .file))
                LabeledContent {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(data.images)")
                        if data.images > 0 { Button(L("ui.remove-saved-images")) { pending = .clearImages } }
                    }
                } label: {
                    Text(L("face.data.images"))
                }
            } else if busy {
                ProgressView().controlSize(.small)
            } else {
                Button(L("face.data.retry")) { run(["face-data"]) }
            }
            Toggle(isOn: $keepAnalysis) {
                SettingLabel(title: L("ui.keep-analysis-images-for-future-enrollments"),
                             detail: L("ui.saves-face-crops-eye-regions-model-inputs-lighting-and-motion-maps-locally-existing-vectors-have-no-"))
            }
            HStack {
                Button(L("face.data.show")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: Paths.supportDir))
                }
                Spacer()
                Button(L("face.data.erase"), role: .destructive) { pending = .erase }
                    .disabled(data.map { $0.vectors == 0 && $0.history.isEmpty } ?? true)
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
        } header: {
            Text(L("face.data.title"))
        } footer: {
            Text(L("face.data.desc"))
        }
        .disabled(busy)
    }

    private var history: some View {
        Section {
            Toggle(isOn: $settings.history.onChange(apply)) {
                SettingLabel(title: L("face.history.keep"), detail: L("face.history.desc"))
            }
            Picker(L("history.days"), selection: $settings.historyDays.onChange { apply(); sync.poll() }) {
                ForEach(Settings.historyChoices, id: \.self) { Text(String(format: L($0 == 1 ? "history.day" : "history.days.count"), $0)).tag($0) }
            }.disabled(!settings.history)
            Toggle(isOn: $settings.photos.onChange(apply)) {
                SettingLabel(title: L("history.photos.title"), detail: L("history.photos.desc"))
            }.disabled(!settings.history)
            if settings.photos {
                Picker(selection: $settings.photoFormat.onChange(apply)) {
                    Text(verbatim: "HEIC").tag("heic")
                    Text(verbatim: "JPG").tag("jpg")
                    Text(verbatim: "WebP").tag("webp")
                } label: {
                    SettingLabel(title: L("history.format"), detail: settings.photoFormat == "webp" ? L("history.format.webp") : nil)
                }.disabled(!settings.history)
            }
            Toggle(isOn: Binding(get: { sync.enabled }, set: { $0 ? (asking = true) : sync.disable() })) {
                SettingLabel(title: L("history.sync.title"), detail: L("history.sync.desc"))
            }
            if sync.enabled {
                Toggle(L("history.sync.photos"), isOn: $sync.photos)
            }
            if !sync.status.isEmpty { Text(verbatim: sync.status).font(.caption).foregroundStyle(.secondary) }
            Button(L("history.show")) { browsing = true }
            if let scans = data?.history, !scans.isEmpty {
                ForEach(Array(scans.suffix(10).reversed().enumerated()), id: \.offset) { _, scan in
                    HStack(spacing: 10) {
                        Image(systemName: scan.outcome == "ok" ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(scan.outcome == "ok" ? Brand.statusGreen : .secondary)
                            .accessibilityHidden(true)
                        SettingLabel(title: L("face.scan.\(scan.outcome)"), detail: Self.detail(scan))
                        Spacer(minLength: 0)
                        Text(String(format: "%.1f s", scan.seconds)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                Button(L("face.history.clear"), role: .destructive) { pending = .clearHistory }
            } else if data != nil {
                Text(L("face.history.none")).foregroundStyle(.secondary)
            }
        } header: {
            Text(L("face.history.title"))
        }
        .disabled(busy)
        .sheet(isPresented: $browsing, onDismiss: { run(["face-data"]) }) { AuthHistoryView() }
        .sheet(isPresented: $asking) { HistoryPassphraseSheet() }
    }

    private static func when(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .shortened)
    }
    private static func detail(_ look: FaceData.Look) -> String {
        let score = String(format: L("face.score"), look.score)
            + (look.weight.map { " · " + String(format: L("face.learn.trust"), Int(($0 * 100).rounded())) } ?? "")
        return look.date.map { when($0) + " · " + score } ?? score
    }
    private static func detail(_ scan: FaceData.Scan) -> String {
        var parts = [when(scan.date), L("face.kind.\(scan.kind)")]
        if let mode = scan.diagnostic, ["lock", "face", "token", "system", "keychain"].contains(mode) {
            parts.append(L("diag." + mode))
        }
        if let score = scan.score { parts.append(String(format: L("face.score"), score)) }
        if scan.turn == true { parts.append(L("face.scan.turned")) }
        if scan.shape == true { parts.append(L("patterns.history")) }
        return parts.joined(separator: " · ")
    }

    private func perform(_ action: Action) {
        run(action.command, facesChanged: action.changesFaces)
    }

    /// Every command answers with the state after it, except `adaptive-reset`.
    private func run(_ command: [String], facesChanged: Bool = false) {
        guard !busy else { return }
        busy = true
        let env = settings.env
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Run.faceid(command, env: env)
            let answer = command.first == "face-data" && result.code == 0 ? result.out : Run.faceid(["face-data"], env: env).out
            let decoded = try? JSONDecoder().decode(FaceData.self, from: Data(answer.utf8))
            DispatchQueue.main.async {
                busy = false
                data = decoded ?? data
                message = result.code == 0 ? "" : L(decoded == nil ? "face.data.unreadable" : "face.data.failed")
                if command.last == "clear-history" || facesChanged { sync.poll() }
                guard facesChanged, result.code == 0 else { return }
                HelperManager.shared.scheduleSeal(threshold: settings.threshold)
                changed()
            }
        }
    }
}
