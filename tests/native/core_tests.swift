import CryptoKit
import Darwin
import Foundation

@main struct CoreTests {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var failures = 0
        func check(_ value: Bool, _ name: String) {
            print("\(value ? "PASS" : "FAIL") \(name)")
            if !value { failures += 1 }
        }
        func rejects(_ name: String, _ action: () throws -> Void) {
            do {
                try action()
                check(false, name)
            } catch { check(true, name) }
        }
        let rows: [[Float]] = [[1, 2, 3], [-0.5, 0, 100]]
        let npy = NPY.write(rows)
        check(try NPY.read(npy) == rows, "NPY round trip")
        check(npy.count == 128 + 24, "NumPy v1 64-byte padding")
        func variant(_ major: UInt8, _ header: String) -> Data {
            let start = major == 1 ? 10 : 12
            var h = header
            h += String(repeating: " ", count: (64 - (start + h.utf8.count + 1) % 64) % 64) + "\n"
            let n = h.utf8.count
            var d = Data([147, 78, 85, 77, 80, 89, major, 0, UInt8(n & 255), UInt8((n >> 8) & 255)])
            if major == 2 { d.append(contentsOf: [UInt8((n >> 16) & 255), UInt8((n >> 24) & 255)]) }
            d.append(contentsOf: h.utf8)
            d.append(npy.suffix(24))
            return d
        }
        for major: UInt8 in [1, 2] {
            let d = variant(major, "{\"shape\": (2, 3), \"descr\": \"<f4\", \"fortran_order\": False, }")
            check(try NPY.read(d) == rows, "NumPy v\(major) alternate header")
        }
        rejects("reject Fortran") {
            _ = try NPY.read(variant(1, "{'shape': (2, 3), 'descr': '<f4', 'fortran_order': True, }"))
        }
        rejects("reject dtype") {
            _ = try NPY.read(variant(1, "{'shape': (2, 3), 'descr': '<f8', 'fortran_order': False, }"))
        }
        rejects("reject truncated") { _ = try NPY.read(npy.dropLast()) }
        check(
            abs(Cosine.similarity([1, 2], [1, 2]) - 1) < 1e-6 && Cosine.similarity([0], [0]) == 0
                && Cosine.similarity([1], [-1]) < -0.99, "Cosine")
        let emb = dir.appendingPathComponent("embeddings.npy")
        let seal = dir.appendingPathComponent("seal.plist")
        let bytes = NPY.write([Array(repeating: Float(1), count: 128)])
        try bytes.write(to: emb)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let uid = getuid()
        var policy: [String: Any] = [
            "sha256": digest, "minThreshold": 0.5, "liveness": false, "peerRequired": true,
            "peerKey": Data(repeating: 1, count: 32).base64EncodedString(), "camera": "physical-camera",
        ]
        func save() throws {
            try PropertyListSerialization.data(
                fromPropertyList: [String(uid): policy], format: .xml, options: 0
            ).write(to: seal)
        }
        func fixture(owner: Bool = true, install: Bool = true) -> Seal {
            Seal(embeddings: emb, path: seal, uid: uid, installCheck: { install }, ownerCheck: { _ in owner })
        }
        rejects("missing seal") { _ = try fixture().snapshot() }
        try save()
        let snapshot = try fixture().snapshot()
        check(
            snapshot.threshold == 0.5 && !snapshot.liveness && snapshot.peerRequired
                && snapshot.peerKey?.count == 32 && snapshot.camera == "physical-camera"
                && snapshot.enrolled.count == 1, "sealed snapshot policy")
        rejects("wrong owner") { _ = try fixture(owner: false).snapshot() }
        rejects("unprotected install") { _ = try fixture(install: false).snapshot() }
        policy["sha256"] = "wrong"
        try save()
        rejects("digest mismatch") { _ = try fixture().snapshot() }
        policy["sha256"] = digest
        policy["minThreshold"] = 0.1
        policy.removeValue(forKey: "liveness")
        try save()
        let defaulted = try fixture().snapshot()
        check(defaulted.threshold == 0.36 && defaulted.liveness, "default threshold floor/liveness")
        policy["liveness"] = 1
        try save()
        rejects("invalid policy type") { _ = try fixture().snapshot() }
        policy.removeValue(forKey: "liveness")
        policy.removeValue(forKey: "peerKey")
        try save()
        rejects("required peer without key") { _ = try fixture().snapshot() }
        let link = dir.appendingPathComponent("link.npy")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: emb)
        rejects("no-follow embeddings") {
            _ = try Seal(embeddings: link, path: seal, installCheck: { true }, ownerCheck: { _ in true })
                .snapshot()
        }
        let logPath = dir.appendingPathComponent("daemon.log")
        try Data(repeating: 65, count: 2 * 1024 * 1024 + 1).write(to: logPath)
        let logger = Log(path: logPath)
        logger.write("rotation")
        let logged = try String(contentsOf: logPath)
        check(
            FileManager.default.fileExists(atPath: logPath.path + ".1")
                && logged.contains(" [faceid] rotation\n"), "Log rotation and format")
        DispatchQueue.concurrentPerform(iterations: 100) { logger.write("entry \($0)") }
        check(try String(contentsOf: logPath).split(separator: "\n").count == 101, "Log concurrent writers")
        // The engine is believed only at its installed place, with nothing on the way there writable.
        let place = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("engine-\(UUID().uuidString)")
        let bundle = place.appendingPathComponent("Mugshot.app"), folder = bundle.appendingPathComponent("Contents/Resources/faceid")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let engine = folder.appendingPathComponent("faceid")
        try Data().write(to: engine)
        chmod(engine.path, 0o755)
        func trusted(_ path: String? = nil, owner: uid_t = getuid()) -> Bool {
            EngineLocation.installed(path ?? engine.path, app: bundle.path, owner: owner)
        }
        check(trusted(), "installed engine")
        check(!trusted(owner: 0), "a copy the user owns")
        check(!trusted(place.appendingPathComponent("faceid").path), "an engine elsewhere")
        chmod(folder.path, 0o775)
        check(!trusted(), "a folder others can write")
        chmod(folder.path, 0o755)
        try FileManager.default.moveItem(at: folder, to: place.appendingPathComponent("moved"))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: place.appendingPathComponent("moved"))
        check(!trusted(), "a symbolic link on the way")
        try FileManager.default.removeItem(at: place)
        // Every sealed limit survives the property list, and nonsense is refused whole.
        var sealed = SealLimits()
        (sealed.confirmDialogs, sealed.keychainWait, sealed.adminTurn, sealed.skipKeychain) = (true, 7, true, true)
        check(SealLimits(sealed.dictionary) == sealed, "limits round trip")
        check(SealLimits(["keychainWait": 11]) == nil && SealLimits(["confirmDialogs": 2]) == nil, "limits out of range")
        exit(failures == 0 ? 0 : 1)
    }
}
