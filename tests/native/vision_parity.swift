import Foundation

@main struct VisionParity {
    static func main() throws {
        guard CommandLine.arguments.count >= 2 else {
            print("usage: vision-parity <models-dir> [fixtures-dir]")
            exit(2)
        }
        let fixtures = URL(
            fileURLWithPath: CommandLine.arguments.count > 2
                ? CommandLine.arguments[2] : "tests/fixtures/native")
        func bytes(_ name: String) throws -> [UInt8] {
            Array(try Data(contentsOf: fixtures.appendingPathComponent(name)))
        }
        func floats(_ name: String) throws -> [Float] {
            let b = try bytes(name)
            guard b.count % 4 == 0 else { throw CoreError.invalid("fixture length") }
            return stride(from: 0, to: b.count, by: 4).map { i in
                Float(
                    bitPattern: UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(
                        b[i + 3]) << 24)
            }
        }
        let engine = try FaceEngine(modelsDirectory: URL(fileURLWithPath: CommandLine.arguments[1]))
        var failed = false
        func check(_ ok: Bool, _ name: String, _ detail: String) {
            print("\(ok ? "PASS" : "FAIL") \(name): \(detail)")
            failed = failed || !ok
        }
        let input = try BGRImage(width: 112, height: 112, pixels: bytes("sface_input_112x112_bgr.u8"))
        let expected = try floats("sface_expected.f32")
        let result = try engine.embedder.feature(input)
        let cosine = Cosine.similarity(result, expected)
        let error = zip(result, expected).map { abs($0 - $1) }.max() ?? .infinity
        check(cosine >= 0.9999 && error <= 1e-3, "SFace", "cos=\(cosine), max=\(error)")
        let image = try BGRImage(width: 640, height: 480, pixels: bytes("align_input_640x480_bgr.u8"))
        let face = try FaceRow(values: floats("align_face.f32"))
        let aligned = engine.align(image, face: face)
        let target = try bytes("align_expected_112x112_bgr.u8")
        let mean =
            zip(aligned.pixels, target).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) }
            / Double(target.count)
        check(mean <= 1, "alignCrop", "mean=\(mean)")
        let detectorInput = try BGRImage(width: 640, height: 480, pixels: bytes("yunet_input_640x480_bgr.u8"))
        let detected = try engine.detector.detect(detectorInput, threshold: 0.0001)
        let raw = try floats("yunet_expected_rows.f32")
        let expectedRows = stride(from: 0, to: raw.count, by: 15).map {
            FaceRow(values: Array(raw[$0..<$0 + 15]))
        }
        var used = Set<Int>()
        var unmatched = 0
        for row in expectedRows where row.score >= 0.05 {
            if let i = detected.indices.first(where: { i in
                !used.contains(i) && abs(detected[i].score - row.score) <= 0.001
                    && zip(detected[i].values.prefix(14), row.values.prefix(14)).allSatisfy {
                        abs($0 - $1) <= 0.5
                    }
            }) {
                used.insert(i)
            } else {
                unmatched += 1
            }
        }
        check(
            abs(detected.count - expectedRows.count) <= max(1, expectedRows.count / 100) && unmatched == 0,
            "YuNet", "rows=\(detected.count)/\(expectedRows.count), unmatched=\(unmatched)")
        exit(failed ? 1 : 0)
    }
}
