import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// One row of the engine's history.json (engine/Logic/ScanHistory.swift).
struct AuthScan: Codable, Equatable {
    var id: String?
    let date: Double
    let kind, outcome: String
    let seconds: Double
    var diagnostic: String?
    var score: Double?
    var turn, shape: Bool?
}

/// What one Mac shares: its own scans, for as long as it keeps them itself.
struct HistoryIndex: Codable, Equatable {
    var name: String
    var days: Int
    var scans: [AuthScan]
    /// Only ever goes up: an older copy put back in iCloud is not taken for the current one.
    var sequence = 0
}

/// Scans and pictures of this Mac, as the engine keeps them.
enum LocalHistory {
    static let limit = 5000
    /// The engine takes out expired scans once an hour, and only while it runs: not shown or shared until then.
    static func scans(in folder: URL, days: Int, now: Date = Date()) -> [AuthScan] {
        guard let data = try? FaceCloud.boundedRead(folder.appendingPathComponent("history.json"), range: 2...2_097_152) else { return [] }
        let from = now.timeIntervalSince1970 - Double(days) * 86400
        return ((try? JSONDecoder().decode([AuthScan].self, from: data)) ?? []).suffix(limit).filter { $0.date >= from }
    }
    /// Scan id to picture. Names: engine/Logic/PhotoLog.swift.
    static func photos(in folder: URL) -> [String: URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("photos"), includingPropertiesForKeys: nil)) ?? []
        return Dictionary(files.compactMap { url in
            let parts = url.lastPathComponent.split(separator: ".")
            guard parts.count == 2, ["heic", "jpg", "webp"].contains(String(parts[1])), let dash = parts[0].firstIndex(of: "-"),
                  let id = UUID(uuidString: String(parts[0][parts[0].index(after: dash)...])) else { return nil }
            return (id.uuidString, url)
        }, uniquingKeysWith: { a, _ in a })
    }
}

enum HistorySource: Hashable {
    case all, local, remote(UUID)

    func includes(_ mac: UUID?) -> Bool {
        switch self {
        case .all: return true
        case .local: return mac == nil
        case .remote(let id): return mac == id
        }
    }

    func available(in copies: [UUID: HistoryCloud.Copy]) -> Self {
        guard case .remote(let id) = self else { return self }
        guard case .ready? = copies[id] else { return .all }
        return self
    }
}

/// The encrypted copies in iCloud Drive. Each Mac writes only its own folder, so two Macs never
/// write the same file and there is nothing to merge.
enum HistoryCloud {
    static let photoLimit = 8 * 1024 * 1024, indexLimit = 4_194_304
    /// Every folder costs a slow key: anything that writes to iCloud Drive could add thousands.
    static let macLimit = 16
    /// Not secret, only different for every Mac: any Mac with the passphrase can make its key.
    static func key(_ passphrase: String, mac: UUID) throws -> SymmetricKey {
        guard passphrase.count >= 12 else { throw CocoaError(.coderInvalidValue) }
        return try FaceCloud.key(passphrase, salt: Data(SHA256.hash(data: Data(("Mugshot-History-v1" + mac.uuidString).utf8)).prefix(16)))
    }
    private static func context(_ mac: UUID, _ item: String) -> Data { Data("Mugshot-History-v1|\(mac.uuidString)|\(item)".utf8) }
    private static func seal(_ data: Data, _ key: SymmetricKey, _ mac: UUID, _ item: String) throws -> Data {
        guard let box = try AES.GCM.seal(data, using: key, authenticating: context(mac, item)).combined else { throw CocoaError(.coderInvalidValue) }
        return box
    }
    private static func open(_ data: Data, _ key: SymmetricKey, _ mac: UUID, _ item: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: context(mac, item))
    }
    /// A folder and not a link: iCloud Drive is shared with other programs.
    private static func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
    /// Names in a folder, also of files iCloud has not downloaded (`.name.icloud`).
    private static func names(_ folder: URL) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map {
            $0.hasPrefix(".") && $0.hasSuffix(".icloud") ? String($0.dropFirst().dropLast(7)) : $0
        })
    }
    private static func photoID(_ name: String) -> String? {
        guard name.hasSuffix(".photo") else { return nil }
        return UUID(uuidString: String(name.dropLast(6)))?.uuidString
    }

    /// False when the index in iCloud is not the one this Mac wrote last. Not there: `publish` sees to it.
    static func intact(root: URL, mac: UUID, digest: Data?) -> Bool {
        let file = root.appendingPathComponent(mac.uuidString).appendingPathComponent("index.encrypted")
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return true }
        guard let data = try? FaceCloud.boundedRead(file, range: 28...indexLimit) else { return false }
        return Data(SHA256.hash(data: data)) == digest
    }

    /// Brings this Mac's folder up to date. `more` when pictures are left for the next pass, `digest`
    /// of the index when it was written.
    static func publish(_ index: HistoryIndex, photos: [String: URL], root: URL, mac: UUID, key: SymmetricKey,
                        writeIndex: Bool, batch: Int = 40,
                        nextSequence: (() -> Int)? = nil) throws -> (more: Bool, digest: Data?) {
        let fm = FileManager.default, folder = root.appendingPathComponent(mac.uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard isFolder(root), isFolder(folder) else { throw CocoaError(.fileWriteNoPermission) }
        let there = names(folder)
        var digest: Data?
        if writeIndex || !there.contains("index.encrypted") {
            var stamped = index
            if let nextSequence { stamped.sequence = nextSequence() }
            let sealed = try seal(JSONEncoder().encode(stamped), key, mac, "index")
            try sealed.write(to: folder.appendingPathComponent("index.encrypted"), options: .atomic)
            digest = Data(SHA256.hash(data: sealed))
        }
        let wanted = Set(index.scans.compactMap(\.id)).intersection(photos.keys)
        for name in there {
            guard let id = photoID(name), !wanted.contains(id) else { continue }
            // One that stays is an error, not "up to date": sharing pictures was turned off, or this one deleted.
            for file in [name, "." + name + ".icloud"] {
                do { try fm.removeItem(at: folder.appendingPathComponent(file)) } catch CocoaError.fileNoSuchFile {}
            }
        }
        let missing = wanted.filter { !there.contains($0 + ".photo") }.sorted()
        var written = 0
        for id in missing {
            if written == batch { return (true, digest) }
            // Gone meanwhile (expired, cleared): the next pass sees it.
            guard let url = photos[id], let data = try? FaceCloud.boundedRead(url, range: 1...photoLimit) else { continue }
            try seal(data, key, mac, id).write(to: folder.appendingPathComponent(id + ".photo"), options: .atomic)
            written += 1
        }
        return (false, digest)
    }

    enum Copy: Equatable { case ready(HistoryIndex), downloading, locked, outdated }
    /// The other Macs' folders. Expired scans are left out even if their Mac was never on again.
    /// `seen`: the highest sequence read from each Mac so far; those Macs come first.
    static func others(root: URL, mac: UUID, now: Date = Date(), seen: [UUID: Int] = [:], active: () -> Bool = { true },
                       key: (UUID) throws -> SymmetricKey) -> [UUID: Copy] {
        guard isFolder(root) else { return [:] }
        var result = [UUID: Copy]()
        let macs = names(root).compactMap { name -> UUID? in
            guard let other = UUID(uuidString: name), other.uuidString == name, other != mac else { return nil }
            return isFolder(root.appendingPathComponent(name)) ? other : nil
        }.sorted { (seen[$0] == nil ? 1 : 0, $0.uuidString) < (seen[$1] == nil ? 1 : 0, $1.uuidString) }
        for other in macs.prefix(macLimit) {
            guard active() else { break }
            let folder = root.appendingPathComponent(other.uuidString)
            let file = folder.appendingPathComponent("index.encrypted")
            guard let data = try? FaceCloud.boundedRead(file, range: 28...indexLimit) else {
                if names(folder).contains("index.encrypted") {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: file)
                    result[other] = .downloading
                }
                continue
            }
            guard let key = try? key(other), let raw = try? open(data, key, other, "index"),
                  var index = try? JSONDecoder().decode(HistoryIndex.self, from: raw) else { result[other] = .locked; continue }
            if index.sequence < seen[other] ?? 0 { result[other] = .outdated; continue }
            index.name = String(index.name.prefix(80))
            let from = now.timeIntervalSince1970 - Double(min(max(index.days, 1), 90)) * 86400
            index.scans = index.scans.suffix(LocalHistory.limit).filter { $0.date >= from }
            result[other] = .ready(index)
        }
        return result
    }
    static func photo(_ id: String, root: URL, mac: UUID, key: SymmetricKey) -> Data? {
        guard let id = UUID(uuidString: id)?.uuidString else { return nil }
        let file = root.appendingPathComponent(mac.uuidString).appendingPathComponent(id + ".photo")
        guard isFolder(file.deletingLastPathComponent()) else { return nil }
        guard let data = try? FaceCloud.boundedRead(file, range: 28...(photoLimit + 64)) else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            return nil
        }
        return try? open(data, key, mac, id)
    }
    static func remove(root: URL, mac: UUID) throws {
        let folder = root.appendingPathComponent(mac.uuidString)
        guard isFolder(root), isFolder(folder) else { return }
        try FileManager.default.removeItem(at: folder)
    }
}

/// The passphrase, on this Mac only: never in iCloud or the preferences.
enum HistoryPassphrase {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "us.myong.mugshot.history-sync",
         kSecAttrAccount as String: NSUserName()]
    }
    private static var protected: [String: Any] { query.merging([kSecUseDataProtectionKeychain as String: true]) { $1 } }
    static func save(_ passphrase: String) -> Bool {
        delete()
        var item = protected
        item[kSecValueData as String] = Data(passphrase.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecMissingEntitlement {   // development builds
            item = query
            item[kSecValueData as String] = Data(passphrase.utf8)
            status = SecItemAdd(item as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
    static func load() -> String? {
        for base in [protected, query] {
            var item = base, result: CFTypeRef?
            let quiet = LAContext()
            quiet.interactionNotAllowed = true
            item[kSecReturnData as String] = true
            item[kSecUseAuthenticationContext as String] = quiet
            if SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }
    /// True when none is left.
    @discardableResult static func delete() -> Bool {
        let results = [protected, query].map { SecItemDelete($0 as CFDictionary) }
        return results.allSatisfy { [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains($0) }
    }
}

final class HistorySync: ObservableObject {
    static let shared = HistorySync()
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "history.iCloud")
    @Published var photos = UserDefaults.standard.bool(forKey: "history.iCloud.photos") {
        didSet { UserDefaults.standard.set(photos, forKey: "history.iCloud.photos"); poll() }
    }
    @Published private(set) var status = ""
    /// Everything that touches the files or the keys. In order, so turning off comes after a running pass.
    private let queue = DispatchQueue(label: "us.myong.mugshot.history-sync", qos: .utility)
    private var timer: Timer?
    // On `queue`.
    private var keys: [UUID: SymmetricKey] = [:]
    private var published: HistoryIndex?
    private var digest: Data?

    private static var active: Bool { UserDefaults.standard.bool(forKey: "history.iCloud") }
    /// This Mac's copies in iCloud have to go: sharing was turned off, or the passphrase is another
    /// one. Stays set until they are gone, also when iCloud Drive could not be reached.
    private static var stale: Bool {
        get { UserDefaults.standard.bool(forKey: "history.iCloud.stale") }
        set { UserDefaults.standard.set(newValue, forKey: "history.iCloud.stale") }
    }
    private static var seen: [UUID: Int] {
        get {
            let stored = UserDefaults.standard.dictionary(forKey: "history.iCloud.seen") as? [String: Int] ?? [:]
            return Dictionary(stored.compactMap { id, value in UUID(uuidString: id).map { ($0, value) } }, uniquingKeysWith: max)
        }
        set { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.uuidString, $0.value) }), forKey: "history.iCloud.seen") }
    }
    /// Goes up over a new installation too, which starts from the clock.
    private static func nextSequence() -> Int {
        let next = max(UserDefaults.standard.integer(forKey: "history.iCloud.sequence") + 1, Int(Date().timeIntervalSince1970))
        UserDefaults.standard.set(next, forKey: "history.iCloud.sequence")
        return next
    }

    private var mac: UUID { RecognitionEnvironment.shared.macID }
    private static var local: URL { URL(fileURLWithPath: Paths.supportDir) }
    private static func root() throws -> URL {
        let fm = FileManager.default
        let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        guard fm.ubiquityIdentityToken != nil, fm.isUbiquitousItem(at: drive) else { throw CocoaError(.fileNoSuchFile) }
        return drive.appendingPathComponent("Mugshot/History")
    }
    private func key(_ mac: UUID) throws -> SymmetricKey {
        if let key = keys[mac] { return key }
        guard let passphrase = HistoryPassphrase.load() else { throw CocoaError(.userCancelled) }
        let key = try HistoryCloud.key(passphrase, mac: mac)
        keys[mac] = key
        return key
    }

    func start() {
        guard timer == nil else { return }
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 20
    }

    /// On `queue`.
    private func removeStale(_ mac: UUID) throws {
        guard Self.stale else { return }
        try HistoryCloud.remove(root: Self.root(), mac: mac)
        Self.stale = false
        published = nil
    }

    /// A new passphrase makes what this Mac shared so far unreadable: it is written again. The
    /// keychain is only touched on `queue`, so turning off just before cannot delete the new one.
    func enable(_ passphrase: String, _ done: @escaping (Bool) -> Void) {
        queue.async {
            let saved = passphrase.count >= 12 && HistoryPassphrase.save(passphrase)
            if saved {
                self.keys = [:]
                Self.stale = true
                UserDefaults.standard.set(true, forKey: "history.iCloud")
            }
            DispatchQueue.main.async {
                if saved {
                    self.enabled = true
                    self.poll()
                }
                done(saved)
            }
        }
    }
    /// Takes this Mac's copies out of iCloud too.
    func disable() {
        UserDefaults.standard.set(false, forKey: "history.iCloud")
        enabled = false
        status = ""
        queue.async { Self.stale = true }
        clean()
    }
    /// After turning off; again every minute until the copies are gone.
    private func clean() {
        let mac = mac
        queue.async {
            guard !Self.active, Self.stale else { return }
            self.keys = [:]
            HistoryPassphrase.delete()
            let left = (try? self.removeStale(mac)) == nil
            DispatchQueue.main.async { if !self.enabled { self.status = left ? L("history.sync.left") : "" } }
        }
    }

    /// Uninstalling: before the process ends. The passphrase always goes, the copies with the data.
    /// `copies`: some may be left because iCloud Drive could not be reached. `passphrase`: it is gone.
    func uninstall(deleteData: Bool) -> (copies: Bool, passphrase: Bool) {
        let mac = mac, shared = enabled || Self.stale
        UserDefaults.standard.set(false, forKey: "history.iCloud")   // ends a running pass
        enabled = false
        timer?.invalidate()
        timer = nil
        let passphrase = HistoryPassphrase.delete()
        guard deleteData else { return (false, passphrase) }
        // A file provider that does not answer must not hold the whole removal.
        let done = DispatchSemaphore(value: 0)
        var removed = false
        queue.async {
            self.keys = [:]
            removed = (try? HistoryCloud.remove(root: Self.root(), mac: mac)) != nil
            done.signal()
        }
        let answered = done.wait(timeout: .now() + 10) == .success
        return (shared && !(answered && removed), passphrase)
    }

    func poll() {
        guard enabled else { return clean() }
        let mac = mac, photos = photos, days = Settings.shared.historyDays
        queue.async {
            // Turned off while this waited.
            guard Self.active else { return }
            let result = Result { () -> Bool in
                try self.removeStale(mac)
                let root = try Self.root(), key = try self.key(mac)
                let index = HistoryIndex(name: Host.current().localizedName ?? "Mac", days: days,
                                         scans: LocalHistory.scans(in: Self.local, days: days))
                let pass = try HistoryCloud.publish(
                    index, photos: photos ? LocalHistory.photos(in: Self.local) : [:], root: root, mac: mac, key: key,
                    writeIndex: index != self.published || !HistoryCloud.intact(root: root, mac: mac, digest: self.digest),
                    nextSequence: Self.nextSequence)
                self.published = index
                if let digest = pass.digest { self.digest = digest }
                return pass.more
            }
            DispatchQueue.main.async {
                guard self.enabled else { return }
                switch result {
                case .success(let more):
                    self.status = String(format: L("sync.active"), "Mugshot/History")
                    if more { self.poll() }
                case .failure(let error): self.status = String(format: L("sync.paused"), error.localizedDescription)
                }
            }
        }
    }

    func others(_ done: @escaping ([UUID: HistoryCloud.Copy]) -> Void) {
        guard enabled else { return done([:]) }
        let mac = mac
        queue.async {
            let previous = Self.seen
            let copies = (try? Self.root()).map {
                HistoryCloud.others(root: $0, mac: mac, seen: previous, active: { Self.active }, key: self.key)
            } ?? [:]
            self.keys = self.keys.filter { $0.key == mac || copies[$0.key] != nil }
            var seen = previous
            for case (let other, .ready(let index)) in copies where index.sequence > (seen[other] ?? 0) {
                seen[other] = index.sequence
            }
            if seen != previous { Self.seen = seen }
            DispatchQueue.main.async { done(copies) }
        }
    }
    func photo(_ id: String, of other: UUID, _ done: @escaping (Data?) -> Void) {
        queue.async {
            let data = (try? Self.root()).flatMap { root in (try? self.key(other)).flatMap { HistoryCloud.photo(id, root: root, mac: other, key: $0) } }
            DispatchQueue.main.async { done(data) }
        }
    }
    /// A Mac that is gone leaves its records behind.
    func forget(_ other: UUID, _ done: @escaping () -> Void) {
        queue.async {
            if let root = try? Self.root() { try? HistoryCloud.remove(root: root, mac: other) }
            self.keys[other] = nil
            Self.seen[other] = nil
            DispatchQueue.main.async(execute: done)
        }
    }
}
