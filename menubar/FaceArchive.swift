import Foundation
import CryptoKit
import CommonCrypto

struct FaceSample: Codable, Identifiable, Equatable {
    let id, group: String
    let vector: [Float]
    var face, eyes, aligned, lighting, motion: Data?
    var light: Int?
    mutating func clearImages() {
        face = nil; eyes = nil; aligned = nil; lighting = nil; motion = nil; light = nil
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
    static func key(_ passphrase: String, salt: Data) throws -> SymmetricKey {
        var bytes = [UInt8](repeating: 0, count: 32)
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
        guard password.count >= 12 else { throw CocoaError(.coderInvalidValue) }
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let data = try JSONEncoder().encode(samples)
        let box = try AES.GCM.seal(data, using: key(password, salt: salt))
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        return salt + combined
    }

    static func unseal(_ data: Data, password: String) throws -> [FaceSample] {
        guard data.count >= 44 else { throw CocoaError(.fileReadCorruptFile) }
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(16))
        let raw = try AES.GCM.open(box, using: key(password, salt: data.prefix(16)))
        let samples = try JSONDecoder().decode([FaceSample].self, from: raw)
        guard Set(samples.map(\.id)).count == samples.count,
              samples.allSatisfy({ $0.vector.count == 128 && $0.vector.allSatisfy(\.isFinite) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return samples
    }

    static func access(password: String, publish: [FaceSample]? = nil,
                       expected: [FaceSample]? = nil) throws -> [FaceSample]? {
        let fm = FileManager.default
        let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        guard fm.ubiquityIdentityToken != nil, fm.isUbiquitousItem(at: drive) else { throw CocoaError(.fileNoSuchFile) }
        let folder = drive.appendingPathComponent("Mugshot")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Faces-v1.encrypted")
        var error: NSError?
        var outcome: Result<[FaceSample]?, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { file in
            outcome = Result {
                var current: [FaceSample]?
                if fm.fileExists(atPath: file.path) {
                    let state = try file.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey])
                    guard state.ubiquitousItemHasUnresolvedConflicts != true,
                          (state.fileSize ?? 0) <= 64000000 else { throw CocoaError(.fileReadCorruptFile) }
                    if let status = state.ubiquitousItemDownloadingStatus, status != .current {
                        try fm.startDownloadingUbiquitousItem(at: file)
                        throw CocoaError(.fileReadUnknown)
                    }
                    current = try unseal(Data(contentsOf: file), password: password)
                }
                if let publish {
                    guard current == expected else { throw CocoaError(.fileWriteFileExists) }
                    let sealed = try seal(publish, password: password)
                    guard sealed.count <= 64000000 else { throw CocoaError(.fileWriteOutOfSpace) }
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
