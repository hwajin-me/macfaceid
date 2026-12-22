import CoreGraphics
import CryptoKit
import Darwin
import Foundation

@main struct LogicTests {
    static func main() throws {
        var failures = 0
        func check(_ condition: Bool, _ name: String) {
            print("\(condition ? "PASS" : "FAIL") \(name)")
            if !condition { failures += 1 }
        }
        // Even a correctly signed pairing proof must never authorize the daemon.
        let requester = Curve25519.Signing.PrivateKey(), approver = Curve25519.Signing.PrivateKey()
        let nonce = Data(repeating: 1, count: 32), salt = Data(repeating: 2, count: 32)
        var expiry = UInt64(Date().timeIntervalSince1970 + 30).bigEndian
        let body = Data(SHA256.hash(data: nonce + salt)) + approver.publicKey.rawRepresentation
            + requester.publicKey.rawRepresentation + Data([4])
            + withUnsafeBytes(of: &expiry) { Data($0) } + Data(repeating: 0, count: 64)
        let packet = body + (try requester.signature(for: Data("Mugshot.request.v2".utf8) + body))
        let signature = try approver.signature(for: Data("Mugshot.approve.v2".utf8) + packet)
        check(!PeerGate().validate(nonce: nonce, salt: salt, packet: packet, signature: signature,
                                  key: approver.publicKey.rawRepresentation, purpose: 4), "pair cannot authenticate")
        let original = LogicStorage.directory
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "mugshot-logic-" + UUID().uuidString)
        LogicStorage.directory = temp
        defer {
            LogicStorage.directory = original
            try? FileManager.default.removeItem(at: temp)
        }
        // NumPy float32 C order: 1=0000803f,-2=000000c0,0=00000000,.5=0000003f.
        let fixed: [[Float]] = [[1, -2], [0, 0.5]]
        check(
            Robustness.identity(fixed) == "618364b33efba10aa8158c9b2bd86558d0392ae9fe6526b5eb0e5a74629447b2",
            "float32 C-order SHA256 fixture")
        check(
            [59, 60, 180, 181].map { Robustness.lightingBucket(Float($0)) } == [
                "dark", "normal", "normal", "bright",
            ], "lighting bucket boundaries")
        let vector: [Float] = [Float](repeating: 1, count: 128)
        for _ in 0..<8 { Robustness.learn(vector, enrolled: [vector], bucket: "normal") }
        let adaptive =
            try JSONSerialization.jsonObject(with: Data(contentsOf: LogicStorage.path("adaptive.json")))
            as! [String: Any]
        check((adaptive["templates"] as? [Any])?.count == 1, "adaptive duplicate frames do not crowd store")
        check(
            Robustness.match(vector, enrolled: [vector], bucket: "normal", adaptive: false)
                == Cosine.best(vector, [vector]), "adaptive disabled score")
        do {
            func unit(_ i: Int, _ w: Float = 1) -> [Float] { var v = [Float](repeating: 0.05, count: 128); v[i] = w; return v }
            let close = [unit(0), unit(0, 0.9), unit(1, 0.2).enumerated().map { $0.offset == 0 ? 0.95 : $0.element }]
            check(Robustness.corroborated(unit(0), enrolled: close) == Cosine.best(unit(0), close), "consistent templates keep their score")
            let outlier = [unit(0), unit(0, 0.9), unit(0, 1.1), unit(50)]
            check(Robustness.corroborated(unit(50), enrolled: outlier) < Cosine.best(unit(50), outlier) - 0.2,
                  "a lone outlier template cannot carry a match")
        }
        var f: [Float] = [60, 40, 180, 200, 105, 100, 195, 100, 150, 145, 120, 190, 180, 190, 0.97]
        func face(_ values: [Float]) -> FaceRow { FaceRow(values: values) }
        var pixels = [UInt8](repeating: 0, count: 320 * 280 * 3)
        for y in 0..<280 {
            for x in 0..<320 {
                let value: UInt8 = ((x + y) % 2 == 0) ? 75 : 170
                for c in 0..<3 { pixels[(y * 320 + x) * 3 + c] = value }
            }
        }
        let img = BGRImage(width: 320, height: 280, pixels: pixels)
        let a = Parallax.sample(img, face(f))!
        for i in stride(from: 4, to: 14, by: 2) { f[i] += 14 }
        check(Parallax.turn(a, Parallax.sample(img, face(f))!) == 0, "planar translation rejected")
        f[8] += 10
        check(Parallax.turn(a, Parallax.sample(img, face(f))!) == 1, "relative nose shift detected")
        var b = Parallax.sample(img, face(f))!
        b.brightness += 40
        check(Parallax.turn(a, b) == 0, "illumination change rejected")
        let flat = BGRImage(width: 320, height: 280, pixels: [UInt8](repeating: 120, count: 320 * 280 * 3))
        check(Parallax.sample(flat, face(f)) == nil, "flat illumination rejected")
        check(Robustness.occlusionReason(face(f)) == nil, "normal mouth landmarks")
        f[12] = f[10]
        f[13] = f[11]
        check(Robustness.occlusionReason(face(f)) != nil, "collapsed mouth rejected")
        let row: [String: Any] = [
            "id": "sample-1", "group": "group-1", "vector": vector, "face": "AA==", "light": 123,
        ]
        try LogicStorage.locked("library.lock") { try Library.write([row]) }
        let read = try Library.read()
        check(
            read.count == 1 && read[0]["id"] as? String == "sample-1"
                && (read[0]["vector"] as? [Float]) == vector, "library metadata/vector round trip")
        check(
            !FileManager.default.fileExists(atPath: LogicStorage.path("adaptive.json").path),
            "mutation clears adaptive state")
        let npy = try Data(contentsOf: LogicStorage.path("embeddings.npy"))
        check(try NPY.read(npy) == [vector], "NPY enrollment compatibility")
        let meta =
            try JSONSerialization.jsonObject(with: Data(contentsOf: LogicStorage.path("samples.json")))
            as! [[String: Any]]
        check(
            meta[0]["hash"] as? String == Library.key(vector) && meta[0]["vector"] == nil,
            "metadata hash and omitted vector")
        check(
            try Library.canonicalJSON(["b": 1, "a": "é"]) == "{\"a\": \"\\u00e9\", \"b\": 1}",
            "canonical sorted JSON formatting")
        let jpeg = EnrollCommand.preview(img)!
        let event: [String: Any] = [
            "event": "frame", "jpeg": jpeg, "hint": "move", "passIndex": 1,
            "coverage": [Double](repeating: 0, count: 8), "sector": NSNull(), "headX": 0.0, "headY": 0.0,
        ]
        let encoded = try EnrollCommand.eventData(event)
        let parsed = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        check(
            encoded.last == 10 && parsed["jpeg"] as? String == jpeg
                && (parsed["coverage"] as? [Double])?.count == 8, "frame event JSON shape and JPEG")
        let decoded = try Library.decode(jpeg)
        check(decoded.width == 360 && decoded.height == 360, "preview dimensions")
        let coverage = HeadCoverage()
        check(coverage.capture((0, 0)) && !coverage.complete, "neutral calibration")
        for s in 0..<8 {
            let angle = Double(s) * Double.pi / 4
            _ = coverage.capture((-sin(angle) * 0.16, -cos(angle) * 0.14))
        }
        check(coverage.complete, "eight-sector guided coverage")
        check(
            Array(LogicColorTables.viridis.prefix(3)) == [84, 1, 68]
                && Array(LogicColorTables.inferno.suffix(3)) == [164, 255, 252],
            "OpenCV color table endpoints")
        exit(failures == 0 ? 0 : 1)
    }
}
