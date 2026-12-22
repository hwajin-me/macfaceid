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
    private var generation = 0
    var applied: (() -> Void)?

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 2
    }

    private var snapshot: PortablePreferences {
        let s = Settings.shared
        return PortablePreferences(hud: s.hud, modal: s.modal, scanOnHover: s.scanOnHover,
                                   scanOnLockInput: s.scanOnLockInput)
    }

    private func poll() {
        guard enabled, !busy else { return }
        busy = true
        let local = snapshot, baseline = previous, generation = self.generation
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                let fm = FileManager.default
                let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
                guard fm.ubiquityIdentityToken != nil, fm.isUbiquitousItem(at: drive) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let folder = drive.appendingPathComponent("Mugshot")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("Preferences-v1.json")
                return try Self.reconcile(url: url, local: local, previous: baseline)
            }
            DispatchQueue.main.async {
                self.busy = false
                guard self.enabled, self.generation == generation, self.snapshot == local else { return }
                switch result {
                case .success(let preferences):
                    self.previous = preferences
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
