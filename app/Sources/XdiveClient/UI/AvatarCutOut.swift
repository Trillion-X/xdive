import Accelerate
import AppKit
import SwiftUI

/// How a face stands on its own, the way a sticker does: an edge around it, and nothing behind it.
public struct FaceCutOut: Equatable {
    /// The longest side of a character whose picture is cut out already. Any other face is a circle, `round` wide.
    var longest: CGFloat
    var round: CGFloat
    var edge: CGFloat
    var colour: Color

    public init(longest: CGFloat, round: CGFloat, edge: CGFloat, colour: Color) {
        (self.longest, self.round, self.edge, self.colour) = (longest, round, edge, colour)
    }
}

/// A picture with nothing in it but its character, so the character can stand on its own.
struct CutOutPicture {
    let picture: CGImage
    /// The character's shape, grown on every side: what shows of it around the picture is the edge.
    let shape: CGImage
    /// Where the character is in its picture, and where `shape` lies. The picture is 1 by 1.
    let box: CGRect, shapeBox: CGRect

    /// Nil for a picture that fills its square. `edge` is how wide the edge is around a character whose longest side is 1.
    init?(_ picture: CGImage, edge: CGFloat) {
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
        let one = CGAffineTransform(scaleX: 1 / CGFloat(side), y: 1 / CGFloat(side)).translatedBy(x: -CGFloat(room), y: -CGFloat(room))
        self.picture = picture
        self.shape = shape
        box = CGRect(x: left, y: top, width: across, height: down).applying(one)
        shapeBox = CGRect(x: left - arm, y: top - arm, width: wide, height: high).applying(one)
    }

    /// Draws the character in the middle of `size`: its edge, and its picture on top. Says where the whole picture lies.
    func draw(as face: FaceCutOut, in context: inout GraphicsContext, size: CGSize, look: CGPoint, mouthOpen: Double) -> CGRect {
        let side = face.longest / max(box.width, box.height) * (1 + CGFloat(mouthOpen) * 0.05)
        let place = CGRect(x: size.width / 2 - box.midX * side + CGFloat(look.x) * face.longest * 0.016,
                           y: size.height / 2 - box.midY * side + CGFloat(look.y) * face.longest * 0.012, width: side, height: side)
        var edge = context.resolve(Image(decorative: shape, scale: 1).renderingMode(.template).interpolation(.high))
        edge.shading = .color(face.colour)
        context.draw(edge, in: CGRect(x: place.minX + shapeBox.minX * side, y: place.minY + shapeBox.minY * side,
                                      width: shapeBox.width * side, height: shapeBox.height * side))
        context.draw(Image(decorative: picture, scale: 1).interpolation(.high), in: place)
        return place
    }
}
