import CoreGraphics
import Foundation

struct ParallaxSample {
    var hull: [CGPoint]
    var nose: CGPoint
    var brightness: Float
}

enum Parallax {
    static func sample(_ img: BGRImage, _ face: FaceRow) -> ParallaxSample? {
        let f = face.values
        guard f.count >= 15, f.allSatisfy(\.isFinite) else { return nil }
        // Clamped to the frame: a face near an edge (off-centre, or after the 4:3 crop of a 16:9
        // camera) still yields a sample instead of a false "lighting" failure.
        func clamp(_ v: Float, _ limit: Int) -> Int { Int(min(Float(limit), max(0, v))) }
        let l = clamp(f[0] + 0.18 * f[2], img.width)
        let r = clamp(f[0] + 0.82 * f[2], img.width)
        let t = clamp(f[1] + 0.20 * f[3], img.height)
        let b = clamp(f[1] + 0.82 * f[3], img.height)
        guard l < r, t < b, r - l >= 16, b - t >= 16 else { return nil }
        var sum = 0.0
        var squared = 0.0
        var left = 0.0
        var right = 0.0
        let mid = (r - l) / 2
        guard mid > 0 else { return nil }
        for y in t..<b {
            for x in l..<r {
                let i = (y * img.width + x) * 3
                let g = Double(
                    (Int(img.pixels[i]) * 1868 + Int(img.pixels[i + 1]) * 9617 + Int(img.pixels[i + 2]) * 4899
                        + 8192) >> 14)
                sum += g
                squared += g * g
                if x - l < mid { left += g } else { right += g }
            }
        }
        let count = Double((r - l) * (b - t))
        let mean = sum / count
        guard (40...220).contains(mean), sqrt(max(0, squared / count - mean * mean)) >= 10,
            abs(left / Double(mid * (b - t)) - right / Double((r - l - mid) * (b - t))) <= 65
        else { return nil }
        let p = stride(from: 4, to: 14, by: 2).map { CGPoint(x: Double(f[$0]), y: Double(f[$0 + 1])) }
        let hull = [p[0], p[1], p[4], p[3]]
        var signs = [Double]()
        var area = 0.0
        for i in 0..<4 {
            let a = hull[i]
            let b = hull[(i + 1) % 4]
            let c = hull[(i + 2) % 4]
            signs.append(cross(a, b, c))
            area += a.x * b.y - b.x * a.y
        }
        guard abs(area) / 2 >= Double(0.04 * f[2] * f[3]),
            signs.allSatisfy({ $0 > 0 }) || signs.allSatisfy({ $0 < 0 })
        else { return nil }
        let inside = (0..<4).map { cross(hull[$0], hull[($0 + 1) % 4], p[2]) }
        guard inside.allSatisfy({ $0 > 0 }) || inside.allSatisfy({ $0 < 0 }) else { return nil }
        return ParallaxSample(hull: hull, nose: p[2], brightness: Float(mean))
    }
    private static func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Double {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }
    // Solve the eight homography coefficients with partial pivoting; h[8] = 1.
    static func getPerspectiveTransform(_ a: [CGPoint], _ b: [CGPoint]) -> [Double]? {
        guard a.count == 4, b.count == 4 else { return nil }
        var m = [[Double]]()
        for i in 0..<4 {
            let x = a[i].x
            let y = a[i].y
            let u = b[i].x
            let v = b[i].y
            m.append([x, y, 1, 0, 0, 0, -u * x, -u * y, u])
            m.append([0, 0, 0, x, y, 1, -v * x, -v * y, v])
        }
        for i in 0..<8 {
            let pivot = (i..<8).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            guard abs(m[pivot][i]) > 1e-12 else { return nil }
            m.swapAt(i, pivot)
            let divisor = m[i][i]
            for j in i...8 { m[i][j] /= divisor }
            for k in 0..<8 where k != i {
                let factor = m[k][i]
                for j in i...8 { m[k][j] -= factor * m[i][j] }
            }
        }
        return (0..<8).map { m[$0][8] } + [1]
    }
    static func turn(_ a: ParallaxSample, _ b: ParallaxSample) -> Int {
        guard b.hull.count == 4, abs(a.brightness - b.brightness) <= 32 else { return 0 }
        let span = hypot(b.hull[1].x - b.hull[0].x, b.hull[1].y - b.hull[0].y)
        guard span >= 40, let h = getPerspectiveTransform(a.hull, b.hull) else { return 0 }
        let x = a.nose.x
        let y = a.nose.y
        let z = h[6] * x + h[7] * y + 1
        guard abs(z) > 1e-12 else { return 0 }
        let dx = (b.nose.x - (h[0] * x + h[1] * y + h[2]) / z) / span
        let dy = (b.nose.y - (h[3] * x + h[4] * y + h[5]) / z) / span
        return (0.08...0.32).contains(abs(dx)) && abs(dy) <= 0.12 ? (dx > 0 ? 1 : -1) : 0
    }
}
