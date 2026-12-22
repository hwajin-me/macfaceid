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
    private var previous: PortablePreferences?
    private var timer: Timer?
    private var busy = false
    /// The shared file's modification date when it was last reconciled.
    private var stamp: Date?
    private var generation = 0
    var applied: (() -> Void)?

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 5
    }

    private var snapshot: PortablePreferences {
        let s = Settings.shared
        return PortablePreferences(hud: s.hud, modal: s.modal, scanOnHover: s.scanOnHover,
                                   scanOnLockInput: s.scanOnLockInput)
    }

    private func poll() {
        guard enabled, !busy else { return }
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
                guard self.enabled, self.generation == generation, self.snapshot == local else { return }
                switch result {
                case .success(let (preferences, modified)):
                    self.previous = preferences
                    self.stamp = modified
                    if preferences != local {
                        let s = Settings.shared
                        s.modal = preferences.modal
                        s.hud = preferences.hud
                        s.scanOnHover = preferences.scanOnHover
                        s.scanOnLockInput = preferences.scanOnLockInput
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

    static func reconcile(url: URL, local: PortablePreferences, previous: PortablePreferences?) throws -> PortablePreferences {
        var coordinationError: NSError?
        var outcome: Result<PortablePreferences, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { file in
            outcome = Result {
                if FileManager.default.fileExists(atPath: file.path) {
                    let values = try file.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingStatusKey])
                    if values.ubiquitousItemHasUnresolvedConflicts == true { throw CocoaError(.fileWriteFileExists) }
                    if let state = values.ubiquitousItemDownloadingStatus, state != .current {
                        try FileManager.default.startDownloadingUbiquitousItem(at: file)
                        throw CocoaError(.fileReadUnknown)
                    }
                    let remote = try JSONDecoder().decode(PortablePreferences.self, from: Data(contentsOf: file))
                    // Import on first use. Do not overwrite a concurrent edit from another Mac.
                    if previous == nil || local == previous { return remote }
                    if let previous, remote != previous {
                        // Merge independent edits; remote wins only the same-field conflict.
                        let merged = PortablePreferences(
                            hud: remote.hud != previous.hud ? remote.hud : local.hud,
                            modal: remote.modal != previous.modal ? remote.modal : local.modal,
                            scanOnHover: remote.scanOnHover != previous.scanOnHover ? remote.scanOnHover : local.scanOnHover,
                            scanOnLockInput: remote.scanOnLockInput != previous.scanOnLockInput ? remote.scanOnLockInput : local.scanOnLockInput)
                        if merged != remote { try JSONEncoder().encode(merged).write(to: file, options: .atomic) }
                        return merged
                    }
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
