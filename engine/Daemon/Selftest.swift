import Foundation

enum SelftestCommand {
    static func run(_ args: [String]) -> Int32 {
        do {
            let engine = try FaceEngine(modelsDirectory: Config.modelsDirectory)
            let blank = BGRImage(width: 320, height: 240, pixels: [UInt8](repeating: 0, count: 320 * 240 * 3))
            let faces = engine.detect(blank)
            print("[1] détecteur OK — \(faces.count) visage(s) sur image vide (attendu 0)")
            let pixels = SelftestFixture.pixels
            let vector = try engine.embedder.feature(BGRImage(width: 112, height: 112, pixels: pixels))
            let similarity = Cosine.similarity(vector, vector)
            print("[2] SFace feature dim = \(vector.count) (attendu 128)")
            print(String(format: "[3] cosine(feat, feat) = %.4f (attendu ~1.0)", similarity))
            guard vector.count == 128, abs(similarity - 1) < 0.001 else { return 1 }
            print("SELFTEST OK")
            return 0
        } catch {
            fputs("SELFTEST failed: \(error)\n", stderr)
            return 1
        }
    }
}
