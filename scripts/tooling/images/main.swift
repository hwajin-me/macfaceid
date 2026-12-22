import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
// Components are device RGB + alpha. CGContext.set*Color([CGFloat]) would read them in the
// context's default gray space (gray, alpha), so always pass a CGColor.
func rgba(_ a: [CGFloat]) -> CGColor { CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: a)! }
let green: [CGFloat] = [138/255, 232/255, 134/255, 1], dim: [CGFloat] = [96/255, 150/255, 86/255, 1]
final class Canvas {
    let c: CGContext; let w: Int; let h: Int
    init(_ w: Int, _ h: Int) { self.w = w; self.h = h; c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!; c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1); c.setLineCap(.round); c.setLineJoin(.round) }
    func color(_ a: [CGFloat]) { c.setStrokeColor(rgba(a)); c.setFillColor(rgba(a)) }
    func line(_ x: Double, _ y: Double, _ xx: Double, _ yy: Double, _ t: Double, _ col: [CGFloat] = green) { color(col); c.setLineWidth(t); c.beginPath(); c.move(to: CGPoint(x: x, y: y)); c.addLine(to: CGPoint(x: xx, y: yy)); c.strokePath() }
    func arc(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ a: Double, _ b: Double, _ t: Double, _ col: [CGFloat] = green) { color(col); c.setLineWidth(t); c.beginPath(); let count = max(1, Int(abs(b-a)*2)); for i in 0...count { let angle = (a + (b-a)*Double(i)/Double(count)) * .pi / 180; let p = CGPoint(x: x+rx*cos(angle), y: y+ry*sin(angle)); if i == 0 { c.move(to: p) } else { c.addLine(to: p) } }; c.strokePath() }
    func rect(_ x: Double, _ y: Double, _ xx: Double, _ yy: Double, _ r: Double, _ t: Double, _ col: [CGFloat] = green) { color(col); c.setLineWidth(t); c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: xx-x, height: yy-y), cornerWidth: r, cornerHeight: r, transform: nil)); c.strokePath() }
    func dot(_ x: Double, _ y: Double, _ r: Double) { color(green); c.fillEllipse(in: CGRect(x: x-r, y: y-r, width: r*2, height: r*2)) }
    func base(_ margin: Double, _ radius: Double) { c.saveGState(); c.addPath(CGPath(roundedRect: CGRect(x: margin, y: margin, width: Double(w)-2*margin, height: Double(h)-2*margin), cornerWidth: radius, cornerHeight: radius, transform: nil)); c.clip(); for y in 0..<h { let t = Float(y)/Float(h-1); let rgb: [CGFloat] = zip([Float(42),44,46], [Float(14),15,16]).map { CGFloat(Int($0*(1-t)+$1*t))/255 }; c.setFillColor(rgba(rgb+[1])); c.fill(CGRect(x: 0, y: y, width: w, height: 1)) }; c.restoreGState() }
    func face(_ x: Double, _ y: Double, _ s: Double, _ t: Double = 32) { line(x-76*s,y-44*s,x-76*s,y+3*s,t); line(x+76*s,y-44*s,x+76*s,y+3*s,t); line(x,y-44*s,x,y+28*s,t); arc(x-24*s,y+28*s,24*s,24*s,0,90,t); arc(x,y+60*s,86*s,62*s,25,155,t) }
    func wink(_ x: Double, _ y: Double, _ s: Double, _ t: Double) { line(x-64*s,y-40*s,x-64*s,y+2*s,t); line(x+40*s,y-18*s,x+88*s,y-18*s,t); arc(x,y+50*s,80*s,58*s,20,160,t) }
    func brackets(_ x: Double, _ y: Double, _ xx: Double, _ yy: Double, _ r: Double, _ l: Double, _ t: Double) { arc(x+r,y+r,r,r,180,270,t); arc(xx-r,y+r,r,r,270,360,t); arc(xx-r,yy-r,r,r,0,90,t); arc(x+r,yy-r,r,r,90,180,t); line(x+r,y,x+r+l,y,t); line(xx-r-l,y,xx-r,y,t); line(x+r,yy,x+r+l,yy,t); line(xx-r-l,yy,xx-r,yy,t); line(x,y+r,x,y+r+l,t); line(xx,y+r,xx,y+r+l,t); line(x,yy-r-l,x,yy-r,t); line(xx,yy-r-l,xx,yy-r,t) }
    func save(_ path: URL) throws { try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true); guard let d = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil), let image = c.makeImage() else { throw NSError(domain: "Cannot create PNG", code: 1) }; CGImageDestinationAddImage(d,image,nil); guard CGImageDestinationFinalize(d) else { throw NSError(domain: "Cannot write PNG", code: 1) } }
}
let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fputs("usage: main.swift tool output-directory\n",stderr); exit(1) }
let tool = args[0], out = URL(fileURLWithPath: args[1])
do {
    switch tool {
    case "make-appicon": let a = Canvas(1024,1024); a.base(88,196); a.rect(226,226,798,798,106,40); a.wink(512,500,1.5,48); let p = out.appendingPathComponent("appicon-1024.png"); try a.save(p); print("écrit \(p.path)")
    case "make-icon": let a = Canvas(512,512); a.brackets(62,62,450,450,85,50,30); a.line(180,185,180,232,30); a.line(332,185,332,232,30); a.line(256,185,256,256,30); a.arc(232,256,24,24,0,90,30); a.arc(256,290,86,62,25,155,30); try a.save(out.appendingPathComponent("faceid-icon.png")); print("assets/faceid-icon.png écrit")
    case "make-dmg-background":
        for scale in [1,2] { let s = Double(scale), a = Canvas(600*scale,340*scale); a.c.setFillColor(rgba([1,1,1,1])); a.c.fill(CGRect(x: 0,y: 0,width: a.w,height: a.h)); let col: [CGFloat] = [59/255,165/255,93/255,1]; var last = CGPoint(x: 238*s,y:155*s)
            for i in 1...60 { let t = Double(i)/60, u = 1-t; let p = CGPoint(x:(u*u*238+2*u*t*300+t*t*362)*s,y:(u*u*155+2*u*t*63+t*t*155)*s); a.line(last.x,last.y,p.x,p.y,9*s,col); last = p }
            let t = 0.98, u = 1-t, bx = u*u*238+2*u*t*300+t*t*362, by = u*u*155+2*u*t*63+t*t*155; let angle = atan2(155-by,362-bx)
            for spread in [2.5,-2.5] { a.line(362*s,155*s,Double(Int((362+18*cos(angle+spread))*s)),Double(Int((155+18*sin(angle+spread))*s)),9*s,col) }
            let p = out.appendingPathComponent(scale == 1 ? "dmg-background.png" : "dmg-background@2x.png"); try a.save(p); print("wrote \(p.path)")
        }
    default: throw NSError(domain:"Unknown image tool",code:1)
    }
} catch { fputs("\(error)\n",stderr); exit(1) }
