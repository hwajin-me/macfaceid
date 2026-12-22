import Foundation

enum Align {
    // The orientation-preserving 2-D Umeyama solution reduces to four scalar coefficients.
    static func crop(_ image: BGRImage, face: FaceRow) -> BGRImage {
        let target: [(Double, Double)] = [
            (38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366), (41.5493, 92.3655),
            (70.7299, 92.2041),
        ]
        let src = face.landmarks
        let mx = src.reduce(0) { $0 + $1.x } / 5
        let my = src.reduce(0) { $0 + $1.y } / 5
        let tx = target.reduce(0) { $0 + $1.0 } / 5
        let ty = target.reduce(0) { $0 + $1.1 } / 5
        var aa = 0.0
        var bb = 0.0
        var denom = 0.0
        for i in 0..<5 {
            let x = src[i].x - mx
            let y = src[i].y - my
            let u = target[i].0 - tx
            let v = target[i].1 - ty
            aa += x * u + y * v
            bb += x * v - y * u
            denom += x * x + y * y
        }
        var out = [UInt8](repeating: 0, count: 112 * 112 * 3)
        guard denom > 1e-12 else { return BGRImage(width: 112, height: 112, pixels: out) }
        let a = aa / denom
        let b = bb / denom
        let dx = tx - a * mx + b * my
        let dy = ty - b * mx - a * my
        let det = a * a + b * b
        guard det > 1e-12 else { return BGRImage(width: 112, height: 112, pixels: out) }
        // OpenCV warpAffine rounds the row and column contributions independently to 10-bit fixed point.
        let ia = a / det
        let ib = b / det
        let itx = (-a * dx - b * dy) / det
        let ity = (b * dx - a * dy) / det
        for y in 0..<112 {
            for x in 0..<112 {
                let sx =
                    (Int((ia * Double(x) * 1024).rounded(.toNearestOrEven))
                        + Int(((ib * Double(y) + itx) * 1024).rounded(.toNearestOrEven)) + 16) >> 5
                let sy =
                    (Int((-ib * Double(x) * 1024).rounded(.toNearestOrEven))
                        + Int(((ia * Double(y) + ity) * 1024).rounded(.toNearestOrEven)) + 16) >> 5
                let ix = sx >> 5
                let iy = sy >> 5
                let fx = sx & 31
                let fy = sy & 31
                for c in 0..<3 {
                    func p(_ xx: Int, _ yy: Int) -> Int {
                        guard xx >= 0 && yy >= 0 && xx < image.width && yy < image.height else { return 0 }
                        return Int(image.pixels[(yy * image.width + xx) * 3 + c])
                    }
                    let v =
                        p(ix, iy) * (32 - fx) * (32 - fy) + p(ix + 1, iy) * fx * (32 - fy) + p(ix, iy + 1)
                        * (32 - fx) * fy + p(ix + 1, iy + 1) * fx * fy
                    out[(y * 112 + x) * 3 + c] = UInt8(min(255, (v + 512) >> 10))
                }
            }
        }
        return BGRImage(width: 112, height: 112, pixels: out)
    }
}
