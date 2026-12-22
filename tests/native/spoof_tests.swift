import CoreGraphics
import Darwin
import Foundation

/// Passive anti-spoofing cues on synthetic frames: skin with a small warm highlight passes,
/// a face covered by broad screen-like glare or sheen is refused, and a device frame refuses
/// only when it moves with the face.
@main struct SpoofTests {
    static func main() {
        var failures = 0
        func check(_ condition: Bool, _ name: String) {
            print("\(condition ? "PASS" : "FAIL") \(name)")
            if !condition { failures += 1 }
        }
        let width = 320, height = 240
        let face = CGRect(x: 100, y: 50, width: 120, height: 140)
        func frame(_ paint: (Int, Int) -> (UInt8, UInt8, UInt8)) -> BGRImage {
            var p = [UInt8](repeating: 0, count: width * height * 3)
            for y in 0..<height {
                for x in 0..<width {
                    let (b, g, r) = paint(x, y)
                    let i = (y * width + x) * 3
                    p[i] = b; p[i + 1] = g; p[i + 2] = r
                }
            }
            return BGRImage(width: width, height: height, pixels: p)
        }
        // Skin tone with mild texture and one small warm highlight on the "nose".
        func skin(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let n = UInt8((x * 7 + y * 13) % 9)
            if abs(x - 160) < 6 && abs(y - 120) < 6 { return (225, 238, 250) }
            return (95 + n, 125 + n, 175 + n)
        }
        let real = Spoof.glare(frame(skin), face: face)
        // Glasses: a bright neutral reflection band over the eyes is left out.
        let glasses = Spoof.glare(frame { x, y in
            (abs(y - 95) < 10 && face.contains(CGPoint(x: x, y: y))) ? (245, 246, 247) : skin(x, y)
        }, face: face, eyes: [CGPoint(x: 135, y: 95), CGPoint(x: 185, y: 95)])
        check(glasses != nil && glasses! < Spoof.glareLimit, "glasses reflections over the eyes pass")
        check(real != nil && real! < Spoof.glareLimit, "real skin with a small highlight passes")

        // Broad clipped neutral highlights across the face: a screen reflecting light.
        let screen = Spoof.glare(frame { x, y in
            ((x / 12 + y / 12) % 3 == 0 && face.contains(CGPoint(x: x, y: y))) ? (245, 246, 247) : skin(x, y)
        }, face: face)
        check(screen != nil && screen! >= Spoof.glareLimit, "broad specular glare is refused")

        // Cool sheen well above the skin brightness, over the upper half: a glossy display.
        let sheen = Spoof.glare(frame { x, y in
            (y < 100 && face.contains(CGPoint(x: x, y: y))) ? (235, 215, 190) : skin(x, y)
        }, face: face)
        check(sheen != nil && sheen! >= Spoof.glareLimit, "cool sheen is refused")

        check(Spoof.glare(frame { _, _ in (8, 8, 8) }, face: face) == nil, "a dark face abstains")
        check(Spoof.glare(frame(skin), face: CGRect(x: 10, y: 10, width: 30, height: 30)) == nil,
              "a tiny face abstains")

        // Device frame: inside test, then movement with or without the face.
        let phone = CGRect(x: 80, y: 20, width: 160, height: 220)
        check(Spoof.frames(phone, face: face), "a phone-sized frame around the face counts")
        check(!Spoof.frames(CGRect(x: 0, y: 0, width: 320, height: 240), face: face),
              "the whole picture does not count as a device")
        check(!Spoof.frames(CGRect(x: 0, y: 100, width: 80, height: 80), face: face),
              "a frame beside the face does not count")

        var held = Spoof.Tracker()
        for step in 0..<4 {
            let d = CGFloat(step * 10)
            held.add(SpoofReading(glare: 0.02, rectangles: [phone.offsetBy(dx: d, dy: 0)],
                                  face: face.offsetBy(dx: d, dy: 0)))
        }
        check(held.verdict == "device", "a frame moving with the face is refused")

        var background = Spoof.Tracker()
        for step in 0..<6 {
            let d = CGFloat(step * 10)
            background.add(SpoofReading(glare: 0.02, rectangles: [phone.insetBy(dx: -60, dy: -10)],
                                        face: face.offsetBy(dx: d - 30, dy: 0)))
        }
        check(background.verdict == nil, "a still background frame while the head moves passes")

        var still = Spoof.Tracker()
        for _ in 0..<6 { still.add(SpoofReading(glare: 0.02, rectangles: [phone], face: face)) }
        check(still.verdict == nil, "no movement, no device verdict (the head-turn challenge decides)")

        var glare = Spoof.Tracker()
        for _ in 0..<2 { glare.add(SpoofReading(glare: 0.5, face: face)) }
        check(glare.verdict == nil, "two glare frames are not enough")
        glare.add(SpoofReading(glare: 0.01, face: face))
        for _ in 0..<2 { glare.add(SpoofReading(glare: 0.5, face: face)) }
        check(glare.verdict == nil, "interrupted glare does not add up")
        glare.add(SpoofReading(glare: 0.5, face: face))
        check(glare.verdict == "glare", "three glare frames refuse")

        exit(failures == 0 ? 0 : 1)
    }
}
