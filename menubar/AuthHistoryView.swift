import SwiftUI

/// Every scan this Mac keeps, and those the other Macs share, with the picture of each success.
struct AuthHistoryView: View {
    private enum Outcome: String, CaseIterable { case all, ok, failed }
    private struct Row: Identifiable, Equatable {
        let id: String
        let mac: UUID?
        let name: String
        let scan: AuthScan
    }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sync = HistorySync.shared
    @State private var rows: [Row] = []
    @State private var pictures: [String: URL] = [:]
    @State private var copies: [UUID: HistoryCloud.Copy] = [:]
    @State private var source = HistorySource.all
    @State private var outcome = Outcome.all
    @State private var selected: String?
    @State private var image: NSImage?
    @State private var loading = false
    @State private var session: UUID?
    @State private var removing = false
    @State private var deleting: Row?
    @State private var failed = false

    private var matches: (Row) -> Bool {
        { [source, outcome] row in
            source.includes(row.mac) && (outcome == .all || (outcome == .ok) == (row.scan.outcome == "ok"))
        }
    }
    private var current: Row? {
        guard let selected, let row = rows.first(where: { $0.id == selected }), matches(row) else { return nil }
        return row
    }
    private var others: [(UUID, HistoryIndex)] {
        copies.compactMap { mac, copy in if case .ready(let index) = copy { return (mac, index) } else { return nil } }
            .sorted { $0.1.name < $1.1.name }
    }
    var body: some View {
        let shown = source == .all && outcome == .all ? rows : rows.filter(matches)
        let locked = copies.values.contains(.locked)
        let downloading = copies.values.contains(.downloading)
        let outdated = copies.values.contains(.outdated)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                // Long names and languages: one below the other rather than cut off.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { macPicker.fixedSize(); outcomePicker.fixedSize() }
                    VStack(alignment: .leading, spacing: 8) { macPicker; outcomePicker }
                }
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                Button(L("history.refresh")) { load() }.disabled(loading).keyboardShortcut("r")
            }.padding(12)
            Divider()
            HStack(spacing: 0) {
                List(shown, selection: $selected) { row in line(row).tag(row.id) }
                    .frame(minWidth: 340)
                    .onDeleteCommand { if let row = current, row.mac == nil, row.scan.id != nil, !loading { deleting = row } }
                    .overlay { if shown.isEmpty && !loading { Text(L("face.history.none")).foregroundStyle(.secondary) } }
                Divider()
                detail.frame(width: 300)
            }
            if locked || downloading || outdated {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    if locked { Label(L("history.locked"), systemImage: "lock").foregroundStyle(mugshotWarning) }
                    if outdated { Label(L("history.outdated"), systemImage: "exclamationmark.triangle").foregroundStyle(mugshotWarning) }
                    if downloading { Label(L("history.downloading"), systemImage: "icloud.and.arrow.down").foregroundStyle(.secondary) }
                }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            Divider()
            HStack {
                if failed { Text(L("history.delete.failed")).foregroundStyle(mugshotWarning) }
                Text(String(format: L("history.count"), shown.count)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button(L("ui.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(12)
        }
        .frame(minWidth: 680, idealWidth: 720, maxWidth: .infinity, minHeight: 460, idealHeight: 560, maxHeight: .infinity)
        .quitsWhileOpen()
        .onAppear {
            if session == nil { session = UUID(); load() }
        }
        .onDisappear(perform: clearHistoryView)
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSessionInactive)) { _ in
            clearHistoryView()
            dismiss()
        }
        .onChange(of: selected) { _, _ in show() }
        .onChange(of: source) { _, _ in unselectHidden() }
        .onChange(of: outcome) { _, _ in unselectHidden() }
        .confirmationDialog(L("history.delete.confirm"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button(L("history.delete"), role: .destructive) { delete(row) }
        }
        .confirmationDialog(L("history.forget-mac.confirm"), isPresented: $removing, titleVisibility: .visible) {
            Button(L("history.forget-mac"), role: .destructive) {
                if case .remote(let mac) = source { source = .all; sync.forget(mac, load) }
            }
        }
    }

    private var macPicker: some View {
        Picker(L("history.mac"), selection: $source) {
            Text(L("history.all-macs")).tag(HistorySource.all)
            Text(L("history.this-mac")).tag(HistorySource.local)
            ForEach(others, id: \.0) { Text(verbatim: $0.1.name).tag(HistorySource.remote($0.0)) }
        }
    }
    private var outcomePicker: some View {
        Picker(L("history.outcome"), selection: $outcome) {
            ForEach(Outcome.allCases, id: \.self) { Text(L("history.outcome." + $0.rawValue)).tag($0) }
        }.pickerStyle(.segmented).labelsHidden()
    }

    private func line(_ row: Row) -> some View {
        HStack(spacing: 10) {
            Image(systemName: row.scan.outcome == "ok" ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(row.scan.outcome == "ok" ? Brand.statusGreen : .secondary).accessibilityHidden(true)
            SettingLabel(title: L("face.kind.\(row.scan.kind)") + " · " + L("face.scan.\(row.scan.outcome)"),
                         detail: Self.when(row.scan.date) + (row.mac == nil ? "" : " · " + row.name))
            Spacer(minLength: 0)
            if row.mac == nil, pictures[row.id] != nil {
                Image(systemName: "photo").foregroundStyle(.secondary).accessibilityLabel(L("history.picture"))
            }
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private var detail: some View {
        if let row = current {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let image {
                        Image(nsImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 10))
                            .frame(maxWidth: .infinity, maxHeight: 200)   // the buttons below stay in view
                            .accessibilityLabel(L("history.picture"))
                    } else {
                        RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)).frame(height: 160)
                            .overlay { Text(L("history.no-picture")).font(.callout).foregroundStyle(.secondary).padding() }
                    }
                    LabeledContent(L("history.when"), value: Self.when(row.scan.date))
                    LabeledContent(L("history.what"), value: L("face.kind.\(row.scan.kind)"))
                    LabeledContent(L("history.outcome"), value: L("face.scan.\(row.scan.outcome)"))
                    LabeledContent(L("history.mac")) { Text(verbatim: row.name) }
                    LabeledContent(L("history.took"), value: String(format: "%.1f s", row.scan.seconds))
                    if let score = row.scan.score { LabeledContent(L("history.score"), value: String(format: "%.2f", score)) }
                    if row.scan.turn == true { Text(L("face.scan.turned")).foregroundStyle(.secondary) }
                    if row.scan.shape == true { Text(L("patterns.history")).foregroundStyle(.secondary) }
                    if row.mac == nil, row.scan.id != nil {
                        HStack {
                            if let url = pictures[row.id] {
                                Button(L("history.reveal")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            }
                            Button(L("history.delete"), role: .destructive) { deleting = row }.disabled(loading)
                        }
                    }
                }.padding(14)
            }
        } else if case .remote = source {
            VStack(spacing: 12) {
                Text(L("history.select")).foregroundStyle(.secondary)
                Button(L("history.forget-mac"), role: .destructive) { removing = true }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(L("history.select")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static func when(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .standard)
    }

    private func clearHistoryView() {
        session = nil
        selected = nil
        image = nil
        deleting = nil
        removing = false
        loading = false
        rows = []
        pictures = [:]
        copies = [:]
    }

    private func load() {
        guard let ticket = session, !loading else { return }
        loading = true
        let days = Settings.shared.historyDays
        DispatchQueue.global(qos: .userInitiated).async {
            let folder = URL(fileURLWithPath: Paths.supportDir)
            let scans = LocalHistory.scans(in: folder, days: days), photos = LocalHistory.photos(in: folder)
            DispatchQueue.main.async {
                guard ticket == session else { return }
                pictures = photos
                sync.others { found in
                    guard ticket == session else { return }
                    // Legacy rows use their array position as an ID, which can change on refresh.
                    if current?.scan.id == nil { selected = nil }
                    source = source.available(in: found)
                    copies = found
                    let localName = L("history.this-mac")
                    var all = scans.enumerated().map { Row(id: $1.id ?? "local-\($0)", mac: nil, name: localName, scan: $1) }
                    for (mac, copy) in found {
                        guard case .ready(let index) = copy else { continue }
                        all += index.scans.enumerated().map { Row(id: "\(mac)/\($1.id ?? String($0))", mac: mac, name: index.name, scan: $1) }
                    }
                    rows = all.sorted { $0.scan.date > $1.scan.date }
                    loading = false
                    if current == nil { selected = nil }
                    show()
                }
            }
        }
    }
    /// What a filter hides is not shown, or deleted, next to the list.
    private func unselectHidden() {
        if current == nil { selected = nil }
    }
    private func show() {
        image = nil
        guard let row = current, let id = row.scan.id else { return }
        guard let mac = row.mac else {
            image = pictures[id].flatMap { NSImage(contentsOf: $0) }
            return
        }
        guard let ticket = session, row.scan.outcome == "ok" else { return }
        sync.photo(id, of: mac) { data in
            if ticket == session, selected == row.id { image = data.flatMap(NSImage.init(data:)) }
        }
    }
    private func delete(_ row: Row) {
        guard let ticket = session, let id = row.scan.id else { return }
        loading = true
        failed = false
        let env = Settings.shared.env
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Run.faceid(["face-data", "forget-scan", id], env: env)
            DispatchQueue.main.async {
                sync.poll()
                guard ticket == session else { return }
                loading = false
                failed = result.code != 0
                if !failed { selected = nil }
                load()
            }
        }
    }
}

/// Asks for the passphrase that all Macs share before the history leaves this one.
struct HistoryPassphraseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var again = ""
    @State private var failed = false
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L("history.sync.title"), systemImage: "icloud").font(.headline)
            Text(L("history.sync.passphrase")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField(L("ui.sync-passphrase-12-characters"), text: $passphrase)
            SecureField(L("history.sync.again"), text: $again)
            if failed { Text(L("history.sync.failed")).font(.callout).foregroundStyle(mugshotWarning) }
            HStack {
                Spacer()
                Button(L("ui.cancel-action"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(L("history.sync.start")) {
                    busy = true
                    failed = false
                    HistorySync.shared.enable(passphrase) { saved in busy = false; if saved { dismiss() } else { failed = true } }
                }
                .keyboardShortcut(.defaultAction).disabled(busy || passphrase.count < 12 || passphrase != again)
            }
        }.padding(20).frame(width: 420).interactiveDismissDisabled(busy).quitsWhileOpen()
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSessionInactive)) { _ in
            passphrase = ""
            again = ""
            dismiss()
        }
    }
}

/// Browsing or typing in a sheet is no reason to refuse to quit; setup and enrollment stay one.
private struct QuitsWhileOpen: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() { window?.preventsApplicationTerminationWhenModal = false }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
extension View {
    func quitsWhileOpen() -> some View { background(QuitsWhileOpen().accessibilityHidden(true)) }
}
