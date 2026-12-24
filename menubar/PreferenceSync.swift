import Foundation
import Combine

// One small, user-visible document in iCloud Drive. No account credentials or provisioning secrets.
final class PreferenceSync: ObservableObject {
    static let shared = PreferenceSync()
    @Published var enabled = UserDefaults.standard.bool(forKey: "recognition.iCloud") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "recognition.iCloud")
            previous = nil
            generation += 1
            status = enabled ? L("sync.checking") : L("ui.off")
            poll()
        }
    }
    @Published private(set) var status = L("ui.off")
    /// What both sides last agreed on. Kept across launches: without it, a change made on this Mac
    /// or a label removed on the other one cannot be told from an old value.
    private var previous = UserDefaults.standard.data(forKey: PreferenceSync.baselineKey)
        .flatMap { try? JSONDecoder().decode(PortablePreferences.self, from: $0) } {
        didSet {
            guard previous != oldValue else { return }
            UserDefaults.standard.set(previous.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.baselineKey)
        }
    }
    private static let baselineKey = "recognition.iCloud.baseline"
    private var timer: Timer?
    private var busy = false, stopped = false
    /// The shared file's modification date when it was last reconciled.
    private var stamp: Date?
    private var generation = 0
    var applied: (() -> Void)?

    func start() {
        guard timer == nil else { return }
        stopped = false
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 5
    }

    /// Uninstalling: a pass that ends later must not write the removed preferences again.
    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
    }

    private var snapshot: PortablePreferences {
        let s = Settings.shared
        return PortablePreferences(hud: s.hud, modal: s.modal, scanOnHover: s.scanOnHover,
                                   scanOnLockInput: s.scanOnLockInput, notchText: HUDText.read(.standard))
    }

    private func write(_ preferences: PortablePreferences) {
        let s = Settings.shared
        s.modal = preferences.modal
        s.hud = preferences.hud
        s.scanOnHover = preferences.scanOnHover
        s.scanOnLockInput = preferences.scanOnLockInput
        HUDText.restore(preferences.notchText, keys: Set(HUDText.keys), to: .standard)
    }

    /// Runs a profile switch. While syncing, the synced settings stay as they are: a profile holds older
    /// values, and passing for an edit they would replace the newer ones on every Mac.
    func keepingShared(syncing: Bool? = nil, _ change: () -> Void) {
        let shared = syncing ?? enabled ? snapshot : nil
        change()
        if let shared, shared != snapshot { write(shared) }
    }

    private func poll() {
        guard enabled, !busy, !stopped else { return }
        busy = true
        let local = snapshot, baseline = previous, generation = self.generation, known = stamp
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                let fm = FileManager.default
                let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
                guard fm.ubiquityIdentityToken != nil, fm.isUbiquitousItem(at: drive) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let folder = drive.appendingPathComponent("Mugshot")
                let url = folder.appendingPathComponent("Preferences-v1.json")
                // Nothing changed here or in iCloud since the last pass: no file coordination
                // (the costly part, a round trip to the file provider) every few seconds.
                let before = Self.modified(url)
                if let baseline, baseline == local, before != nil, before == known, Self.settled(url) {
                    return (baseline, before)
                }
                if before == nil { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
                let merged = try Self.reconcile(url: url, local: local, previous: baseline)
                // The date read before: a write from another Mac landing meanwhile changes it, so
                // the next pass reconciles again (our own write costs one extra pass).
                return (merged, before)
            }
            DispatchQueue.main.async {
                self.busy = false
                guard self.enabled, !self.stopped else { return }
                // Turned off and on meanwhile: this pass is void, and the new one found it busy.
                guard self.generation == generation else { self.poll(); return }
                switch result {
                case .success(let (preferences, modified)):
                    self.previous = preferences
                    self.stamp = modified
                    // Preserve edits typed while file coordination was in progress.
                    let current = self.snapshot
                    let applied = Self.merge(local: current, remote: preferences, previous: local, preferLocal: true)
                    if applied != current {
                        self.write(applied)
                        self.applied?()
                    }
                    self.status = String(format: L("sync.active"), "Mugshot/Preferences-v1.json")
                case .failure(let error): self.status = String(format: L("sync.paused"), error.localizedDescription)
                }
            }
        }
    }

    static func modified(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Downloaded and without conflicts: only then may a pass skip coordination (which also
    /// starts the download and reports the conflict).
    static func settled(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                             .ubiquitousItemHasUnresolvedConflictsKey]) else { return false }
        return values.ubiquitousItemHasUnresolvedConflicts != true
            && (values.ubiquitousItemDownloadingStatus.map { $0 == .current } ?? true)
    }

    static func merge(local: PortablePreferences, remote: PortablePreferences,
                      previous: PortablePreferences, preferLocal: Bool = false) -> PortablePreferences {
        var merged = preferLocal ? remote : local
        let changes = preferLocal ? local : remote
        if let incoming = changes.notchText {
            var labels = merged.notchText ?? [:]
            for key in HUDText.keys where incoming[key] != previous.notchText?[key] {
                labels[key] = incoming[key]
            }
            merged.notchText = labels
        }
        return PortablePreferences(
            hud: changes.hud != previous.hud ? changes.hud : merged.hud,
            modal: changes.modal != previous.modal ? changes.modal : merged.modal,
            scanOnHover: changes.scanOnHover != previous.scanOnHover ? changes.scanOnHover : merged.scanOnHover,
            scanOnLockInput: changes.scanOnLockInput != previous.scanOnLockInput ? changes.scanOnLockInput : merged.scanOnLockInput,
            notchText: merged.notchText)
    }

    static func reconcile(url: URL, local: PortablePreferences, previous: PortablePreferences?) throws -> PortablePreferences {
        // Before coordination, which opens the file: a pipe there would never answer.
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG { throw CocoaError(.fileReadCorruptFile) }
        var coordinationError: NSError?
        var outcome: Result<PortablePreferences, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { file in
            outcome = Result {
                if FileManager.default.fileExists(atPath: file.path) {
                    let values = try file.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingStatusKey,
                                                                      .isRegularFileKey, .fileSizeKey])
                    if let state = values.ubiquitousItemDownloadingStatus, state != .current {
                        try FileManager.default.startDownloadingUbiquitousItem(at: file)
                        throw CocoaError(.fileReadUnknown)
                    }
                    // Checked before reading: the folder is shared, and a link or a huge file is not ours.
                    guard values.isRegularFile == true, (values.fileSize ?? .max) <= 128 * 1024 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    // Two Macs wrote while offline. iCloud shows both the same current version: keep
                    // it, or no Mac would ever sync again.
                    if values.ubiquitousItemHasUnresolvedConflicts == true {
                        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: file) ?? [] { version.isResolved = true }
                        try NSFileVersion.removeOtherVersionsOfItem(at: file)
                    }
                    let data = try Data(contentsOf: file)
                    guard data.count <= 128 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
                    let original = try JSONDecoder().decode(PortablePreferences.self, from: data)
                    guard HUDText.valid(original.notchText, keys: Set(HUDText.keys)) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    var remote = original
                    if remote.notchText == nil { remote.notchText = local.notchText }
                    // First sync: the file wins, but labels only this Mac has are kept.
                    if previous == nil, let own = local.notchText {
                        remote.notchText = own.merging(remote.notchText ?? [:]) { $1 }
                    }
                    let merged = previous.map { merge(local: local, remote: remote, previous: $0) } ?? remote
                    if merged != original { try JSONEncoder().encode(merged).write(to: file, options: .atomic) }
                    return merged
                }
                try JSONEncoder().encode(local).write(to: file, options: .atomic)
                return local
            }
        }
        if let error = coordinationError { throw error }
        guard let outcome else { throw CocoaError(.fileWriteUnknown) }
        return try outcome.get()
    }
}
