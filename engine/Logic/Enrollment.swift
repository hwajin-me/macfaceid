import Foundation

enum Enrollment {
    static let sectors = 8
    static func facePosition(_ face: FaceRow, width: Int, height: Int) -> String {
        let f = face.values
        let side = Float(min(width, height))
        if min(f[2], f[3]) < 80 || f[2] / side < 0.22 { return "closer" }
        if f[2] / side > 0.72 || f[3] / side > 0.84 { return "farther" }
        if hypot((f[0] + f[2] / 2 - Float(width) / 2) / side, (f[1] + f[3] / 2 - Float(height) / 2) / side)
            > 0.18
        {
            return "center"
        }
        return "move"
    }
    static func landmarkPose(_ face: FaceRow) -> (Double, Double)? {
        let f = face.values.map(Double.init)
        guard f.count >= 14, f.allSatisfy(\.isFinite) else { return nil }
        let width = hypot(f[6] - f[4], f[7] - f[5])
        let ex = (f[4] + f[6]) / 2
        let ey = (f[5] + f[7]) / 2
        let vertical = (f[11] + f[13]) / 2 - ey
        guard width >= 12, vertical >= 12, abs(f[7] - f[5]) / width <= 0.45 else { return nil }
        return ((f[8] - ex) / width, (f[9] - ey) / vertical)
    }
    static func filterOutliers(_ samples: [[Float]], minKeep: Int = 6, minCos: Float = 0.45) -> (
        rows: [[Float]], scores: [Float], indices: [Int]
    ) {
        guard samples.count > 1 else {
            return (samples, [Float](repeating: 1, count: samples.count), Array(samples.indices))
        }
        let scores = samples.indices.map { i -> Float in
            var mean = [Float](repeating: 0, count: samples[i].count)
            for j in samples.indices where j != i {
                for k in mean.indices { mean[k] += samples[j][k] }
            }
            for k in mean.indices { mean[k] /= Float(samples.count - 1) }
            return Cosine.similarity(samples[i], mean)
        }
        let order = samples.indices.sorted { scores[$0] > scores[$1] }
        var kept = order.filter { scores[$0] >= minCos }
        if kept.count < minKeep { kept = Array(order.prefix(minKeep)) }
        kept.sort()
        return (kept.map { samples[$0] }, scores, kept)
    }
}
final class HeadCoverage {
    let required: Int
    var neutral: (Double, Double)?
    var counts = [Int](repeating: 0, count: 8)
    var centered = false
    init(_ samplesPerSector: Int = 1) { required = max(1, samplesPerSector) }
    func resetPass() {
        counts = [Int](repeating: 0, count: 8)
        centered = false
    }
    var coverage: [Double] { counts.map { min(1, Double($0) / Double(required)) } }
    var complete: Bool { centered && counts.allSatisfy { $0 >= required } }
    func direction(_ pose: (Double, Double)) -> (sector: Int?, x: Double, y: Double) {
        guard let n = neutral else { return (nil, 0, 0) }
        let x = -(pose.0 - n.0) / 0.16
        let y = (pose.1 - n.1) / 0.14
        guard hypot(x, y) >= 0.72 else { return (nil, x, y) }
        let s = Int(floor(atan2(x, -y) * 8 / (2 * Double.pi) + 0.5))
        return ((s % 8 + 8) % 8, x, y)
    }
    func needsSample(_ pose: (Double, Double)) -> Bool {
        guard neutral != nil else { return true }
        let d = direction(pose)
        if !centered { return hypot(d.x, d.y) <= 0.5 }
        return d.sector.map { counts[$0] < required } ?? false
    }
    @discardableResult func capture(_ pose: (Double, Double)) -> Bool {
        guard needsSample(pose) else { return false }
        if neutral == nil { neutral = pose }
        if !centered { centered = true } else if let s = direction(pose).sector { counts[s] += 1 }
        return true
    }
}
