import CoreGraphics
import Foundation
import Vision

/// Passive presentation-attack cues, judged on the very face that matched in the same frame.
///
/// A webcam sees a flat image, so these cues only ever refuse (a deny veto on top of the
/// head-turn challenge); they never make a match. Each cue must hold over several frames, and
/// each abstains when the face is too dark, too bright or too small to judge.
///
/// - Glare: a screen or glossy print reflects light as broad, near-neutral or cool highlights
///   spread over the face; skin shows a few small warm highlights (forehead, nose tip).
/// - Device: a rectangle (phone, tablet, printed photo) tightly frames the face and moves
///   with it. A monitor or door frame behind the user stays put while the head moves.
struct SpoofReading {
    /// Share of the face's grid cells covered by glare or sheen (0...1); nil when abstaining.
    var glare: Float?
    /// Rectangles found around the face this frame (image coordinates, top-left origin).
    var rectangles: [CGRect] = []
    /// The face box the reading belongs to.
    var face: CGRect
    /// How the scene (everything but the face and what is held in front of it) moved since the
    /// previous rectangle check: a moving camera moves it, a held device does not.
    var scene: SceneMotion = .notChecked
}

enum SceneMotion: Equatable {
    case notChecked          // no rectangle check on this frame
    case unknown             // checked, but the motion could not be measured
    case shift(CGPoint)      // measured, in image pixels
}

enum Spoof {
    /// Glare covering this share of the face cells asks for a head turn. Strong light on real skin
    /// reaches it too (3 of 24 flash-lit studio portraits), so it takes more to refuse.
    static let glareLimit: Float = 0.14
    /// This much, on `framesToDeny` frames in a row, refuses.
    static let glareRefusal: Float = 0.3
    static let framesToDeny = 3
    /// A device must be seen moving with the face this many times.
    static let coMovesToDeny = 3

    // MARK: glare and sheen

    /// Glare score of the face (ellipse inside the box), on a coarse 8x8 grid.
    /// `eyes`: the eye landmarks; a band around them is left out (glasses reflect light).
    static func glare(_ img: BGRImage, face box: CGRect, eyes: [CGPoint] = []) -> Float? {
        let x0 = max(0, Int(box.minX)), x1 = min(img.width, Int(box.maxX))
        let y0 = max(0, Int(box.minY)), y1 = min(img.height, Int(box.maxY))
        guard x1 - x0 >= 48, y1 - y0 >= 48 else { return nil }
        let cx = Double(x0 + x1) / 2, cy = Double(y0 + y1) / 2
        let ax = Double(x1 - x0) * 0.42, ay = Double(y1 - y0) * 0.50
        let eyeBand = Double(y1 - y0) * 0.12
        let eyeLine = eyes.isEmpty ? nil : eyes.map { Double($0.y) }.reduce(0, +) / Double(eyes.count)
        func inside(_ x: Int, _ y: Int) -> Bool {
            if let eyeLine, abs(Double(y) - eyeLine) < eyeBand { return false }
            let dx = (Double(x) - cx) / ax, dy = (Double(y) - cy) / ay
            return dx * dx + dy * dy <= 1
        }
        // Skin reference: medians of luma and of the two colour differences over the face.
        var lumaHist = [Int](repeating: 0, count: 256)
        var blueHist = [Int](repeating: 0, count: 512)
        var redHist = [Int](repeating: 0, count: 512)
        var total = 0
        let step = 2
        for y in stride(from: y0, to: y1, by: step) {
            for x in stride(from: x0, to: x1, by: step) where inside(x, y) {
                let i = (y * img.width + x) * 3
                let b = Int(img.pixels[i]), g = Int(img.pixels[i + 1]), r = Int(img.pixels[i + 2])
                let l = (29 * b + 150 * g + 77 * r) >> 8
                lumaHist[l] += 1
                blueHist[b - l + 256] += 1
                redHist[r - l + 256] += 1
                total += 1
            }
        }
        guard total >= 400 else { return nil }
        func median(_ hist: [Int]) -> Int {
            var seen = 0
            for (value, count) in hist.enumerated() {
                seen += count
                if seen * 2 >= total { return value }
            }
            return hist.count - 1
        }
        let skin = median(lumaHist)
        // Too dark or washed out to tell a highlight from the face: abstain.
        guard (45...205).contains(skin) else { return nil }
        let skinBlue = median(blueHist) - 256, skinRed = median(redHist) - 256

        let grid = 8
        var cellHits = [Int](repeating: 0, count: grid * grid)
        var cellAll = [Int](repeating: 0, count: grid * grid)
        let w = Double(x1 - x0), h = Double(y1 - y0)
        for y in stride(from: y0, to: y1, by: step) {
            for x in stride(from: x0, to: x1, by: step) where inside(x, y) {
                let i = (y * img.width + x) * 3
                let b = Int(img.pixels[i]), g = Int(img.pixels[i + 1]), r = Int(img.pixels[i + 2])
                let l = (29 * b + 150 * g + 77 * r) >> 8
                let cell = min(grid - 1, Int(Double(y - y0) / h * Double(grid))) * grid
                    + min(grid - 1, Int(Double(x - x0) / w * Double(grid)))
                cellAll[cell] += 1
                // Specular: clipped and colourless. Sheen: well above the skin's own brightness
                // and cooler (bluer, less red) than the skin: a screen or a glossy surface.
                let spread = max(abs(b - g), abs(g - r), abs(b - r))
                let specular = l >= 235 && spread <= 24
                let sheen = l >= skin + 45 && (b - l) - skinBlue >= 6 && (r - l) - skinRed <= -4
                if specular || sheen { cellHits[cell] += 1 }
            }
        }
        var counted = 0, glared = 0
        for c in 0..<(grid * grid) where cellAll[c] >= 6 {
            counted += 1
            if cellHits[c] * 4 >= cellAll[c] { glared += 1 }
        }
        guard counted >= 20 else { return nil }
        return Float(glared) / Float(counted)
    }

    // MARK: device frame

    /// Rectangles (phones, tablets, prints) near the face, found by Vision on a grey crop of
    /// three face sizes around it. Image coordinates, top-left origin.
    static func rectangles(_ img: BGRImage, face box: CGRect) -> [CGRect] {
        let side = max(box.width, box.height) * 3
        // About 224 pixels a side: edges of a device survive, the cost drops.
        let area = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
        guard let (image, crop) = greyCrop(img, area, longest: 224) else { return [] }
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.3
        request.maximumAspectRatio = 1.0
        request.minimumSize = 0.2
        request.minimumConfidence = 0.6
        request.maximumObservations = 4
        request.quadratureTolerance = 20
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return [] }
        guard let results = request.results else { return [] }
        return results.map { r in
            // Vision: normalised, bottom-left origin, relative to the crop.
            let b = r.boundingBox
            return CGRect(x: crop.minX + b.minX * crop.width,
                          y: crop.minY + (1 - b.maxY) * crop.height,
                          width: b.width * crop.width, height: b.height * crop.height)
        }
    }

    /// A grey part of the frame for Vision, downscaled by a whole factor to about `longest`.
    static func greyCrop(_ img: BGRImage, _ area: CGRect, longest: CGFloat) -> (CGImage, CGRect)? {
        let crop = area.intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height)).integral
        guard crop.width >= 64, crop.height >= 64 else { return nil }
        let scale = max(1, Int((max(crop.width, crop.height) / longest).rounded(.up)))
        let cw = Int(crop.width) / scale, ch = Int(crop.height) / scale
        var grey = [UInt8](repeating: 0, count: cw * ch)
        img.pixels.withUnsafeBufferPointer { pixels in
            for y in 0..<ch {
                let row = (Int(crop.minY) + y * scale) * img.width
                for x in 0..<cw {
                    let i = (row + Int(crop.minX) + x * scale) * 3
                    let b = 29 * Int(pixels[i]), g = 150 * Int(pixels[i + 1]), r = 77 * Int(pixels[i + 2])
                    grey[y * cw + x] = UInt8((b + g + r) >> 8)
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(grey) as CFData),
              let image = CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: cw,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return nil }
        return (image, crop)
    }

    /// A rectangle that frames this face the way a held device or print does: the face lies
    /// inside, fills a good part of it, and the frame ends just below the chin.
    static func frames(_ rect: CGRect, face: CGRect) -> Bool {
        let margin = face.width * 0.05
        guard rect.insetBy(dx: -margin, dy: -margin).contains(face) else { return false }
        guard face.width >= rect.width * 0.4, face.height >= rect.height * 0.25 else { return false }
        return rect.maxY - face.maxY <= face.height * 1.2 && face.minY - rect.minY <= face.height * 1.5
    }

    // MARK: scene motion

    /// Grey thumbnail used to follow the scene: one pixel per `step` x `step` block.
    struct Thumbnail {
        let width: Int, height: Int, step: Int
        var pixels: [UInt8]
    }

    static func thumbnail(_ img: BGRImage, step: Int = 8) -> Thumbnail {
        let w = img.width / step, h = img.height / step
        var p = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = ((y * step + step / 2) * img.width + x * step + step / 2) * 3
                let b = 29 * Int(img.pixels[i]), g = 150 * Int(img.pixels[i + 1]), r = 77 * Int(img.pixels[i + 2])
                p[y * w + x] = UInt8((b + g + r) >> 8)
            }
        }
        return Thumbnail(width: w, height: h, step: step, pixels: p)
    }

    /// How the scene moved between two thumbnails, in image pixels, by block matching over
    /// everything outside `exclude` (the face and what may be held around it, twice its size).
    /// `.unknown` when too little scene is left or no shift stands out; `.shift(.zero)` for a
    /// featureless scene (a plain wall: a laptop camera that did not move).
    static func sceneMotion(from a: Thumbnail, to b: Thumbnail, excluding face: CGRect) -> SceneMotion {
        guard a.width == b.width, a.height == b.height, a.step == b.step else { return .unknown }
        let s = CGFloat(a.step)
        let held = face.insetBy(dx: -face.width / 2, dy: -face.height / 2)
        let x0 = Int(held.minX / s), x1 = Int((held.maxX / s).rounded(.up))
        let y0 = Int(held.minY / s), y1 = Int((held.maxY / s).rounded(.up))
        func scene(_ x: Int, _ y: Int) -> Bool { !(x >= x0 && x < x1 && y >= y0 && y < y1) }
        var count = 0, sum = 0, squares = 0
        for y in 0..<a.height {
            for x in 0..<a.width where scene(x, y) {
                let v = Int(a.pixels[y * a.width + x])
                count += 1; sum += v; squares += v * v
            }
        }
        guard count >= a.width * a.height / 5 else { return .unknown }
        let mean = Double(sum) / Double(count)
        let variance = Double(squares) / Double(count) - mean * mean
        guard variance >= 40 else { return .shift(.zero) }
        let radius = 4
        var best = (cost: Double.infinity, dx: 0, dy: 0)
        var costs: [Double] = []
        for dy in -radius...radius {
            for dx in -radius...radius {
                var total = 0, n = 0
                for y in max(0, -dy)..<min(a.height, a.height - dy) {
                    for x in max(0, -dx)..<min(a.width, a.width - dx) where scene(x, y) && scene(x + dx, y + dy) {
                        total += abs(Int(a.pixels[y * a.width + x]) - Int(b.pixels[(y + dy) * b.width + x + dx]))
                        n += 1
                    }
                }
                guard n >= count / 2 else { continue }
                let cost = Double(total) / Double(n)
                costs.append(cost)
                if cost < best.cost { best = (cost, dx, dy) }
            }
        }
        guard costs.count >= 9, let worst = costs.max(), best.cost < worst * 0.8 else { return .unknown }
        return .shift(CGPoint(x: CGFloat(best.dx) * s, y: CGFloat(best.dy) * s))
    }

    // MARK: verdict over a scan

    /// Collects readings over one scan and says when to refuse.
    struct Tracker {
        private(set) var glareFrames = 0
        private(set) var coMoves = 0
        private var lastDevice: (face: CGRect, rect: CGRect)?
        /// Scene motion since `lastDevice`, nil when part of it could not be measured.
        private var sceneSinceDevice: CGPoint? = .zero
        /// Rectangle checks in a row that must be clean before a suspicion is dropped.
        static let clearAfter = 4
        private var doubt = 0

        /// One look is enough to ask for more proof (a head turn); refusing takes `verdict`.
        var suspicious: Bool { doubt > 0 }

        /// Why the scan must be refused, if it must.
        var verdict: String? {
            if glareFrames >= Spoof.framesToDeny { return "glare" }
            if coMoves >= Spoof.coMovesToDeny { return "device" }
            return nil
        }

        mutating func add(_ reading: SpoofReading) {
            let framed = reading.rectangles.contains { Spoof.frames($0, face: reading.face) }
            if framed || (reading.glare ?? 0) >= Spoof.glareLimit {
                doubt = Self.clearAfter
            } else if reading.scene != .notChecked {
                doubt = max(0, doubt - 1)
            }
            // Consecutive frames only: a passing reflection does not add up over a scan.
            if let glare = reading.glare { glareFrames = glare >= Spoof.glareRefusal ? glareFrames + 1 : 0 }
            switch reading.scene {
            case .notChecked: break
            case .unknown: sceneSinceDevice = nil
            case .shift(let s): sceneSinceDevice = sceneSinceDevice.map { CGPoint(x: $0.x + s.x, y: $0.y + s.y) }
            }
            guard let rect = reading.rectangles.first(where: { Spoof.frames($0, face: reading.face) }) else {
                return
            }
            let scene = sceneSinceDevice
            defer { lastDevice = (reading.face, rect); sceneSinceDevice = .zero }
            // Unmeasured scene motion: a moving camera cannot be ruled out, so no evidence.
            guard let last = lastDevice, let scene else { return }
            // The frame moves with the face, relative to the scene: a held device. A background
            // frame stays put; a moving camera moves face, frame and scene together.
            let faceMove = CGPoint(x: reading.face.midX - last.face.midX - scene.x,
                                   y: reading.face.midY - last.face.midY - scene.y)
            let rectMove = CGPoint(x: rect.midX - last.rect.midX - scene.x, y: rect.midY - last.rect.midY - scene.y)
            let distance = hypot(faceMove.x, faceMove.y)
            guard distance >= max(4, reading.face.width * 0.03) else { return }
            if hypot(rectMove.x - faceMove.x, rectMove.y - faceMove.y) <= distance * 0.35 { coMoves += 1 }
        }
    }
}
