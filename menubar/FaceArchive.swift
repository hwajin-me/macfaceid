import Foundation
import Darwin
import CryptoKit
import CommonCrypto

struct FaceSample: Codable, Identifiable, Equatable {
    let id, group: String
    let vector: [Float]
    var face, eyes, aligned, lighting, motion: Data?
    var light, sector, sceneLight: Int?
    var directionLabel: String {
        guard let sector, (0...8).contains(sector) else { return "—" }
        return ["↑", "↗", "→", "↘", "↓", "↙", "←", "↖", "Center"][sector]
    }
    mutating func clearImages() {
        face = nil; eyes = nil; aligned = nil; lighting = nil; motion = nil; light = nil; sector = nil; sceneLight = nil
    }
}

struct FaceArchive: Codable {
    let revision: String
    var samples: [FaceSample]

    static func local(replacing archive: Self? = nil) throws -> Self {
        let sub = ["library"] + (archive == nil ? [] : ["replace"])
        let (exe, args) = Run.faceidCmd(sub)
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: exe)
        task.arguments = args
        if !Paths.bundled { task.currentDirectoryURL = URL(fileURLWithPath: Paths.root) }
        task.environment = ProcessInfo.processInfo.environment.merging(Paths.childEnv) { _, n in n }
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        let request = try archive.map { try JSONEncoder().encode($0) }
        try task.run()
        if let request { try input.fileHandleForWriting.write(contentsOf: request) }
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

// A user-entered sync passphrase never leaves the app or enters UserDefaults.
enum FaceCloud {
    // A background update can only replace an existing, unchanged device/profile slot.
    static func replacing<Copy: Identifiable>(_ copies: [Copy], with copy: Copy,
        expectedDate: Date, saved: KeyPath<Copy, Date>) throws -> [Copy] {
        guard Set(copies.map(\.id)).count == copies.count,
              let index = copies.firstIndex(where: { $0.id == copy.id }),
              copies[index][keyPath: saved] == expectedDate else {
            throw CocoaError(.fileWriteFileExists)
        }
        var updated = copies
        updated[index] = copy
        return updated
    }

    static func key(_ passphrase: String, salt: Data) throws -> SymmetricKey {
        var bytes = [UInt8](repeating: 0, count: 32)
        defer { bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let result = passphrase.withCString { password in
            salt.withUnsafeBytes { buffer in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, passphrase.utf8.count,
                                     buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600000, &bytes, 32)
            }
        }
        guard result == kCCSuccess else { throw CocoaError(.coderInvalidValue) }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ samples: [FaceSample], password: String) throws -> Data {
        try encrypt(samples, password: password)
    }

    static func encrypt<Value: Encodable>(_ samples: Value, password: String, profile: Bool = false) throws -> Data {
        guard password.count >= 12 else { throw CocoaError(.coderInvalidValue) }
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let data = try JSONEncoder().encode(samples)
        let box = try AES.GCM.seal(data, using: key(password, salt: salt), authenticating: Data((profile ? "Mugshot-Profiles-v1" : "").utf8))
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        return salt + combined
    }

    static func unseal(_ data: Data, password: String) throws -> [FaceSample] {
        let samples: [FaceSample] = try decrypt(data, password: password)
        try validate(samples)
        return samples
    }

    static func decrypt<Value: Decodable>(_ data: Data, password: String, profile: Bool = false) throws -> Value {
        guard data.count >= 44 else { throw CocoaError(.fileReadCorruptFile) }
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(16))
        let raw = try AES.GCM.open(box, using: key(password, salt: data.prefix(16)), authenticating: Data((profile ? "Mugshot-Profiles-v1" : "").utf8))
        return try JSONDecoder().decode(Value.self, from: raw)
    }

    static func validate(_ samples: [FaceSample]) throws {
        guard Set(samples.map(\.id)).count == samples.count,
              samples.allSatisfy({
                  !$0.id.isEmpty && $0.vector.count == 128 && $0.vector.allSatisfy(\.isFinite)
                      && $0.vector.contains(where: { $0 != 0 })
              }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private static func boundedRead(_ url: URL, range: ClosedRange<Int>) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= Int64(range.lowerBound), info.st_size <= Int64(range.upperBound) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let chunk = min(buffer.count, range.upperBound + 1 - data.count)
            let n = Darwin.read(fd, &buffer, chunk)
            if n < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadCorruptFile)
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
            if data.count > range.upperBound { throw CocoaError(.fileReadCorruptFile) }
        }
        guard range.contains(data.count) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    static func access(password: String, publish: [FaceSample]? = nil,
                       expected: [FaceSample]? = nil) throws -> [FaceSample]? {
        try exchange(profile: false, password: password, publish: publish, expected: expected, validate: validate)
    }

    static func profileStamp() -> Date? {
        let fm = FileManager.default
        guard fm.ubiquityIdentityToken != nil else { return nil }
        let file = fm.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Mobile Documents/com~apple~CloudDocs/Mugshot/Profiles-v1.encrypted")
        guard let state = try? file.resourceValues(forKeys: [.contentModificationDateKey,
            .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey]),
              state.ubiquitousItemDownloadingStatus == .current,
              state.ubiquitousItemHasUnresolvedConflicts == false else { return nil }
        return state.contentModificationDate
    }

    static func exchange<Value: Codable & Equatable>(profile: Bool, password: String,
        publish: Value?, expected: Value?, validate: (Value) throws -> Void) throws -> Value? {
        guard password.count >= 12 else { throw CocoaError(.coderInvalidValue) }
        try Task.checkCancellation()
        if let publish { try validate(publish) }
        let fm = FileManager.default
        let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        guard fm.ubiquityIdentityToken != nil, fm.isUbiquitousItem(at: drive) else { throw CocoaError(.fileNoSuchFile) }
        let folder = drive.appendingPathComponent("Mugshot")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]).isDirectory == true,
              try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        let url = folder.appendingPathComponent(profile ? "Profiles-v1.encrypted" : "Faces-v1.encrypted")
        var error: NSError?
        var outcome: Result<Value?, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { file in
            outcome = Result {
                var current: Value?
                let items = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                if items.contains(where: { $0.lastPathComponent == "." + url.lastPathComponent + ".icloud" }) {
                    try fm.startDownloadingUbiquitousItem(at: url)
                    throw CocoaError(.fileReadUnknown)
                }
                if items.contains(where: { $0.lastPathComponent == url.lastPathComponent }) {
                    let state = try file.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey,
                        .ubiquitousItemDownloadingStatusKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard state.isRegularFile == true, state.isSymbolicLink == false,
                          state.ubiquitousItemHasUnresolvedConflicts == false,
                          let size = state.fileSize, (44...64000000).contains(size) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if state.ubiquitousItemDownloadingStatus != .current {
                        try fm.startDownloadingUbiquitousItem(at: file)
                        throw CocoaError(.fileReadUnknown)
                    }
                    let decoded: Value = try decrypt(boundedRead(file, range: 44...64_000_000), password: password, profile: profile)
                    try validate(decoded)
                    current = decoded
                }
                if let publish {
                    guard current == expected else { throw CocoaError(.fileWriteFileExists) }
                    let sealed = try encrypt(publish, password: password, profile: profile)
                    guard sealed.count <= 64000000 else { throw CocoaError(.fileWriteOutOfSpace) }
                    try Task.checkCancellation()
                    try sealed.write(to: file, options: .atomic)
                    return publish
                }
                return current
            }
        }
        if let error { throw error }
        guard let outcome else { throw CocoaError(.fileReadUnknown) }
        return try outcome.get()
    }
}
