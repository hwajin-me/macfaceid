import Foundation

enum Cosine {
    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0
        var aa = 0.0
        var bb = 0.0
        for i in a.indices {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            aa += x * x
            bb += y * y
        }
        return Float(dot / (sqrt(aa * bb) + 1e-9))
    }
    static func best(_ v: [Float], _ set: [[Float]]) -> Float {
        set.lazy.map { similarity(v, $0) }.max() ?? -1
    }
}
final class FaceEngine {
    let detector: YuNet
    let embedder: SFace
    init(modelsDirectory: URL) throws {
        detector = try YuNet(modelsDirectory: modelsDirectory)
        embedder = try SFace(modelsDirectory: modelsDirectory)
    }
    /// Three passes settle the accelerated-vs-CPU parity checks before any real frame.
    func warmUp() throws {
        let frame = BGRImage(
            width: 640, height: 480,
            pixels: (0..<640 * 480 * 3).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        let crop = BGRImage(width: 112, height: 112, pixels: Array(frame.pixels.prefix(112 * 112 * 3)))
        for _ in 0..<3 {
            _ = try detector.detect(frame, threshold: Config.detectConfidence)
            _ = try embedder.feature(crop)
        }
    }
    func detect(_ image: BGRImage, threshold: Float = Config.detectConfidence) -> [FaceRow] {
        do {
            guard image.width != 640 || image.height != 480 else {
                return try detector.detect(image, threshold: threshold)
            }
            // The Core ML detector has a fixed 640x480 input; map other sizes there and back.
            let sx = Float(image.width) / 640
            let sy = Float(image.height) / 480
            return try detector.detect(image.resized(width: 640, height: 480), threshold: threshold).map {
                row in
                var v = row.values
                for i in 0..<14 { v[i] *= i % 2 == 0 ? sx : sy }
                return FaceRow(values: v)
            }
        } catch {
            Log.log("detector: \(error)")
            return []
        }
    }
    static func largestFace(_ faces: [FaceRow]) -> FaceRow? {
        faces.max { $0.values[2] * $0.values[3] < $1.values[2] * $1.values[3] }
    }
    /// The one face in front of the camera: alone, or much closer than whoever else is in view.
    /// Two of about the same size are ambiguous, so neither counts.
    static func dominantFace(_ faces: [FaceRow]) -> FaceRow? {
        guard let face = largestFace(faces) else { return nil }
        let near = faces.filter { $0.values[2] >= face.values[2] * 0.6 }
        return near.count == 1 ? face : nil
    }
    func align(_ image: BGRImage, face: FaceRow) -> BGRImage { Align.crop(image, face: face) }
    func feature(_ image: BGRImage, face: FaceRow) -> [Float] {
        do { return try embedder.feature(align(image, face: face)) } catch {
            Log.log("embedder: \(error)")
            return []
        }
    }
    func frameFeature(_ image: BGRImage, minSize: Float? = nil) -> (feature: [Float], face: FaceRow)? {
        guard let face = Self.largestFace(detect(image)),
            min(face.values[2], face.values[3]) >= (minSize ?? Config.minFaceSize)
        else { return nil }
        let vector = feature(image, face: face)
        return vector.count == 128 ? (vector, face) : nil
    }
}
