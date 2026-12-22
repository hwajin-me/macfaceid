import CoreML
import Foundation

struct FaceRow {
    var values: [Float]
    var rect: CGRect {
        CGRect(
            x: Double(values[0]), y: Double(values[1]), width: Double(values[2]), height: Double(values[3]))
    }
    var score: Float { values[14] }
    var landmarks: [CGPoint] {
        (0..<5).map { CGPoint(x: Double(values[4 + $0 * 2]), y: Double(values[5 + $0 * 2])) }
    }
}
final class YuNet {
    private let model: NativeModel
    init(modelsDirectory: URL) throws {
        model = try NativeModel(url: modelsDirectory.appendingPathComponent("YuNet.mlmodelc"))
    }
    func detect(_ image: BGRImage, threshold: Float) throws -> [FaceRow] {
        guard image.width == 640 && image.height == 480 else {
            throw CoreError.invalid("YuNet input must be 640x480")
        }
        let out = try model.prediction(image, rgb: false)
        var rows = [FaceRow]()
        for stride in [8, 16, 32] {
            func array(_ name: String) throws -> [Float] {
                guard let a = out.featureValue(for: "\(name)_\(stride)")?.multiArrayValue else {
                    throw CoreError.invalid("YuNet output")
                }
                return packedFloats(a)
            }
            let cls = try array("cls")
            let obj = try array("obj")
            let box = try array("bbox")
            let kp = try array("kps")
            let cols = 640 / stride
            let count = cols * (480 / stride)
            let s = Float(stride)
            guard cls.count == count && obj.count == count && box.count == count * 4 && kp.count == count * 10
            else { throw CoreError.invalid("YuNet shape") }
            for i in 0..<count {
                let score = sqrt(max(0, min(1, cls[i])) * max(0, min(1, obj[i])))
                if !(score >= threshold) { continue }  // also drops NaN
                let c = Float(i % cols)
                let r = Float(i / cols)
                let w = exp(box[i * 4 + 2]) * s
                let h = exp(box[i * 4 + 3]) * s
                var v = [
                    (c + box[i * 4]) * s - w / 2, (r + box[i * 4 + 1]) * s - h / 2, w,
                    h,
                ]
                for k in 0..<5 {
                    v.append((c + kp[i * 10 + k * 2]) * s)
                    v.append((r + kp[i * 10 + k * 2 + 1]) * s)
                }
                guard v.allSatisfy({ $0.isFinite && abs($0) < 1e6 }) else { continue }
                v.append(score)
                rows.append(FaceRow(values: v))
            }
        }
        let sorted = rows.enumerated().filter { $0.element.score > threshold }.sorted {
            $0.element.score == $1.element.score ? $0.offset < $1.offset : $0.element.score > $1.element.score
        }.prefix(5000).map(\.element)
        func iou(_ a: FaceRow, _ b: FaceRow) -> Double {
            let av = a.values.prefix(4).map { Int(max(-1e6, min(1e6, $0))) }
            let bv = b.values.prefix(4).map { Int(max(-1e6, min(1e6, $0))) }
            let inter =
                max(0, min(av[0] + av[2], bv[0] + bv[2]) - max(av[0], bv[0]))
                * max(0, min(av[1] + av[3], bv[1] + bv[3]) - max(av[1], bv[1]))
            let union = av[2] * av[3] + bv[2] * bv[3] - inter
            return union > 0 ? Double(inter) / Double(union) : 0
        }
        var kept = [FaceRow]()
        for row in sorted { if !kept.contains(where: { iou(row, $0) > 0.3 }) { kept.append(row) } }
        return kept
    }
}
