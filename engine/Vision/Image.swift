import CoreVideo
import Foundation

struct BGRImage {
    let width: Int
    let height: Int
    var pixels: [UInt8]
    init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(width > 0 && height > 0 && pixels.count == width * height * 3)
        self.width = width
        self.height = height
        self.pixels = pixels
    }
    init(pixelBuffer: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { throw CoreError.invalid("empty pixel buffer") }
        var p = [UInt8](repeating: 0, count: w * h * 3)
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if format == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                throw CoreError.invalid("pixel buffer")
            }
            let b = base.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in 0..<h {
                for x in 0..<w { for c in 0..<3 { p[(y * w + x) * 3 + c] = b[y * stride + x * 4 + c] } }
            }
        } else if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let yb = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                let uvb = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
            else { throw CoreError.invalid("planes") }
            let ys = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let us = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let yp = yb.assumingMemoryBound(to: UInt8.self)
            let uv = uvb.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let l = 1.164383 * (Double(yp[y * ys + x]) - 16)
                    let u = Double(uv[(y / 2) * us + (x / 2) * 2]) - 128
                    let v = Double(uv[(y / 2) * us + (x / 2) * 2 + 1]) - 128
                    let colors = [l + 2.017232 * u, l - 0.391762 * u - 0.812968 * v, l + 1.596027 * v]
                    for c in 0..<3 { p[(y * w + x) * 3 + c] = UInt8(max(0, min(255, colors[c].rounded()))) }
                }
            }
        } else {
            throw CoreError.invalid("unsupported pixel format")
        }
        self.init(width: w, height: h, pixels: p)
    }
    func resized(width w: Int, height h: Int) -> BGRImage {
        if w == width && h == height { return self }
        var out = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let sx = max(0, min(Double(width - 1), (Double(x) + 0.5) * Double(width) / Double(w) - 0.5))
                let sy = max(0, min(Double(height - 1), (Double(y) + 0.5) * Double(height) / Double(h) - 0.5))
                let ix = Int(sx)
                let iy = Int(sy)
                let fx = sx - Double(ix)
                let fy = sy - Double(iy)
                for c in 0..<3 {
                    func pixel(_ xx: Int, _ yy: Int) -> Double {
                        Double(pixels[(min(yy, height - 1) * width + min(xx, width - 1)) * 3 + c])
                    }
                    let v =
                        (1 - fy) * ((1 - fx) * pixel(ix, iy) + fx * pixel(ix + 1, iy)) + fy
                        * ((1 - fx) * pixel(ix, iy + 1) + fx * pixel(ix + 1, iy + 1))
                    out[(y * w + x) * 3 + c] = UInt8(max(0, min(255, v.rounded())))
                }
            }
        }
        return BGRImage(width: w, height: h, pixels: out)
    }
}

extension BGRImage {
    /// Centre crop to 4:3 so a 16:9 camera format is not stretched into the 640x480 model input.
    func croppedTo4x3() -> BGRImage {
        let targetWidth = min(width, height * 4 / 3)
        let targetHeight = min(height, width * 3 / 4)
        guard targetWidth > 0, targetHeight > 0, targetWidth != width || targetHeight != height else {
            return self
        }
        let x0 = (width - targetWidth) / 2
        let y0 = (height - targetHeight) / 2
        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight * 3)
        for y in 0..<targetHeight {
            let src = ((y0 + y) * width + x0) * 3
            out.replaceSubrange(
                y * targetWidth * 3..<(y + 1) * targetWidth * 3, with: pixels[src..<src + targetWidth * 3])
        }
        return BGRImage(width: targetWidth, height: targetHeight, pixels: out)
    }
}
