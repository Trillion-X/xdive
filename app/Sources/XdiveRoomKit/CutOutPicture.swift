import Accelerate
import SwiftUI

/// A picture with nothing in it but its character, so the character can stand on its own.
package final class CutOutPicture {
    package let picture: CGImage
    /// The character's shape, grown on every side: what shows of it around the picture is the edge.
    package let shape: CGImage
    /// Where the character is in its picture, and where `shape` lies. The picture is 1 by 1.
    package let box: CGRect, shapeBox: CGRect

    /// Sample the first opaque pixels along the silhouette once per cached resting picture.
    /// A rim needs help when at least a quarter of it falls below 1.6:1 against the panel.
    @MainActor private lazy var faint: (dark: Bool, light: Bool) = {
        let side = 96
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        rgba.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)?
                .draw(picture, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        var total = 0, dark = 0, light = 0
        for i in stride(from: 0, to: rgba.count, by: 4) where rgba[i + 3] >= 160 {
            let x = (i / 4) % side
            guard x == 0 || x == side - 1 || i < side * 4 || i >= rgba.count - side * 4 ||
                rgba[i - 1] < 160 || rgba[i + 7] < 160 || rgba[i - side * 4 + 3] < 160 || rgba[i + side * 4 + 3] < 160 else { continue }
            func linear(_ channel: Int) -> Double {
                let v = Double(rgba[i + channel]) / Double(rgba[i + 3])
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            let y = 0.2126 * linear(0) + 0.7152 * linear(1) + 0.0722 * linear(2)
            total += 1
            if (y + 0.05) < 1.6 * (0.01 + 0.05) { dark += 1 }
            if (y + 0.05) * 1.6 > (0.93 + 0.05) { light += 1 }
        }
        return (total > 0 && dark * 4 >= total, total > 0 && light * 4 >= total)
    }()

    @MainActor package func needsEdge(dark: Bool) -> Bool { dark ? faint.dark : faint.light }

    /// Nil for a picture that fills its square. `edge` is how wide the edge is around a character whose longest side is 1.
    package init?(_ picture: CGImage, edge: CGFloat) {
        // The picture lies on a bigger paper, so that its edge has room.
        let side = 256, room = 40, paper = side + room * 2
        var seen = [UInt8](repeating: 0, count: paper * paper)
        seen.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: paper, height: paper, bitsPerComponent: 8, bytesPerRow: paper,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)?
                .draw(picture, in: CGRect(x: room, y: room, width: side, height: side))
        }
        var (left, right, top, bottom) = (paper, 0, paper, 0)
        for at in seen.indices {
            // A soft shadow in the picture is not the character.
            if seen[at] < 64 { seen[at] = 0; continue }
            let (x, y) = (at % paper, at / paper)
            (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y))
        }
        let ends = [room, room + side - 1]
        guard right > left, bottom > top, ends.allSatisfy({ y in ends.allSatisfy { seen[y * paper + $0] == 0 } }) else { return nil }

        let across = right - left + 1, down = bottom - top + 1
        let one = CGAffineTransform(scaleX: 1 / CGFloat(side), y: 1 / CGFloat(side)).translatedBy(x: -CGFloat(room), y: -CGFloat(room))
        self.picture = picture
        box = CGRect(x: left, y: top, width: across, height: down).applying(one)
        guard edge > 0 else {
            shape = picture
            shapeBox = box
            return
        }
        let reach = min(edge * CGFloat(max(across, down)), CGFloat(room - 2)), arm = Int(reach.rounded(.up)), brushSide = arm * 2 + 1
        // A round brush with a soft rim: 0 paints all of the character's shape there, 255 nothing.
        let brush = (0 ..< brushSide * brushSide).map { at -> UInt8 in
            UInt8(min(max(hypot(CGFloat(at % brushSide - arm), CGFloat(at / brushSide - arm)) - reach + 0.5, 0), 1) * 255)
        }
        let wide = across + arm * 2, high = down + arm * 2
        var grown = [UInt8](repeating: 0, count: wide * high), white = Data(count: wide * high * 4)
        seen.withUnsafeMutableBytes { seen in grown.withUnsafeMutableBytes { grown in white.withUnsafeMutableBytes { white in
            func plane(_ bytes: UnsafeMutableRawBufferPointer, _ wide: Int, _ high: Int, each: Int = 1) -> vImage_Buffer {
                vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(high), width: vImagePixelCount(wide), rowBytes: wide * each)
            }
            var (from, to, all) = (plane(seen, paper, paper), plane(grown, wide, high), plane(white, wide, high, each: 4))
            vImageDilate_Planar8(&from, &to, vImagePixelCount(left - arm), vImagePixelCount(top - arm), brush,
                                 vImagePixelCount(brushSide), vImagePixelCount(brushSide), vImage_Flags(kvImageNoFlags))
            vImageConvert_Planar8toARGB8888(&to, &to, &to, &to, &all, vImage_Flags(kvImageNoFlags))
        } } }
        guard let provider = CGDataProvider(data: white as CFData),
              let shape = CGImage(width: wide, height: high, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: wide * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        self.shape = shape
        shapeBox = CGRect(x: left - arm, y: top - arm, width: wide, height: high).applying(one)
    }

    /// Draw a resting pose once. The live drawing uses this same grid, including room for
    /// shoulders, hats and the widest lobes of a shape beyond the original drawing bounds.
    @MainActor private static let poses: NSCache<NSString, CutOutPicture> = {
        let cache = NSCache<NSString, CutOutPicture>()
        cache.countLimit = 128
        return cache
    }()

    @MainActor package static func pose(_ name: String, edge: CGFloat,
        draw: @escaping (inout GraphicsContext, CGSize) -> Void) -> CutOutPicture? {
        let key = "\(name) \(edge)" as NSString
        if let known = poses.object(forKey: key) { return known }
        let renderer = ImageRenderer(content: Canvas(colorMode: .linear) { context, _ in
            onGrid(&context, draw)
        }.frame(width: 256, height: 256))
        guard let image = renderer.cgImage, let pose = CutOutPicture(image, edge: edge) else { return nil }
        poses.setObject(pose, forKey: key)
        return pose
    }

    private static func onGrid(_ context: inout GraphicsContext, _ draw: (inout GraphicsContext, CGSize) -> Void) {
        context.translateBy(x: 28, y: 28)
        draw(&context, CGSize(width: 200, height: 200))
    }

    /// The outline and the live character always share one transform.
    package func draw(in context: inout GraphicsContext, size: CGSize, longest: CGFloat, colour: Color,
                      broken: Bool = false, look: CGPoint = .zero, mouthOpen: Double = 0,
                      live: ((inout GraphicsContext, CGSize) -> Void)? = nil) -> CGRect {
        let side = longest / max(box.width, box.height) * (1 + CGFloat(mouthOpen) * 0.05)
        let place = CGRect(x: size.width / 2 - box.midX * side + look.x * longest * 0.016,
                           y: size.height / 2 - box.midY * side + look.y * longest * 0.012, width: side, height: side)
        if shapeBox != box {
            var edge = context.resolve(Image(decorative: shape, scale: 1).renderingMode(.template).interpolation(.high))
            edge.shading = .color(colour)
            var rim = context
            if broken {
                // Cut gaps only in the silhouette, never in the face drawn over it.
                var dashes = Path()
                let centre = CGPoint(x: place.minX + box.midX * side, y: place.minY + box.midY * side)
                for i in 0..<10 {
                    let a = Double(i) * 36
                    dashes.move(to: centre)
                    dashes.addArc(center: centre, radius: longest, startAngle: .degrees(a), endAngle: .degrees(a + 24), clockwise: false)
                    dashes.closeSubpath()
                }
                rim.clip(to: dashes)
            }
            rim.draw(edge, in: CGRect(x: place.minX + shapeBox.minX * side, y: place.minY + shapeBox.minY * side,
                                          width: shapeBox.width * side, height: shapeBox.height * side))
        }
        if let live {
            context.translateBy(x: place.minX, y: place.minY)
            context.scaleBy(x: side / 256, y: side / 256)
            Self.onGrid(&context, live)
        } else {
            context.draw(Image(decorative: picture, scale: 1).interpolation(.high), in: place)
        }
        return place
    }
}
