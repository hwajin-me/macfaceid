import CoreGraphics
import Foundation
import ImageIO

// Colours of the generated app icon and glyph (scripts/tooling/images). A colour passed in the
// wrong colour space once turned the green-on-dark icon into translucent grey.
func pixel(_ path: String, _ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
        fputs("FAIL: cannot read \(path)\n", stderr)
        exit(1)
    }
    var data = [UInt8](repeating: 0, count: 4)
    let context = CGContext(
        data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
    return (Int(data[0]), Int(data[1]), Int(data[2]), Int(data[3]))
}
func near(_ p: (Int, Int, Int, Int), _ q: (Int, Int, Int, Int), _ tolerance: Int = 6) -> Bool {
    abs(p.0 - q.0) <= tolerance && abs(p.1 - q.1) <= tolerance && abs(p.2 - q.2) <= tolerance
        && abs(p.3 - q.3) <= tolerance
}
let folder = CommandLine.arguments[1]
let green = (138, 232, 134, 255)
let checks: [(String, Int, Int, (Int, Int, Int, Int), String)] = [
    ("appicon-1024.png", 226, 512, green, "app icon frame stroke is opaque green"),
    ("appicon-1024.png", 512, 300, (34, 35, 37, 255), "app icon tile is dark and opaque"),
    ("appicon-1024.png", 20, 20, (0, 0, 0, 0), "app icon corner is transparent"),
    ("faceid-icon.png", 62, 180, green, "glyph stroke is opaque green"),
    ("faceid-icon.png", 256, 120, (0, 0, 0, 0), "glyph background is transparent"),
]
for (file, x, y, expected, message) in checks {
    let p = pixel(folder + "/" + file, x, y)
    if !near(p, expected, file == "appicon-1024.png" && y == 300 ? 12 : 6) {
        fputs("FAIL: \(message): got \(p)\n", stderr)
        exit(1)
    }
}
print("image tooling colours OK")
