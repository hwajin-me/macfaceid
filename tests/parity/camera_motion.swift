import CoreVideo
import Foundation

@main struct CameraMotionParity {
    static func main() throws {
        var bgra: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 4, 2, kCVPixelFormatType_32BGRA, nil, &bgra) == 0)
        let buffer = bgra!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<2 {
            for x in 0..<4 {
                let i = y * stride + x * 4
                base[i] = 7
                base[i + 1] = 80
                base[i + 2] = 230
                base[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let packed = try BGRImage(pixelBuffer: buffer)
        precondition(
            packed.pixels == Array(repeating: [UInt8](arrayLiteral: 7, 80, 230), count: 8).flatMap { $0 })
        var video: CVPixelBuffer?
        precondition(
            CVPixelBufferCreate(
                nil, 4, 2, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil, &video) == 0)
        let planar = video!
        CVPixelBufferLockBaseAddress(planar, [])
        let yp = CVPixelBufferGetBaseAddressOfPlane(planar, 0)!.assumingMemoryBound(to: UInt8.self)
        let uv = CVPixelBufferGetBaseAddressOfPlane(planar, 1)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(planar, 0)
        for y in 0..<2 { for x in 0..<4 { yp[y * ys + x] = x < 2 ? 16 : 235 } }
        for x in 0..<4 { uv[x] = 128 }
        CVPixelBufferUnlockBaseAddress(planar, [])
        let converted = try BGRImage(pixelBuffer: planar)
        precondition(Array(converted.pixels.prefix(6)) == [0, 0, 0, 0, 0, 0])
        precondition(Array(converted.pixels[6..<12]) == [255, 255, 255, 255, 255, 255])
        let resized = converted.resized(width: 2, height: 1)
        precondition(resized.pixels == [0, 0, 0, 255, 255, 255])
        let flat = BGRImage(width: 112, height: 112, pixels: Array(repeating: 80, count: 112 * 112 * 3))
        var images: [[String: Any]] = [
            ["aligned": try Library.jpeg(flat)], ["aligned": try Library.jpeg(flat)],
        ]
        try Library.addMotion(&images)
        let expected = try Library.jpeg(
            Library.colorize(
                Array(repeating: 0, count: 112 * 112),
                width: 112, height: 112, inferno: false))
        precondition(images[1]["motion"] as? String == expected)
        // Camera.frame (vImage) against the portable BGRImage path: exact at 640x480, close when
        // a 16:9 buffer is cropped to 4:3 and scaled.
        func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer {
            var b: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &b) == 0)
            CVPixelBufferLockBaseAddress(b!, [])
            let base = CVPixelBufferGetBaseAddress(b!)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(b!)
            for y in 0..<h {
                for x in 0..<w {
                    let p = base + y * row + x * 4
                    p[0] = UInt8((x * 3 + y) % 256)
                    p[1] = UInt8((x + y * 2) % 256)
                    p[2] = UInt8((x * y / 7) % 256)
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(b!, [])
            return b!
        }
        let vga = makeBuffer(640, 480)
        let portableVGA = try BGRImage(pixelBuffer: vga)
        precondition(Camera.frame(vga)!.pixels == portableVGA.pixels, "vImage BGR conversion")
        let wide = makeBuffer(1280, 720)
        let fast = Camera.frame(wide)!
        let portable = (try BGRImage(pixelBuffer: wide)).croppedTo4x3().resized(width: 640, height: 480)
        precondition(fast.width == 640 && fast.height == 480)
        var total = 0.0
        for i in fast.pixels.indices {
            let d: Double = Double(fast.pixels[i]) - Double(portable.pixels[i])
            total += abs(d)
        }
        let mean = total / Double(fast.pixels.count)
        precondition(mean < 12, "16:9 crop and scale close to the portable path (mean \(mean))")
        print("camera conversion, resize, flat optical flow OK")
    }
}
