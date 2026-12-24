import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// Shared, memory-only codecs. No captured image is persisted outside the library.
enum LogicImage {
    static func crop(_ img: BGRImage, x: Int, y: Int, width: Int, height: Int) -> BGRImage {
        let l = max(0, min(img.width, x))
        let t = max(0, min(img.height, y))
        let r = max(0, min(img.width, x + width))
        let b = max(0, min(img.height, y + height))
        guard r > l, b > t else { return BGRImage(width: 1, height: 1, pixels: [0, 0, 0]) }
        var pixels = [UInt8]()
        pixels.reserveCapacity((r - l) * (b - t) * 3)
        for yy in t..<b {
            pixels.append(contentsOf: img.pixels[(yy * img.width + l) * 3..<(yy * img.width + r) * 3])
        }
        return BGRImage(width: r - l, height: b - t, pixels: pixels)
    }
    static func resize(_ img: BGRImage, width: Int, height: Int, mirror: Bool = false) -> BGRImage {
        guard img.width > 0, img.height > 0 else { return img }
        var out = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let fx = (Double(x) + 0.5) * Double(img.width) / Double(width) - 0.5
                let fy = (Double(y) + 0.5) * Double(img.height) / Double(height) - 0.5
                let x0 = Int(floor(fx))
                let y0 = Int(floor(fy))
                let ax = fx - Double(x0)
                let ay = fy - Double(y0)
                for c in 0..<3 {
                    var v = 0.0
                    for j in 0...1 {
                        for i in 0...1 {
                            let sx = max(0, min(img.width - 1, x0 + i))
                            let sy = max(0, min(img.height - 1, y0 + j))
                            v +=
                                Double(img.pixels[(sy * img.width + sx) * 3 + c]) * (i == 0 ? 1 - ax : ax)
                                * (j == 0 ? 1 - ay : ay)
                        }
                    }
                    out[(y * width + (mirror ? width - 1 - x : x)) * 3 + c] = UInt8(
                        max(0, min(255, v.rounded())))
                }
            }
        }
        return BGRImage(width: width, height: height, pixels: out)
    }
    static func jpeg(_ img: BGRImage, quality: Double = 0.85) throws -> Data {
        try encode(img, type: UTType.jpeg.identifier, quality: quality)
    }
    static func encode(_ img: BGRImage, type: String, quality: Double) throws -> Data {
        guard img.width > 0, img.height > 0 else { throw CocoaError(.fileWriteUnknown) }
        var rgb = img.pixels
        for i in stride(from: 0, to: rgb.count, by: 3) { rgb.swapAt(i, i + 2) }
        guard let provider = CGDataProvider(data: Data(rgb) as CFData),
            let image = CGImage(
                width: img.width, height: img.height, bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: img.width * 3, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)
        else { throw CocoaError(.fileWriteUnknown) }
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, type as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
enum Attention {
    static func crop(_ img: BGRImage, _ face: FaceRow) -> BGRImage {
        let f = face.values
        guard f.count >= 4, f.prefix(4).allSatisfy(\.isFinite) else {
            return BGRImage(width: 1, height: 1, pixels: [0, 0, 0])
        }
        let x = max(0, Int(f[0] - 0.22 * f[2]))
        let y = max(0, Int(f[1] - 0.22 * f[3]))
        return LogicImage.crop(
            img, x: x, y: y, width: Int(f[0] + 1.22 * f[2]) - x, height: Int(f[1] + 1.22 * f[3]) - y)
    }
}

/// Face ID's attention, in process and on every match candidate: the face is towards the camera
/// and the eyes are open, so nobody unlocks this Mac with a sleeping or averted face.
enum Facing {
    /// Frontal enough to authenticate at once: judged on the five detector landmarks, about the
    /// tolerance of someone sitting in front of the screen (a camera above or below included).
    static func frontal(_ face: FaceRow) -> Bool {
        let f = face.values.map(Double.init)
        guard f.count >= 14, f.prefix(14).allSatisfy(\.isFinite) else { return false }
        let eyes = CGPoint(x: (f[4] + f[6]) / 2, y: (f[5] + f[7]) / 2)
        let mouth = CGPoint(x: (f[10] + f[12]) / 2, y: (f[11] + f[13]) / 2)
        let dx = f[6] - f[4], dy = f[7] - f[5]
        let width = hypot(dx, dy)
        guard width >= 12, abs(atan2(dy, dx)) <= 0.6 else { return false }   // 34 degrees of tilt
        // Along and across the eye line, so a tilted head is measured like an upright one.
        let ax = dx / width, ay = dy / width
        let nx = f[8] - eyes.x, ny = f[9] - eyes.y
        let yaw = (nx * ax + ny * ay) / width
        let height = (mouth.x - eyes.x) * -ay + (mouth.y - eyes.y) * ax
        guard height >= width * 0.45 else { return false }
        let pitch = (nx * -ay + ny * ax) / height
        return abs(yaw) <= 0.32 && (0.12...0.92).contains(pitch)
    }

    /// Below this height-to-width ratio an eye is shut. Measured on public portraits: open eyes
    /// 0.22 to 0.36, looking down from 0.15, shut mostly 0.04 to 0.11. Low on purpose: missing a
    /// half-shut eye is better than refusing narrow ones.
    static let shut: Double = 0.12

    /// False only when both eyes are clearly shut. Unknown (dark glasses, no landmarks) passes:
    /// this check refuses sleeping faces, it does not prove anything.
    static func eyesOpen(_ img: BGRImage, _ face: FaceRow) -> Bool {
        guard let ratios = eyeRatios(img, face) else { return true }
        return max(ratios.0, ratios.1) >= shut
    }

    enum Eyes { case open, closed, transition, unknown, unreadable }

    // A bilateral intermediate aperture can connect an observed opening and closure.
    // It is never sufficient evidence for either, and a wink must break the sequence.
    static func classify(left: Double, right: Double, centered: Bool, strict: Bool) -> Eyes {
        guard left.isFinite, right.isFinite, min(left, right) >= 0 else { return .unknown }
        if max(left, right) < shut { return .closed }
        guard strict else { return .open }
        if min(left, right) >= 0.15 { return centered ? .open : .unknown }
        // Allow a small inter-eye delay, never a wide-open eye paired with a shut one.
        if max(left, right) <= 0.19 && abs(left - right) <= 0.060 { return .transition }
        return .unknown
    }

    static func eyes(_ img: BGRImage, _ face: FaceRow, gaze: Bool, strict: Bool) -> Eyes {
        guard frontal(face) else { return .unknown }
        guard let result = measurement(img, face, gaze: gaze, precise: strict) else {
            return strict ? .unknown : .unreadable
        }
        return classify(left: result.left, right: result.right, centered: result.centered, strict: strict)
    }

    static func eyeRatios(_ img: BGRImage, _ face: FaceRow) -> (Double, Double)? {
        guard let m = measurement(img, face, gaze: false) else { return nil }
        return (m.left, m.right)
    }

    private static func measurement(_ img: BGRImage, _ face: FaceRow, gaze: Bool, precise: Bool = false)
        -> (left: Double, right: Double, centered: Bool)? {
        let box = face.rect
        let area = box.insetBy(dx: -box.width * 0.25, dy: -box.height * 0.25)
        guard let (image, crop) = Spoof.greyCrop(img, area, longest: precise ? 384 : 256) else { return nil }
        // Vision: normalised, bottom-left origin. Given the box, it does not look for faces again.
        let known = VNFaceObservation(boundingBox: CGRect(
            x: (box.minX - crop.minX) / crop.width, y: 1 - (box.maxY - crop.minY) / crop.height,
            width: box.width / crop.width, height: box.height / crop.height))
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [known]
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return nil }
        guard let found = request.results?.first, let marks = found.landmarks,
              let left = marks.leftEye, let right = marks.rightEye else { return nil }
        let size = CGSize(width: crop.width, height: crop.height)
        let leftPoints = left.pointsInImage(imageSize: size), rightPoints = right.pointsInImage(imageSize: size)
        guard let l = ratio(leftPoints), let r = ratio(rightPoints) else { return nil }
        // Pupil estimates are unreliable on closed eyes. Only use them for open frames.
        let centered = !gaze || max(l, r) < shut ||
            (central(leftPoints, marks.leftPupil?.pointsInImage(imageSize: size).first)
             && central(rightPoints, marks.rightPupil?.pointsInImage(imageSize: size).first))
        return (l, r, centered)
    }

    /// Coarse horizontal gaze cue in eye-local coordinates, not a calibrated gaze vector.
    static func central(_ points: [CGPoint], _ pupil: CGPoint?) -> Bool {
        guard let pupil, let a = points.min(by: { $0.x < $1.x }),
              let b = points.max(by: { $0.x < $1.x }), b.x - a.x >= 5 else { return false }
        let dx = b.x - a.x, dy = b.y - a.y
        let u = pupil.x - a.x, v = pupil.y - a.y
        let span = dx * dx + dy * dy
        return (0.30...0.70).contains((u * dx + v * dy) / span)
            && abs(v * dx - u * dy) <= 0.23 * span
    }

    /// Height over width of an eye outline, measured along the line between its two far corners.
    static func ratio(_ points: [CGPoint]) -> Double? {
        guard points.count >= 4, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        var ends = (points[0], points[1]), width = 0.0
        for (i, a) in points.enumerated() {
            for b in points[(i + 1)...] {
                let d = Double(hypot(a.x - b.x, a.y - b.y))
                if d > width { width = d; ends = (a, b) }
            }
        }
        guard width >= 5 else { return nil }
        let ux = Double(ends.1.x - ends.0.x) / width, uy = Double(ends.1.y - ends.0.y) / width
        let across = points.map { -uy * Double($0.x - ends.0.x) + ux * Double($0.y - ends.0.y) }
        return (across.max()! - across.min()!) / width
    }
}
