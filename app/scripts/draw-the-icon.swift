// The app icon: the sign of three cursors, from the same drawing as the website's, on its warm paper. icon OUT.png SIZE mac|ios|sign
import AppKit
let a = CommandLine.arguments, out = a[1], n = CGFloat(Double(a[2])!), kind = a[3]
let c = CGContext(data: nil, width: Int(n), height: Int(n), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
c.interpolationQuality = .high; c.setAllowsAntialiasing(true)
c.translateBy(x: 0, y: n); c.scaleBy(x: n / 1024, y: -n / 1024)          // 1024 wide, y goes down, as in the drawing
func rgb(_ h: Int, _ o: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: o) }
func shade(_ colors: [CGColor], _ at: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors as CFArray, locations: at)! }
let scale = n / 1024
var ground = CGRect(x: 100, y: 100, width: 824, height: 824), signAt: CGFloat = 0.78
if kind == "ios" { ground = CGRect(x: 0, y: 0, width: 1024, height: 1024); signAt = 0.80 }
if kind != "sign" {
    let tile = kind == "ios" ? CGPath(rect: ground, transform: nil) : CGPath(roundedRect: ground, cornerWidth: 185, cornerHeight: 185, transform: nil)
    if kind == "mac" { c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 22 * scale, color: rgb(0x0e122a, 0.30)); c.addPath(tile); c.setFillColor(rgb(0xfbf7ec)); c.fillPath(); c.restoreGState() }
    c.saveGState(); c.addPath(tile); c.clip()
    c.drawLinearGradient(shade([rgb(0xfffdf6), rgb(0xf6eed9)], [0, 1]), start: CGPoint(x: 512, y: ground.minY), end: CGPoint(x: 512, y: ground.maxY), options: [])
    c.restoreGState()
}
let cursor = CGMutablePath()
let p: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [(0.1300, 0.1000, 0.1715, 0.1240, 0.8485, 0.5160), (0.8900, 0.5400, 0.8441, 0.5539, 0.5853, 0.6323), (0.5600, 0.6400, 0.5455, 0.6621, 0.3963, 0.8898), (0.3700, 0.9300, 0.3567, 0.8839, 0.1433, 0.1461)]
cursor.move(to: CGPoint(x: 0.1433, y: 0.1461)); for q in p { cursor.addQuadCurve(to: CGPoint(x: q.2, y: q.3), control: CGPoint(x: q.0, y: q.1)); cursor.addLine(to: CGPoint(x: q.4, y: q.5)) }; cursor.closeSubpath()
// The drawing's window is 48, 36, 900 wide. Its middle goes to the middle of the ground.
let k = kind == "sign" ? 1024 / 900 : ground.width * signAt / 740
c.translateBy(x: 512, y: 512); c.scaleBy(x: k, y: k); c.translateBy(x: -510, y: -497)
func draw(_ x: CGFloat, _ y: CGFloat, _ turn: CGFloat, _ size: CGFloat, _ edge: CGFloat, _ colors: [Int], _ light: Int, _ dark: Int) {
    var t = CGAffineTransform(translationX: x, y: y).rotated(by: turn * .pi / 180).scaledBy(x: size, y: size).translatedBy(x: -0.5, y: -0.5)
    let one = cursor.copy(using: &t)!
    let fat = one.copy(strokingWithWidth: edge * size, lineCap: .round, lineJoin: .round, miterLimit: 2)
    let white = CGMutablePath(); white.addPath(one); white.addPath(fat)
    c.saveGState(); c.setShadow(offset: CGSize(width: 8 * k * scale, height: -14 * k * scale), blur: 34 * k * scale, color: rgb(0x0e122a, 0.30)); c.addPath(white); c.setFillColor(rgb(0xffffff)); c.fillPath(using: .winding); c.restoreGState()
    c.saveGState(); c.addPath(one); c.clip()
    let b = one.boundingBox
    c.drawLinearGradient(shade(colors.map { rgb($0) }, [0, 0.52, 1]), start: CGPoint(x: b.minX + 0.12 * b.width, y: b.minY + 0.10 * b.height), end: CGPoint(x: b.minX + 0.85 * b.width, y: b.minY + 0.88 * b.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Its cut edges: light along the left, dark below, as on the website's.
    for (dx, dy, color, o) in [(-0.045, -0.055, dark, 0.92), (0.030, 0.012, light, 0.85)] as [(CGFloat, CGFloat, Int, CGFloat)] {
        var m = CGAffineTransform(translationX: dx * size, y: dy * size); let moved = one.copy(using: &m)!
        let rest = CGMutablePath(); rest.addRect(b.insetBy(dx: -size, dy: -size)); rest.addPath(moved)
        c.addPath(rest); c.setFillColor(rgb(color, o)); c.fillPath(using: .evenOdd)
    }
    c.restoreGState()
}
draw(296.0, 660.8, -7, 422.4, 0.176, [0x52a2ff, 0x1d6bff, 0x0f44c6], 0x8cc0ff, 0x1246c4)
draw(689.6, 334.4, 6, 441.6, 0.176, [0xff72a2, 0xf42a72, 0xc41254], 0xff9cc0, 0xbf1352)
draw(526.4, 536.0, 0, 576.0, 0.164, [0xffce3a, 0xff8e1a, 0xeb560a], 0xffdf80, 0xdd5f0c)
let rep = NSBitmapImageRep(cgImage: c.makeImage()!); try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
