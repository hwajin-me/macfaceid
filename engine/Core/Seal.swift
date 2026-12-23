import CoreFoundation
import CryptoKit
import Darwin
import Foundation

struct SealSnapshot {
    let threshold: Float
    let enrolled: [[Float]]
    let liveness: Bool
    let peerRequired: Bool
    let peerKey: Data?
    let camera: String?
    var backupCamera: String? = nil
    var limits = SealLimits()
}
struct Seal {
    static let defaultPath = URL(
        fileURLWithPath: "/Library/Application Support/Mugshot/enrollment-seal.plist")
    let embeddings: URL
    let path: URL
    let uid: uid_t
    let installCheck: () -> Bool
    let ownerCheck: (stat) -> Bool
    init(
        embeddings: URL = Config.embeddingsPath, path: URL = Seal.defaultPath, uid: uid_t = getuid(),
        installCheck: @escaping () -> Bool = { Config.paths.isProtectedInstall() },
        ownerCheck: @escaping (stat) -> Bool = { $0.st_uid == 0 && $0.st_mode & 0o022 == 0 }
    ) {
        self.embeddings = embeddings
        self.path = path
        self.uid = uid
        self.installCheck = installCheck
        self.ownerCheck = ownerCheck
    }
    private func read(_ url: URL, cap: Int, root: Bool) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CoreError.invalid("unsealed") }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size >= 0, s.st_size <= cap,
            !root || ownerCheck(s)
        else { throw CoreError.invalid("unsealed") }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, min(buf.count, cap + 1 - data.count))
            if n < 0 {
                if errno == EINTR { continue }
                throw CoreError.invalid("unsealed")
            }
            if n == 0 { break }
            data.append(contentsOf: buf.prefix(n))
            if data.count > cap { throw CoreError.invalid("unsealed") }
        }
        return data
    }
    func snapshot(required: Bool = true) throws -> SealSnapshot {
        do {
            let legacy =
                !required && !FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path)
            if required && !installCheck() { throw CoreError.invalid("untrusted-install") }
            let bytes: Data
            do { bytes = try read(embeddings, cap: 8 * 1024 * 1024, root: false) } catch {
                if legacy && !FileManager.default.fileExists(atPath: embeddings.path) {
                    return SealSnapshot(
                        threshold: Config.cosineThreshold, enrolled: [], liveness: true, peerRequired: false,
                        peerKey: nil, camera: nil)
                }
                throw error
            }
            var minimum = required ? Config.defaultCosineThreshold : Config.cosineThreshold
            var live = true
            var peer = false
            var key: Data?
            var camera: String?
            var backupCamera: String?
            var limits = SealLimits()
            if !legacy {
                guard installCheck() else { throw CoreError.invalid("untrusted-install") }
                let plist = try PropertyListSerialization.propertyList(
                    from: read(path, cap: 1024 * 1024, root: true), format: nil)
                guard let entries = plist as? [String: Any], let e = entries[String(uid)] as? [String: Any],
                    let digest = e["sha256"] as? String,
                    digest == SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined(),
                    let threshold = e["minThreshold"] as? NSNumber,
                    CFGetTypeID(threshold) != CFBooleanGetTypeID(), threshold.doubleValue.isFinite
                else { throw CoreError.invalid("unsealed") }
                minimum = max(minimum, threshold.floatValue)
                func policy(_ name: String, _ fallback: Bool) throws -> Bool {
                    guard let value = e[name] else { return fallback }
                    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                        throw CoreError.invalid("unsealed")
                    }
                    return n.boolValue
                }
                live = try policy("liveness", true)
                peer = try policy("peerRequired", false)
                if let value = e["peerKey"] {
                    guard let text = value as? String, let decoded = Data(base64Encoded: text),
                        decoded.count == 32
                    else { throw CoreError.invalid("unsealed") }
                    key = decoded
                }
                if let value = e["backupCamera"] {
                    guard let id = value as? String, !id.isEmpty, id.utf8.count <= 512,
                          !id.contains(where: \.isNewline) else { throw CoreError.invalid("backup camera") }
                    backupCamera = id
                }
                if let value = e["camera"] {
                    guard let text = value as? String, !text.isEmpty else {
                        throw CoreError.invalid("unsealed")
                    }
                    camera = text
                }
                guard let sealed = SealLimits(e[SealLimits.key]) else { throw CoreError.invalid("unsealed") }
                limits = sealed
                if peer && key == nil { throw CoreError.invalid("unsealed") }
            }
            let rows = try NPY.read(bytes)
            guard !rows.isEmpty, rows.allSatisfy({ $0.count == 128 && $0.allSatisfy(\.isFinite) }) else {
                throw CoreError.invalid("unsealed")
            }
            return SealSnapshot(
                threshold: minimum, enrolled: rows, liveness: live, peerRequired: peer, peerKey: key,
                camera: camera, backupCamera: backupCamera, limits: limits)
        } catch { throw CoreError.invalid("unsealed") }
    }
}
