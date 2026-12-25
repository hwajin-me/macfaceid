import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

@main struct LogicTests {
    static func main() throws {
        var failures = 0
        func check(_ condition: Bool, _ name: String) {
            print("\(condition ? "PASS" : "FAIL") \(name)")
            if !condition { failures += 1 }
        }
        do {
            let mac = UUID(), place = UUID()
            var policy = CameraStandby()
            check(policy.filters(mac: mac, places: []).isEmpty, "standby defaults off")
            policy.enabled = true
            var rule = CameraStandby.Rule(mac: mac, place: place)
            policy.rules = [rule]
            check(policy.filters(mac: mac, places: []).isEmpty &&
                  policy.filters(mac: UUID(), places: [place]).isEmpty &&
                  policy.filters(mac: mac, places: [place]).count == 1, "standby requires Mac and fresh place")
            func matches(_ ac: Bool?, _ charging: Bool = false, builtIn: Bool = true) -> Bool {
                rule.filter.matches(builtIn: builtIn, id: "cam", label: "Studio Camera", external: ac, charging: charging)
            }
            check(matches(true) && !matches(false) && !matches(nil) && !matches(true, builtIn: false), "legacy built-in AC")
            rule.filter.power = .charging
            check(matches(true, true) && !matches(true) && !matches(false, true), "charging excludes plugged idle")
            rule.filter.power = .battery
            check(matches(false) && !matches(nil) && !matches(true), "battery excludes unknown")
            rule.filter.power = .always
            rule.filter.target = .name
            check(!matches(nil), "blank names fail closed")
            rule.filter.name = "studio"
            check(matches(nil, builtIn: false), "name match independent of power")
            rule.filter.target = .device
            check(!matches(true), "missing device fails closed")
            rule.filter.deviceID = "cam"
            check(matches(false), "exact camera")
            policy.rules.append(.init(filter: rule.filter))
            let copy = try JSONDecoder().decode(CameraStandby.self, from: JSONEncoder().encode(policy))
            check(copy == policy && copy.filters(mac: mac, places: []).count == 1, "standby rule alternatives and round trip")
            var always = CameraStandby(enabled: false, rules: [rule])
            always.alwaysOn = true
            let kept = try JSONDecoder().decode(CameraStandby.self, from: JSONEncoder().encode(always))
            check(kept == always && kept.active && kept.filters(mac: UUID(), places: []) == [.alwaysOn], "always on needs no rule")
            check(CameraStandby.Filter.alwaysOn.matches(builtIn: true, id: "", label: "", external: false, charging: false) &&
                  CameraStandby.Filter.alwaysOn.matches(builtIn: false, id: "usb", label: "", external: nil, charging: false), "always on, on battery too")
            always.alwaysOn = false
            check(!always.active && always.filters(mac: mac, places: [place]).isEmpty, "and off again")
            let old = try JSONDecoder().decode(CameraStandby.self, from: Data(#"{"enabled":true,"rules":[]}"#.utf8))
            check(!old.alwaysOn && old.enabled, "settings of older versions")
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
        for rows: [[Float]] in [[], [vector], [vector.map { -$0 }, vector], [vector.map { -$0 }]] {
            check(Cosine.best(vector, rows) == (rows.map { Cosine.similarity(vector, $0) }.max() ?? -1),
                  "streamed best score preserves empty, negative and positive results")
        }
        for _ in 0..<8 { Robustness.learn(vector, enrolled: [vector], bucket: "normal") }
        let adaptive =
            try JSONSerialization.jsonObject(with: Data(contentsOf: LogicStorage.path("adaptive.json")))
            as! [String: Any]
        check((adaptive["templates"] as? [Any])?.count == 1, "adaptive duplicate frames do not crowd store")
        check(
            Robustness.match(vector, enrolled: [vector], bucket: "normal", adaptive: false)
                == Cosine.best(vector, [vector]), "adaptive disabled score")
        // Reinforcement: a success strengthens the look it resembles, a stranger weakens it.
        do {
            func look(_ amount: Float) -> [Float] { (0..<128).map { 1 + amount * ($0 % 2 == 0 ? 1 : -1) } }
            func weights() -> [Double] { Robustness.summary([vector]).compactMap { $0["weight"] as? Double } }
            let start = weights()[0]
            Robustness.learn(vector, enrolled: [vector], bucket: "normal")
            check(weights()[0] > start && weights()[0] <= 1, "a success strengthens its look")
            Robustness.learn(look(0.5), enrolled: [vector], bucket: "normal")
            check(weights().count == 2 && weights()[1] == 0.5, "another look starts in the middle")
            let before = weights()
            Robustness.learn(vector, enrolled: [vector], bucket: "normal")
            check(weights()[1] < before[1], "looks that do not help fade")
            for _ in 0..<200 { Robustness.learn(look(0.7), enrolled: [vector], bucket: "normal") }
            check(Robustness.summary([vector]).allSatisfy { ($0["score"] as! Double) >= Double(Config.cosineThreshold) + Config.adaptiveMargin },
                  "many small steps never leave the enrolled face")
            Robustness.learn(vector.map { -$0 }, enrolled: [vector], bucket: "normal")
            check(Robustness.summary([vector]).allSatisfy { ($0["score"] as! Double) > 0 }, "another face is never learned")
            for _ in 0..<6 { Robustness.discourage(vector, enrolled: [vector]) }
            check(weights().isEmpty, "looks a stranger comes close to are dropped")
        }
        // WebP: read back by macOS, pixel by pixel.
        do {
            var seed: UInt32 = 7
            func noise() -> UInt8 { seed = seed &* 1_664_525 &+ 1_013_904_223; return UInt8(truncatingIfNeeded: seed >> 24) }
            func pixels(_ data: Data) -> (Int, Int, [UInt8])? {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { return nil }
                var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
                let space = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
                guard let context = CGContext(data: &out, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return nil }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return (image.width, image.height, out)
            }
            for (w, h, kind) in [(1, 1, 0), (2, 1, 1), (1, 7, 1), (17, 13, 1), (64, 48, 2), (320, 320, 3), (513, 5, 3), (40, 40, 4)] {
                // Plain statements: older compilers give up on one long expression.
                var source = [UInt8]()
                for i in 0..<(w * h * 3) {
                    let x: Int = (i / 3) % w
                    let y: Int = (i / 3) / w
                    var value: Int = i == 0 ? 1 : 0
                    if kind == 0 { value = 200 }
                    if kind == 1 { value = Int(noise()) }
                    if kind == 2 {
                        value = x * 3 + y * 2
                        value += (i % 3) * 20
                        value %= 256
                    }
                    if kind == 3 {
                        value = 60 + x * 100 / w
                        value += y * 60 / h
                        value += Int(noise() % 6)
                        value = min(255, value)
                    }
                    source.append(UInt8(value))
                }
                let image = BGRImage(width: w, height: h, pixels: source)
                guard let data = WebP.encode(image), let (rw, rh, back) = pixels(data) else { check(false, "WebP \(w)x\(h) is readable"); continue }
                var same: Bool = rw == w && rh == h
                if same {
                    for i in 0..<(w * h) {
                        for channel in 0..<3 where back[i * 4 + channel] != source[i * 3 + 2 - channel] { same = false }
                    }
                }
                check(same, "WebP \(w)x\(h) kind \(kind) is lossless")
                if kind == 3 { check(data.count < w * h * 3 * 2 / 3 || h < 9, "WebP is smaller than the pixels") }
            }
        }
        // Pictures of successful scans.
        do {
            let rows: [UInt8] = (0..<921_600).map { (i: Int) -> UInt8 in UInt8((i / 1920) % 200) }
            let frame = BGRImage(width: 640, height: 480, pixels: rows)
            let face = CGRect(x: 580, y: 10, width: 100, height: 120)
            func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: PhotoLog.directory.path)) ?? []).sorted() }
            check(PhotoLog.portrait(frame, face: face, side: 240).width == 240, "cut around the face, inside the frame")
            check(PhotoLog.portrait(frame, face: CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1), side: 240).width == 640, "no face box, no crash")
            var ids = [String]()
            for format in ["heic", "jpg", "webp"] {
                ids.append(UUID().uuidString)
                PhotoLog.add(frame, face: face, id: ids.last!, format: format)
                check(names().count == ids.count - 1, "no picture without its scan")
                ScanHistory.add(ScanRecord(id: ids.last!, verb: "VERIFY_SUDO", dialog: nil, ok: true, reason: "score=0.7", seconds: 1))
                PhotoLog.add(frame, face: face, id: ids.last!, format: format)
            }
            check(names().count == 3 && Set(names().map { String($0.split(separator: ".")[1]) }).isSubset(of: ["heic", "jpg", "webp"]), "one picture each")
            check(names().contains { $0.hasSuffix(".webp") } && names().contains { $0.hasSuffix(".jpg") }, "in the chosen format")
            let mode = try FileManager.default.attributesOfItem(atPath: PhotoLog.directory.appendingPathComponent(names()[0]).path)[.posixPermissions] as? Int
            check(mode == 0o600, "readable by this user only")
            PhotoLog.add(frame, face: face, id: "../../escape", format: "jpg")
            check(names().count == 3, "an id is an id")
            check(PhotoLog.parse("1-\(ids[0]).png") == nil && PhotoLog.parse("x.jpg") == nil && PhotoLog.parse("1-\(ids[0]).jpg")?.id == ids[0], "file names")
            try ScanHistory.remove(ids[0])
            PhotoLog.add(frame, face: face, id: ids[0], format: "jpg")
            check(names().count == 2 && !ScanHistory.read().contains { $0["id"] as? String == ids[0] }, "a scan is removed with its picture")
            // Without its scan nobody could see or delete a picture; a killed engine's staging file.
            let orphan = PhotoLog.directory.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).jpg")
            let stale = LogicStorage.path(".native-stale"), fresh = LogicStorage.path(".native-fresh")
            for file in [orphan, stale, fresh] { try Data("x".utf8).write(to: file) }
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: stale.path)
            try ScanHistory.prune()
            check(!FileManager.default.fileExists(atPath: orphan.path) && names().count == 2, "a picture without its scan goes")
            check(!FileManager.default.fileExists(atPath: stale.path) && FileManager.default.fileExists(atPath: fresh.path), "old staging files go")
            try FileManager.default.removeItem(at: fresh)
            try ScanHistory.prune(now: Date().addingTimeInterval(29 * 86400))
            check(names().count == 2, "kept for the chosen days")
            try ScanHistory.prune(now: Date().addingTimeInterval(31 * 86400))
            check(names().isEmpty, "then gone")
            ScanHistory.add(ScanRecord(id: ids[1], verb: "VERIFY_SUDO", dialog: nil, ok: true, reason: "score=0.7", seconds: 1))
            PhotoLog.add(frame, face: face, id: ids[1], format: "jpg")
            check(names().count == 1, "one more")
            try ScanHistory.clear()
            PhotoLog.add(frame, face: face, id: ids[1], format: "jpg")
            check(names().isEmpty, "cleared with the history")
        }
        // Learned looks: listed without vectors and forgotten one by one. They never join the
        // enrollment: a program running as the user could have written them.
        do {
            func look(_ seed: Int, _ noise: Float) -> [Float] {
                (0..<128).map { 1 + noise * (($0 * 7 + seed * 13) % 11 < 5 ? 1 : -1) }
            }
            let rows: [[String: Any]] = (0..<4).map { ["id": "e\($0)", "group": "own", "vector": look($0, 0.1), "face": "AA=="] }
            try Library.write(rows)
            let enrolled = (0..<4).map { look($0, 0.1) }
            Robustness.learn(look(5, 0.3), enrolled: enrolled, bucket: "normal")
            Robustness.learn(look(6, 0.3), enrolled: enrolled, bucket: "dark")
            var info = try FaceDataCommand.summary()
            let learned = info["learned"] as? [[String: Any]] ?? []
            check(learned.count == 2 && learned[0]["vector"] == nil && learned[0]["date"] != nil, "learned looks listed")
            check(info["images"] as? Int == 4, "face data summary")
            try Robustness.forget(learned[0]["id"] as! String, enrolled: enrolled)
            check(Robustness.summary(enrolled).count == 1, "one look forgotten")
            try FaceDataCommand.clearImages()
            info = try FaceDataCommand.summary()
            check(info["images"] as? Int == 0 && info["vectors"] as? Int == 4 && (info["learned"] as? [Any])?.count == 1,
                  "images go, vectors and learning stay")
            check(FaceDataCommand.run(["add-learned"]) != 0, "learned looks cannot be enrolled")
            try LogicStorage.atomic(Data("{".utf8), to: LogicStorage.path("samples.json"))
            check(try Library.read().count == 4, "damaged descriptions keep the vectors")
            ScanHistory.add(ScanRecord(verb: "VERIFY_SUDO", dialog: nil, ok: false, reason: "mismatch best=0.120 frames=9", seconds: 1.234))
            for _ in 0..<60 { ScanHistory.add(ScanRecord(verb: "VERIFY_LOCK", dialog: nil, ok: true, reason: "score=0.700", seconds: 0.4)) }
            check(ScanHistory.read().count == 61 && Set(ScanHistory.read().compactMap { $0["id"] as? String }).count == 61, "every scan kept, each with its id")
            try ScanHistory.prune(now: Date().addingTimeInterval(31 * 86400))
            check(ScanHistory.read().isEmpty, "expired scans removed from disk and cache")
            let fresh = [["date": Date().timeIntervalSince1970]]
            try LogicStorage.atomic(JSONSerialization.data(withJSONObject: fresh), to: ScanHistory.url)
            check(ScanHistory.read().count == 1, "external history write invalidates cache")
            try FaceDataCommand.erase()
            info = try FaceDataCommand.summary()
            check(info["vectors"] as? Int == 0 && (info["history"] as? [Any])?.isEmpty == true, "everything erased")
            check(!FileManager.default.fileExists(atPath: LogicStorage.path("adaptive.json").path), "learning included")
        }
        // The face in front, not whoever stands behind; two of a size are ambiguous.
        do {
            func face(_ width: Float) -> FaceRow { FaceRow(values: [0, 0, width, width] + [Float](repeating: 1, count: 11)) }
            check(FaceEngine.dominantFace([face(80), face(200)])?.values[2] == 200, "the closest face")
            check(FaceEngine.dominantFace([face(150), face(200)]) == nil && FaceEngine.dominantFace([]) == nil, "no guess")
        }
        // Attention: pose from the five landmarks, whatever the tilt.
        do {
            func face(nose: CGPoint, tilt: Double = 0) -> FaceRow {
                let points = [CGPoint(x: -30, y: -20), CGPoint(x: 30, y: -20), nose, CGPoint(x: -22, y: 40), CGPoint(x: 22, y: 40)]
                var v: [Float] = [220, 160, 160, 160]
                for p in points {
                    v.append(Float(300 + p.x * cos(tilt) - p.y * sin(tilt)))
                    v.append(Float(240 + p.x * sin(tilt) + p.y * cos(tilt)))
                }
                return FaceRow(values: v + [0.9])
            }
            let ahead = CGPoint(x: 0, y: 12)
            check(Facing.frontal(face(nose: ahead)) && Facing.frontal(face(nose: ahead, tilt: 0.4)), "frontal, upright or tilted")
            check(!Facing.frontal(face(nose: CGPoint(x: 28, y: 12))), "turned away")
            check(!Facing.frontal(face(nose: ahead, tilt: 1.2)), "lying down")
            let open = Facing.ratio([CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 3), CGPoint(x: 10, y: 0), CGPoint(x: 5, y: -3)])
            let shut = Facing.ratio([CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0.4), CGPoint(x: 10, y: 0), CGPoint(x: 5, y: -0.4)])
            check(abs((open ?? 0) - 0.6) < 0.01 && (shut ?? 1) < Facing.shut, "eye height over width")
        }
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
        try? FileManager.default.removeItem(at: temp)   // exit() runs no defer
        exit(failures == 0 ? 0 : 1)
    }
}
