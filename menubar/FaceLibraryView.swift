import SwiftUI
import LocalAuthentication
import Vision

struct FaceLibraryView: View {
    var changed: () -> Void
    @State private var archive: FaceArchive?
    @State private var remote: [FaceSample]?
    @State private var selected = 0
    @State private var busy = false
    @State private var message = ""
    @State private var password = ""
    @State private var pending: Action?
    @State private var session = UUID()
    @State private var showingValues = false
    private enum Action: String, Identifiable {
        case sample = "ui.delete-this-vector"
        case images = "ui.remove-saved-images"
        case group = "ui.remove-this-enrollment"
        case publish = "ui.replace-icloud-copy"
        case restore = "ui.replace-local-enrollments"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L("ui.face-library"), systemImage: "person.crop.rectangle.stack")
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if archive != nil { Button(L("ui.lock"), action: lock) }
                else { Button(L("ui.unlock"), action: unlock).disabled(busy) }
            }
            if let archive {
                if archive.samples.indices.contains(selected) {
                    sampleView(archive.samples[selected], count: archive.samples.count)
                } else { Text(L("ui.no-local-samples")).foregroundStyle(.secondary) }
                Divider()
                cloud(archive)
            } else {
                Text(L("ui.authenticate-with-macos-to-review-images-and-vectors-or-sync-face-data"))
                    .foregroundStyle(.secondary).font(.callout)
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .confirmationDialog(pending.map { L($0.rawValue) } ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            if let action = pending {
                Button(L(action.rawValue), role: .destructive) { execute(action) }
            }
        } message: { Text(pending.map { L("ui.confirm." + $0.id) } ?? "") }
        .onDisappear(perform: lock)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if archive != nil { lock() }
        }
    }

    private func sampleView(_ item: FaceSample, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(item.group == "Legacy" ? L("ui.previous-enrollment") : String(format: L("ui.enrollment"), String(item.group.prefix(6))))
                Spacer()
                Stepper(String(format: L("ui.sample-count"), selected + 1, count), value: $selected, in: 0...(count - 1))
                    .fixedSize()
            }
            if let face = item.face {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 115))], spacing: 12) {
                    EyeLandmarks(data: face).id(item.id)
                    tile(L("ui.eye-region"), item.eyes)
                    tile(L("ui.model-input"), item.aligned)
                    tile(String(format: L("ui.lighting"), item.light ?? 0), item.lighting)
                    tile(L("ui.relative-motion"), item.motion)
                }
                Text(L("ui.motion-compares-aligned-enrollment-frames-the-rgb-camera-does-not-measure-depth"))
                    .font(.caption).foregroundStyle(.secondary)
            } else { Text(L("ui.no-images-were-saved-for-this-vector")).foregroundStyle(.secondary) }
            DisclosureGroup(String(format: L("ui.vector-count"), item.vector.count), isExpanded: $showingValues) {
                Text(item.vector.map { String(format: "%.4f", $0) }.joined(separator: "  "))
                    .font(.system(size: 10, design: .monospaced)).padding(.top, 6)
            }
            HStack {
                Menu(L("ui.manage-sample")) {
                    Button(L("ui.remove-saved-images"), role: .destructive) { pending = .images }.disabled(item.face == nil)
                    Button(L("ui.delete-this-vector"), role: .destructive) { pending = .sample }
                    Button(L("ui.remove-this-enrollment"), role: .destructive) { pending = .group }
                }.fixedSize()
                Spacer()
                if item.group == "Legacy" { Text(L("ui.legacy-samples-share-one-group")).font(.caption).foregroundStyle(.secondary) }
            }
        }.disabled(busy)
    }

    @ViewBuilder private func tile(_ title: String, _ data: Data?) -> some View {
        if let data, let image = NSImage(data: data) {
            VStack {
                Image(nsImage: image).resizable().scaledToFit().frame(height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text(title).font(.caption)
            }
        }
    }

    private func cloud(_ local: FaceArchive) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("ui.face-sync-icloud-drive"), systemImage: "icloud").font(.headline)
            Text(L("ui.manual-sync-includes-vectors-and-saved-analysis-images-use-the-same-separate-passphrase-on-both-macs"))
                .font(.callout).foregroundStyle(.secondary)
            SecureField(L("ui.sync-passphrase-12-characters"), text: $password)
                .onChange(of: password) { _, _ in remote = nil; message = "" }
            if (1..<12).contains(password.count) {
                Text(L("ui.sync-passphrase-too-short")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(L("ui.check-icloud")) { sync(local, upload: false) }
                Button(L("ui.upload")) { pending = .publish }.disabled(local.samples.isEmpty && remote == nil)
                if remote != nil { Button(L("ui.use-icloud-copy")) { pending = .restore } }
            }.disabled(password.count < 12)
        }.disabled(busy)
    }

    private func lock() {
        session = UUID()
        archive = nil; remote = nil; pending = nil; busy = false
        password = ""; message = ""; selected = 0; showingValues = false
    }

    private func unlock() {
        let ticket = session
        busy = true
        Task { @MainActor in
            do {
                let granted = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                    localizedReason: L("ui.manage-mugshot-face-enrollments"))
                guard granted, ticket == session else { return }
                let local = try await Task.detached { try FaceArchive.local() }.value
                guard ticket == session else { return }
                archive = local
                message = ""
            } catch { if ticket == session { message = error.localizedDescription } }
            if ticket == session { busy = false }
        }
    }

    private func sync(_ local: FaceArchive, upload: Bool) {
        let pass = password, expected = remote, ticket = session
        busy = true
        Task { @MainActor in
            do {
                let result = try await Task.detached {
                    try FaceCloud.access(password: pass, publish: upload ? local.samples : nil, expected: expected)
                }.value
                guard ticket == session else { return }
                remote = result
                message = result.map { $0 == local.samples ? L("ui.local-and-icloud-drive-copies-match") :
                    String(format: L("ui.cloud-count"), $0.count, local.samples.count) } ?? L("ui.no-icloud-copy-yet")
            } catch {
                if ticket == session { message = L("ui.sync-paused-check-the-passphrase-and-icloud-copy") + error.localizedDescription }
            }
            if ticket == session { busy = false }
        }
    }

    private func execute(_ action: Action) {
        guard var local = archive, !busy else { return }
        if action == .publish { sync(local, upload: true); return }
        if action == .restore {
            guard let remote else { return }
            local.samples = remote
        } else {
            guard local.samples.indices.contains(selected) else { return }
            let group = local.samples[selected].group
            switch action {
            case .images: local.samples[selected].clearImages()
            case .sample: local.samples.remove(at: selected)
            case .group: local.samples.removeAll { $0.group == group }
            default: return
            }
        }
        let ticket = session, updated = local
        busy = true
        Task { @MainActor in
            do {
                let result = try await Task.detached { try FaceArchive.local(replacing: updated) }.value
                HelperManager.shared.scheduleSeal()
                changed()
                guard ticket == session else { return }
                archive = result; selected = 0; message = L("ui.local-face-library-updated")
            } catch { if ticket == session { message = L("ui.could-not-save-lock-and-reopen-the-library") } }
            if ticket == session { busy = false }
        }
    }
}

// Draw only observations returned by Vision. A missing point stays unavailable.
private struct EyeLandmarks: View {
    let data: Data
    @State private var pupils: [CGPoint] = []
    var body: some View {
        VStack {
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().frame(width: 92, height: 92)
                    .overlay {
                        Canvas { context, size in
                            for p in pupils {
                                let rect = CGRect(x: p.x * size.width - 3, y: (1-p.y) * size.height - 3,
                                                  width: 6, height: 6)
                                context.stroke(Path(ellipseIn: rect), with: .color(.cyan), lineWidth: 1.5)
                            }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            Text(pupils.count == 2 ? L("ui.pupils") : L("ui.no-gaze")).font(.caption)
        }.task {
            let data = data
            let points = await Task.detached { () -> [CGPoint] in
                let request = VNDetectFaceLandmarksRequest()
                do { try VNImageRequestHandler(data: data, options: [:]).perform([request]) }
                catch { return [] }
                guard let faces = request.results, faces.count == 1, let face = faces.first,
                      let landmarks = face.landmarks, let l = landmarks.leftPupil?.normalizedPoints.first,
                      let r = landmarks.rightPupil?.normalizedPoints.first else { return [] }
                let box = face.boundingBox
                return [l,r].map { CGPoint(x: box.minX + $0.x * box.width, y: box.minY + $0.y * box.height) }
            }.value
            if !Task.isCancelled { pupils = points }
        }
    }
}
