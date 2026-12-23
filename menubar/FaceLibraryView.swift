import SwiftUI
import LocalAuthentication
import Vision
import Security
import Combine

struct FaceLibraryView: View {
    var changed: () -> Void
    @State private var archive: FaceArchive?
    @State private var remote: [FaceSample]?
    @ObservedObject private var monitor = RecognitionEnvironment.shared
    @AppStorage("faceid.syncDeviceLabel") private var deviceLabel = "Mac"
    @ObservedObject private var automatic = ProfileAutoSync.shared
    @State private var profileJob: Task<[MacProfileCopy]?, Error>?
    @State private var copies: [MacProfileCopy]?
    @State private var selectedCopy = ""
    @State private var profileAction: ProfileAction?
    @State private var cloudFileExists = false
    @State private var intentID = ""
    private enum ProfileAction { case upload, settings, faces, remove }

    private func requestProfileAction(_ action: ProfileAction) {
        intentID = action == .upload ? monitor.configuration.selectedID?.uuidString ?? "" : selectedCopy
        profileAction = action
    }
    @State private var selected = 0
    @State private var busy = false
    @State private var confirmingImport = false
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
                    coverage(archive.samples.filter { $0.group == archive.samples[selected].group })
                } else { Text(L("ui.no-local-samples")).foregroundStyle(.secondary) }
                Divider()
                cloud(archive)
            } else {
                Text(L("ui.authenticate-with-macos-to-review-images-and-vectors-or-sync-face-data"))
                    .foregroundStyle(.secondary).font(.callout)
            }
            if automatic.enabled {
                HStack {
                    Label("Auto-sync · including while locked", systemImage: "icloud")
                    Spacer()
                    Button("Stop auto-sync") { automatic.stop() }
                }
            }
            if !automatic.status.isEmpty { Text(automatic.status).font(.caption).foregroundStyle(.secondary) }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .onChange(of: monitor.configuration.selectedID) { _, _ in profileJob?.cancel() }
        .opacity(confirmingImport ? 0 : 1)
        .disabled(confirmingImport)
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsLocked"))) { _ in lock() }
        .confirmationDialog(pending.map { L($0.rawValue) } ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            if let action = pending {
                Button(L(action.rawValue), role: .destructive) { execute(action) }
            }
        } message: { Text(pending.map { L("ui.confirm." + $0.id) } ?? "") }
        .alert("Confirm profile sync", isPresented: Binding(get: { profileAction != nil },
            set: { if !$0 { profileAction = nil } }), presenting: profileAction) { action in
                Button(L("ui.cancel-action"), role: .cancel) {}
                Button("Continue", role: .destructive) { performProfileAction(action) }
            } message: { action in
                switch action {
                case .upload: Text("Replace the encrypted iCloud copy for this Mac and profile, including all saved faces and images?")
                case .settings: Text("Add this profile without activating it? Review it in Access Conditions before applying settings.")
                case .remove: Text("Delete this encrypted Mac profile and its saved faces from iCloud? Local enrollments are unchanged.")
                case .faces: Text("Replace every local face and saved image with the selected profile’s library?")
                }
            }
        .onDisappear(perform: lock)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow,
               window === (NSApp.delegate as? AppController)?.settingsWC?.window { lock() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if archive != nil && !confirmingImport { lock() }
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
            Text("Photo and embedding · \(item.id)")
                .font(.caption.monospaced()).textSelection(.enabled)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115))], spacing: 12) {
                if let face = item.face { EyeLandmarks(data: face).id(item.id) }
                tile(L("ui.eye-region"), item.eyes)
                tile(L("ui.model-input"), item.aligned)
                tile(item.light.map { String(format: L("ui.lighting"), $0) } ?? "Lighting · unavailable", item.lighting)
                tile(L("ui.relative-motion"), item.motion)
            }
            if item.face == nil {
                Text(L("ui.no-images-were-saved-for-this-vector")).foregroundStyle(.secondary)
            }
            Text(L("ui.motion-compares-aligned-enrollment-frames-the-rgb-camera-does-not-measure-depth"))
                .font(.caption).foregroundStyle(.secondary)
            Text("Pose · \(item.directionLabel)   Scene brightness · \(item.sceneLight.map(String.init) ?? "—") / 255")
                .font(.caption.monospacedDigit())
            EmbeddingPlot(vector: item.vector)
            DisclosureGroup(String(format: L("ui.vector-count"), item.vector.count), isExpanded: $showingValues) {
                Text(item.vector.map { String(format: "%.4f", $0) }.joined(separator: "  "))
                    .font(.system(size: 10, design: .monospaced)).padding(.top, 6)
            }
            HStack {
                Menu(L("ui.manage-sample")) {
                    Button(L("ui.remove-saved-images"), role: .destructive) { pending = .images }
                        .disabled(item.face == nil && item.eyes == nil && item.aligned == nil &&
                                  item.lighting == nil && item.motion == nil && item.light == nil &&
                                  item.sector == nil && item.sceneLight == nil)
                    Button(L("ui.delete-this-vector"), role: .destructive) { pending = .sample }
                    Button(L("ui.remove-this-enrollment"), role: .destructive) { pending = .group }
                }.fixedSize()
                Spacer()
                if item.group == "Legacy" { Text(L("ui.legacy-samples-share-one-group")).font(.caption).foregroundStyle(.secondary) }
            }
        }.disabled(busy)
    }

    private func coverage(_ samples: [FaceSample]) -> some View {
        let lights = samples.compactMap(\.light).filter { (0...255).contains($0) }
        let dark = lights.filter { $0 < 60 }.count
        let normal = lights.filter { (60...180).contains($0) }.count
        let bright = lights.filter { $0 > 180 }.count
        return VStack(alignment: .leading, spacing: 4) {
            Text("Enrollment coverage").font(.caption.bold())
            Text("Lighting · dark \(dark) / normal \(normal) / bright \(bright) · unknown \(samples.count - lights.count)")
            Text("Lighting coverage · \(dark > 0 && normal > 0 && bright > 0 ? "all three ranges represented" : "incomplete")")
            Text("Pose · \(Set(samples.compactMap(\.sector).filter { (0...8).contains($0) }).count) / 9 directions")
            Text("Scene brightness · \(Set(samples.compactMap(\.sceneLight).filter { (0...255).contains($0) }.map { $0 < 60 ? 0 : $0 > 180 ? 2 : 1 }).count) / 3 ranges")
            Text("Counts describe saved samples, not recognition accuracy. Lighting is mean model-input brightness (0–255).")
        }
        .font(.caption).foregroundStyle(.secondary)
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
                .onChange(of: password) { _, _ in profileJob?.cancel(); remote = nil; copies = nil; selectedCopy = ""; message = "" }
            if (1..<12).contains(password.count) {
                Text(L("ui.sync-passphrase-too-short")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(L("ui.check-icloud")) { sync(local, upload: false) }
                Button(L("ui.upload")) { pending = .publish }.disabled(local.samples.isEmpty && remote == nil)
                if remote != nil { Button(L("ui.use-icloud-copy")) { pending = .restore } }
            }.disabled(password.count < 12)
            profileCloud(local)
        }.disabled(busy)
    }

    private var cloudSelection: MacProfileCopy? {
        copies?.first { $0.id == selectedCopy }
    }

    private var deviceID: UUID { monitor.macID }

    @ViewBuilder private func profileCloud(_ local: FaceArchive) -> some View {
        Divider()
        Label("Encrypted Mac profiles", systemImage: "desktopcomputer").font(.headline)
        Text("Save the active profile’s settings, access conditions and entire face library to iCloud Drive. Passwords, grants and paired keys stay local. Restore requires confirmation.")
            .font(.caption).foregroundStyle(.secondary)
        TextField("Name this Mac", text: $deviceLabel)
        HStack {
            Button("Refresh profiles") { exchangeProfiles(local, upload: false) }
            Button("Save profile and faces…") { requestProfileAction(.upload) }
                .disabled(copies == nil || deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          monitor.configuration.activeIndex == nil)
        }.disabled(password.count < 12 || busy)
        if !automatic.enabled, let active = monitor.configuration.selectedID,
           let saved = copies?.first(where: { $0.device == deviceID && $0.active == active }) {
            Button("Enable auto-sync for this profile") {
                automatic.enable(saved, password: password)
            }
            Text("Saves the sync passphrase in this Mac’s Keychain. While Mugshot runs, this profile and all face images and vectors sync every minute, even with Face Library locked. Remote imports still require authentication.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let copies, !copies.isEmpty {
            Picker("Mac and profile", selection: $selectedCopy) {
                ForEach(copies) { copy in
                    Text(copy.label + " · " + String(copy.device.uuidString.prefix(6))).tag(copy.id)
                }
            }
            if let copy = cloudSelection {
                Text("\(copy.saved.formatted()) · \(copy.samples.count) faces · threshold \(copy.options.threshold, specifier: "%.2f")")
                    .font(.caption).foregroundStyle(.secondary)
                Text("sudo · \(copy.options.sudo)   Dialogs · \(copy.options.dialog)   Save images · \(copy.options.analysis ? "On" : "Off")")
                    .font(.caption)
                HStack {
                    Button("Import settings…") { requestProfileAction(.settings) }
                    Button("Delete copy…", role: .destructive) { requestProfileAction(.remove) }
                    Button("Replace faces…") { requestProfileAction(.faces) }.disabled(copy.samples.isEmpty)
                }
            }
        } else if copies != nil { Text("No saved profiles").font(.caption) }
    }

    private func exchangeProfiles(_ local: FaceArchive, upload: Bool, removing: String? = nil) {
        guard !busy, password.count >= 12 else { return }
        let pass = password, ticket = session, baseline = copies
        let expected = cloudFileExists ? baseline : nil
        var next: [MacProfileCopy]?
        if let removing {
            guard let baseline, baseline.contains(where: { $0.id == removing }) else { return }
            next = baseline.filter { $0.id != removing }
        } else if upload {
            var configuration = monitor.configuration
            guard let baseline, let index = configuration.activeIndex else { return }
            let profile = configuration.profiles[index]
            // A profile export must not disclose other local profiles.
            configuration.profiles = [profile]
            configuration.profiles[0].savedSettings = nil
            let copy = MacProfileCopy(device: deviceID, label: MacProfileCopy.label(deviceLabel, profile.name),
                                      active: profile.id, profiles: configuration, saved: Date(),
                                      samples: local.samples, options: SyncOptions(Settings.shared))
            next = baseline.filter { $0.id != copy.id } + [copy]
        }
        let outgoing = next
        busy = true
        Task { @MainActor in
            guard session == ticket, NSApp.isActive else { if session == ticket { lock() }; return }
            defer { if session == ticket { busy = false; profileJob = nil } }
            do {
                guard session == ticket, pass == password else { return }
                let job = Task.detached {
                    if upload {
                        guard try FaceArchive.local().revision == local.revision else { throw CocoaError(.fileWriteFileExists) }
                    }
                    let result = try FaceCloud.exchange(profile: true, password: pass, publish: outgoing,
                                                        expected: expected,
                                                        validate: MacProfileCopy.validate)
                    return result
                }
                profileJob = job
                let result = try await job.value
                guard session == ticket, password == pass else { return }
                if let target = removing ?? outgoing?.last?.id { automatic.manualWrite(result ?? [], target: target) }
                cloudFileExists = result != nil
                copies = result ?? []
                if upload || result?.contains(where: { $0.id == selectedCopy }) != true {
                    selectedCopy = result?.last?.id ?? ""
                }
                message = removing != nil ? "Cloud copy deleted" : upload ? "Encrypted profile saved" : "Profiles refreshed"
            } catch {
                if session == ticket { copies = nil; message = L("ui.sync-paused-check-the-passphrase-and-icloud-copy") }
            }
        }
    }

    private func performProfileAction(_ action: ProfileAction) {
        guard let local = archive, !busy else { return }
        let target = intentID
        let candidate = cloudSelection
        guard !target.isEmpty, action == .upload ? monitor.configuration.selectedID?.uuidString == target : candidate?.id == target else { return }
        let ticket = session
        busy = true
        Task { @MainActor in
            guard session == ticket else { return }
            confirmingImport = true
            let granted = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Confirm the selected Mugshot profile sync operation")
            guard session == ticket else { return }
            confirmingImport = false; busy = false
            guard granted == true, NSApp.isActive, archive?.revision == local.revision else { lock(); return }
            if action == .upload {
                guard monitor.configuration.selectedID?.uuidString == target else { return }
                exchangeProfiles(local, upload: true)
                return
            }
            guard let copy = candidate, copy == cloudSelection, let index = copy.profiles.activeIndex else { return }
            if action == .remove {
                exchangeProfiles(local, upload: false, removing: target)
            } else if action == .faces {
                let previous = remote
                remote = copy.samples
                execute(.restore)
                remote = previous
            } else {
                // Downloading settings cannot switch the active access policy or authorize a seal.
                var profile = copy.profiles.profiles[index]
                profile.id = UUID()
                profile.automatic = false
                profile.name = copy.label
                var options = copy.options
                if copy.device != deviceID {
                    options.camera = Settings.shared.cameraIndex
                    options.primaryCameraID = Settings.shared.primaryCameraID
                    options.backupCameraID = Settings.shared.backupCameraID
                    options.standby = Settings.shared.standby
                    options.cameraKeepOnAC = nil
                    options.display = Settings.shared.lockHUDDisplay
                }
                guard let data = try? JSONEncoder().encode(options) else { return }
                profile.savedSettings = data
                var updated = monitor.configuration
                updated.profiles.append(profile)
                guard updated.isValid else { return }
                monitor.configuration = updated
                message = "Imported. Select the profile in Access Conditions and apply its saved settings."
            }
        }
    }

    private func lock() {
        profileJob?.cancel(); profileJob = nil
        copies = nil; selectedCopy = ""; profileAction = nil; confirmingImport = false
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
                guard NSApp.isActive else { lock(); return }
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

// Raw embedding components, not a spatial projection or a face reconstruction.
private struct EmbeddingPlot: View {
    let vector: [Float]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Embedding components · same sample").font(.caption)
            Canvas { context, size in
                guard vector.count > 1 else { return }
                let peak = vector.reduce(Float(0)) { $1.isFinite ? max($0, abs($1)) : $0 }
                guard peak > 0 else { return }
                let mid = size.height / 2
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: mid))
                baseline.addLine(to: CGPoint(x: size.width, y: mid))
                context.stroke(baseline, with: .color(.secondary.opacity(0.3)))
                var path = Path()
                var connected = false
                for (index, value) in vector.enumerated() {
                    guard value.isFinite else { connected = false; continue }
                    let point = CGPoint(x: CGFloat(index) / CGFloat(vector.count - 1) * size.width,
                                        y: mid - CGFloat(value / peak) * mid)
                    if connected { path.addLine(to: point) } else { path.move(to: point) }
                    connected = true
                }
                context.stroke(path, with: .color(.accentColor), lineWidth: 1)
            }
            .frame(height: 52)
            .accessibilityLabel("Embedding plot, \(vector.count) components, scaled to this sample's largest magnitude")
            Text("Component index → · zero centered · per-sample scale · not pose or similarity")
                .font(.caption2).foregroundStyle(.secondary)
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

// A named snapshot is scoped to a random local installation ID and access profile.
// Neither system authorization nor peer trust can be transferred by a snapshot.
private struct MacProfileCopy: Codable, Equatable, Identifiable {
    var id: String { device.uuidString + "/" + active.uuidString }
    let device: UUID
    let label: String
    let active: UUID
    let profiles: RecognitionProfiles
    let saved: Date
    let samples: [FaceSample]
    let options: SyncOptions

    static func label(_ device: String, _ profile: String) -> String {
        func clean(_ text: String) -> String {
            let value = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return String(value.prefix(40))
        }
        return clean(device) + " · " + clean(profile)
    }

    static func validate(_ copies: [Self]) throws {
        guard copies.count <= 64, Set(copies.map(\.id)).count == copies.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for copy in copies {
            guard copy.profiles.isValid, copy.profiles.selectedID == copy.active,
                  copy.profiles.profiles.count == 1, copy.profiles.activeIndex != nil, copy.label.count <= 100, !copy.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  copy.label.rangeOfCharacter(from: .controlCharacters) == nil,
                  copy.profiles.profiles.first?.savedSettings == nil,
                  copy.profiles.profiles.allSatisfy({ $0.rules.places.allSatisfy(\.isValid) }),
                  copy.options.valid else { throw CocoaError(.fileReadCorruptFile) }
            try FaceCloud.validate(copy.samples)
        }
    }
}

struct SyncOptions: Codable, Equatable {
    let timeout, faceWait, lockWait, threshold, dialogGrace, keychainGrace: Double
    let hud, adaptive, history, parallax, hover, input, lid, dock, menu, analysis: Bool
    let dialog, sudo: String
    var display: String
    var camera: Int
    var primaryCameraID, backupCameraID: String?
    var cameraKeepOnAC: Bool?
    var standby: CameraStandby?
    var menuIcon: String?
    let limits: [String: Int]
    let shortcut: LockScreenShortcut
    let appearance: [String: String]
    var notchText: [String: String]?
    var notchSpeed: Double?
    var notchIcon: String?
    var notchLift: [String]?
    var notchGlowColor, notchBorderColor: String?
    var notchGlowRadius, notchGlowBrightness: Double?
    static let notchTextStates = ["scan", "success", "failure", "turn", "look", "blink", "light", "peer"]
    static let choices = [
        "notchStyle": ["fusion", "glow", "faceid", "ice"],
        "notchSize": ["standard", "compact", "large"],
        "notchMotion": ["smooth", "quick", "reduced"],
        "successStyle": ["standard", "glow", "outline"],
        "warningStyle": ["outline", "glow", "standard"],
        "errorStyle": ["glow", "outline", "standard"],
        "successMotion": ["bounce", "pulse", "shake", "still"],
        "warningMotion": ["pulse", "bounce", "shake", "still"],
        "errorMotion": ["shake", "pulse", "bounce", "still"]
    ]

    init(_ s: Settings) {
        let d = UserDefaults.standard
        timeout = s.timeout; faceWait = s.faceWait; lockWait = s.lockWait
        threshold = s.threshold; dialogGrace = s.dialogGrace; keychainGrace = s.keychainGrace
        hud = s.hud; adaptive = s.adaptive; history = s.history; parallax = s.parallax
        hover = s.scanOnHover; input = s.scanOnLockInput; lid = s.scanOnLidOpen
        dock = d.bool(forKey: "faceid.showDock"); menu = d.object(forKey: "faceid.showMenuBar") as? Bool ?? true
        analysis = d.bool(forKey: "faceid.keepAnalysis")
        dialog = s.dialogMode; sudo = s.sudoMode; display = s.lockHUDDisplay
        primaryCameraID = s.primaryCameraID
        backupCameraID = s.backupCameraID
        standby = s.standby
        menuIcon = d.string(forKey: "faceid.menuIcon") ?? "default"
        camera = s.cameraIndex; limits = s.limits.dictionary; shortcut = s.lockScreenShortcut
        notchSpeed = d.object(forKey: "faceid.notchSpeed") as? Double ?? 1
        notchIcon = d.string(forKey: "faceid.notchIcon") ?? "theme"
        notchGlowColor = d.string(forKey: "faceid.notchGlowColor") ?? ""
        notchBorderColor = d.string(forKey: "faceid.notchBorderColor") ?? ""
        notchGlowRadius = d.object(forKey: "faceid.notchGlowRadius") as? Double ?? 16
        notchGlowBrightness = d.object(forKey: "faceid.notchGlowBrightness") as? Double ?? 0.85
        notchText = Dictionary(uniqueKeysWithValues: Self.notchTextStates.flatMap { state in
            ["title", "message"].compactMap { field in
                let key = "notchText." + state + "." + field
                return d.string(forKey: "faceid." + key).map { (key, $0) }
            }
        })
        let motionKeys = ["successMotion", "warningMotion", "errorMotion"]
        notchLift = motionKeys.filter { d.string(forKey: "faceid." + $0) == "lift" }
        appearance = Dictionary(uniqueKeysWithValues: Self.choices.map { key, values in
            let value = d.string(forKey: "faceid." + key) ?? values[0]
            return (key, value == "lift" && motionKeys.contains(key) ? values[0] : value)
        })
    }

    var valid: Bool {
        (3...15).contains(timeout) && (2.5...8).contains(faceWait) && (4.5...6).contains(lockWait)
            && (0.30...0.50).contains(threshold) && (0...10).contains(dialogGrace)
            && (0...10).contains(keychainGrace) && (dock || menu)
            && (menuIcon.map { ["default", "face", "shield", "camera"].contains($0) } ?? true)
            && ["together", "face-first", "off"].contains(dialog)
            && ["together", "face-first", "touchid-first", "off"].contains(sudo)
            && [primaryCameraID, backupCameraID].compactMap { $0 }.allSatisfy {
                $0.utf8.count <= 512 && !$0.contains(where: \.isNewline)
            }
            && (standby?.valid ?? true)
            && (-1...1024).contains(camera) && display.utf8.count <= 256
            && SealLimits(limits)?.dictionary == limits && appearance.count == Self.choices.count
            && (notchSpeed.map { $0.isFinite && (0.75...2).contains($0) } ?? true)
            && (notchIcon.map { ["theme", "face", "shield", "focus", "iris"].contains($0) } ?? true)
            && [notchGlowColor, notchBorderColor].compactMap { $0 }.allSatisfy {
                $0.isEmpty || ($0.count == 6 && UInt32($0, radix: 16) != nil)
            }
            && (notchGlowRadius.map { (0...40).contains($0) } ?? true)
            && (notchGlowBrightness.map { (0...1).contains($0) } ?? true)
            && (notchLift?.allSatisfy { ["successMotion", "warningMotion", "errorMotion"].contains($0) } ?? true)
            && (notchText?.allSatisfy { key, value in
                Self.notchTextStates.contains { state in
                    key == "notchText." + state + ".title" || key == "notchText." + state + ".message"
                } && value.count <= 64 && value.utf8.count <= 256 && !value.contains(where: \.isNewline)
            } ?? true)
            && appearance.allSatisfy { Self.choices[$0.key]?.contains($0.value) == true }
    }

    @MainActor func apply(sameDevice: Bool) {
        guard valid, let security = SealLimits(limits) else { return }
        let s = Settings.shared, d = UserDefaults.standard
        s.timeout = timeout; s.faceWait = faceWait; s.lockWait = lockWait
        s.threshold = threshold; s.dialogGrace = dialogGrace; s.keychainGrace = keychainGrace
        s.hud = hud; s.adaptive = adaptive; s.history = history; s.parallax = parallax
        s.scanOnHover = hover; s.scanOnLockInput = input; s.scanOnLidOpen = lid
        s.dialogMode = dialog; s.sudoMode = sudo; s.lockScreenShortcut = shortcut
        s.dialogKeychain = !security.skipKeychain; s.autofillSystem = !security.skipSystem
        s.dialogConfirm = security.confirmDialogs; s.limits = security
        if sameDevice {
            s.cameraIndex = camera
            s.primaryCameraID = primaryCameraID
            if let backupCameraID { s.backupCameraID = backupCameraID }
            if let standby { s.standby = standby }
            else if let cameraKeepOnAC { s.standby = CameraStandby(enabled: cameraKeepOnAC) }
            s.lockHUDDisplay = display
        }
        if let notchSpeed { d.set(notchSpeed, forKey: "faceid.notchSpeed") }
        if let notchIcon { d.set(notchIcon, forKey: "faceid.notchIcon") }
        if let notchGlowColor { d.set(notchGlowColor, forKey: "faceid.notchGlowColor") }
        if let notchBorderColor { d.set(notchBorderColor, forKey: "faceid.notchBorderColor") }
        if let notchGlowRadius { d.set(notchGlowRadius, forKey: "faceid.notchGlowRadius") }
        if let notchGlowBrightness { d.set(notchGlowBrightness, forKey: "faceid.notchGlowBrightness") }
        if let notchText {
            for state in Self.notchTextStates {
                for field in ["title", "message"] {
                    let key = "notchText." + state + "." + field
                    d.set(notchText[key], forKey: "faceid." + key)
                }
            }
        }
        for (key, value) in appearance { d.set(value, forKey: "faceid." + key) }
        for key in notchLift ?? [] { d.set("lift", forKey: "faceid." + key) }
        if let menuIcon {
            d.set(menuIcon, forKey: "faceid.menuIcon")
            (NSApp.delegate as? AppController)?.applyMenuIcon()
        }
        d.set(analysis, forKey: "faceid.keepAnalysis")
        d.set(dock, forKey: "faceid.showDock"); d.set(menu, forKey: "faceid.showMenuBar")
        (NSApp.delegate as? AppController)?.applyVisibility()
    }
}


// Only the signed app stores the opt-in credential. Never forward it to the engine,
// a command line, UserDefaults, iCloud Keychain or an unlocked SwiftUI view.
enum ProfileSyncCredential {
    private static var query: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "us.myong.mugshot.profile-sync",
         kSecAttrAccount as String: "local-profile-v1",
         kSecAttrSynchronizable as String: false,
         kSecUseAuthenticationContext as String: context]
    }

    static func store(_ password: String) throws {
        guard password.count >= 12 else { throw CocoaError(.coderInvalidValue) }
        var data = Data(password.utf8)
        defer { data.resetBytes(in: 0..<data.count) }
        var item = query
        item.removeValue(forKey: kSecUseAuthenticationContext as String)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess
            else { throw CocoaError(.fileWriteNoPermission) }
        } else if status != errSecSuccess { throw CocoaError(.fileWriteNoPermission) }
    }

    static func read() throws -> String {
        var item = query
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              var data = value as? Data else { throw CocoaError(.fileReadNoPermission) }
        defer { data.resetBytes(in: 0..<data.count) }
        guard let pass = String(data: data, encoding: .utf8), pass.count >= 12 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return pass
    }

    static func remove() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

@MainActor
final class ProfileAutoSync: ObservableObject {
    static let shared = ProfileAutoSync()
    private static let preference = "faceid.profileAutoSync.v1"
    private struct Selection: Codable, Equatable {
        let device, profile: UUID
        let saved: Date
    }
    private struct Inputs: Equatable {
        let profile: RecognitionProfile
        let options: SyncOptions
        let label: String
        let dates: [Date?]
        let cloud: Date
    }
    @Published private(set) var enabled = false
    @Published private(set) var status = ""
    private var selection: Selection?
    private var timer: Timer?
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private var previous: Inputs?
    private var observation: AnyCancellable?

    func start() {
        guard timer == nil else { return }
        if let data = UserDefaults.standard.data(forKey: Self.preference),
           let saved = try? JSONDecoder().decode(Selection.self, from: data) {
            selection = saved
            enabled = true
        }
        observation = RecognitionEnvironment.shared.$configuration.map(\.selectedID)
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                Task { @MainActor in
                    self?.cancelPending()
                    self?.tick()
                }
            }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in ProfileAutoSync.shared.tick() }
        }
        timer?.tolerance = 5
        tick()
    }

    private func remember(_ copy: MacProfileCopy) {
        let value = Selection(device: copy.device, profile: copy.active, saved: copy.saved)
        selection = value
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: Self.preference)
        enabled = true
    }

    fileprivate func enable(_ copy: MacProfileCopy, password: String) {
        do {
            try ProfileSyncCredential.store(password)
            remember(copy)
            status = "Auto-sync enabled"
            tick()
        } catch { status = "Keychain unavailable. Auto-sync is off." }
    }

    fileprivate func manualWrite(_ copies: [MacProfileCopy], target: String) {
        guard let selected = selection, target == selected.device.uuidString + "/" + selected.profile.uuidString else { return }
        guard let copy = copies.first(where: { $0.device == selected.device && $0.active == selected.profile }) else {
            stop()
            return
        }
        cancelPending()
        remember(copy)
    }

    private func cancelPending() {
        generation = UUID()
        job?.cancel()
        job = nil
        previous = nil
    }

    func stop() {
        cancelPending()
        selection = nil
        enabled = false
        UserDefaults.standard.removeObject(forKey: Self.preference)
        status = ProfileSyncCredential.remove() ? "" : "Sync stopped. Keychain removal failed."
    }

    func tick() {
        guard let selected = selection, job == nil else { return }
        let settings = RecognitionEnvironment.shared.configuration
        guard settings.isValid, let index = settings.activeIndex, settings.profiles[index].id == selected.profile,
              UserDefaults.standard.string(forKey: "faceid.syncDeviceID") == selected.device.uuidString else {
            status = "Auto-sync paused · another profile is selected"
            return
        }
        var profile = settings.profiles[index]
        profile.savedSettings = nil
        let label = UserDefaults.standard.string(forKey: "faceid.syncDeviceLabel") ?? "Mac"
        let options = SyncOptions(Settings.shared)
        let token = generation
        let old = previous
        let active = profile
        var isolated = settings
        isolated.profiles = [profile]
        let exported = isolated
        job = Task {
            defer { if token == generation { job = nil } }
            guard token == generation else { return }
            let worker = Task.detached(priority: .utility) { () throws -> (Inputs?, MacProfileCopy?) in
                try Task.checkCancellation()
                let dates = ["embeddings.npy", "samples.json"].map {
                    try? URL(fileURLWithPath: Paths.supportDir).appendingPathComponent($0)
                        .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                }
                let input = FaceCloud.profileStamp().map {
                    Inputs(profile: active, options: options, label: label, dates: dates, cloud: $0)
                }
                if let input, input == old { return (input, nil) }
                let pass = try ProfileSyncCredential.read()
                let baseline: [MacProfileCopy]? = try FaceCloud.exchange(profile: true, password: pass,
                    publish: nil, expected: nil, validate: MacProfileCopy.validate)
                guard let baseline, let current = baseline.first(where: {
                    $0.device == selected.device && $0.active == selected.profile
                }), current.saved == selected.saved else { throw CocoaError(.fileWriteFileExists) }
                try Task.checkCancellation()
                let archive = try FaceArchive.local()
                let copy = MacProfileCopy(device: selected.device, label: MacProfileCopy.label(label, active.name),
                    active: selected.profile, profiles: exported, saved: Date(), samples: archive.samples, options: options)
                if copy.samples == current.samples && copy.options == current.options &&
                    copy.profiles == current.profiles && copy.label == current.label { return (input, nil) }
                // Never propagate a missing/unreadable local enrollment as an automatic deletion.
                guard !copy.samples.isEmpty || current.samples.isEmpty else { throw CocoaError(.fileReadUnknown) }
                try Task.checkCancellation()
                let outgoing = try FaceCloud.replacing(baseline, with: copy, expectedDate: selected.saved, saved: \.saved)
                _ = try FaceCloud.exchange(profile: true, password: pass, publish: outgoing,
                    expected: baseline, validate: MacProfileCopy.validate)
                return (nil, copy)
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                  onCancel: { worker.cancel() })
                guard token == generation else { return }
                previous = result.0
                if let copy = result.1 { remember(copy) }
                status = "Auto-sync · " + Date().formatted(date: .omitted, time: .shortened)
            } catch {
                guard token == generation else { return }
                previous = nil
                status = "Sync paused · check iCloud, Keychain or refresh the saved copy"
            }
        }
    }
}
