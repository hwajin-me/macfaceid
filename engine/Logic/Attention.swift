import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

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
                data, UTType.jpeg.identifier as CFString, 1, nil)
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
    static func attentive(_ img: BGRImage, _ face: FaceRow) -> Bool {
        let image = crop(img, face)
        guard image.width > 1, image.height > 1, let jpeg = try? LogicImage.jpeg(image, quality: 0.95) else {
            return false
        }
        let exe = Config.gazeHelper
        let p = Process()
        let input = Pipe()
        let output = Pipe()
        p.executableURL = exe
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        // A face JPEG is bounded; asynchronous writing prevents pipe backpressure blocking the timeout.
        DispatchQueue.global().async {
            try? input.fileHandleForWriting.write(contentsOf: jpeg)
            try? input.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(1.5)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if p.isRunning {
            p.terminate()
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            p.waitUntilExit()
            return false
        }
        p.waitUntilExit()
        return p.terminationStatus == 0
            && String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) == "ATTENTIVE"
    }
}
