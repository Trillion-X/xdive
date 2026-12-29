import CoreGraphics
import XCTest
@testable import XdiveRoomKit

/// The three cursors with a face are found where they ship, and stay clean however small they are drawn.
final class CursorFacesTests: XCTestCase {
    func testTheSheetIsFoundAndEveryPictureDecodes() {
        let faces = CursorFaces.shared
        XCTAssertTrue(faces.isReady)
        // Each of the three: four faces, and for the two moods with eyes the holes and two irises. Blue's sunglasses.
        XCTAssertEqual(faces.pictures.count, 3 * (4 + 2 * 3) + 1)
        for name in faces.pictures { XCTAssertNotNil(faces.picture(name), name) }
    }

    /// As small as on the orb on a Retina screen, a face is as clean as the same face drawn eight times as large and then averaged down.
    func testASmallFaceStaysClean() throws {
        for who in CursorFaces.Who.allCases {
            let small = try pixels(who, scale: 2), large = try pixels(who, scale: 16)
            var off = 0.0
            for y in 0..<64 {
                for x in 0..<64 {
                    for channel in 0..<4 {
                        var sum = 0
                        for dy in 0..<8 { for dx in 0..<8 { sum += Int(large[((y * 8 + dy) * 512 + x * 8 + dx) * 4 + channel]) } }
                        off += abs(Double(sum) / 64 - Double(small[(y * 64 + x) * 4 + channel]))
                    }
                }
            }
            XCTAssertLessThan(off / (64 * 64 * 4), 2.5, "\(who) is not drawn cleanly when small")
        }
    }

    /// One face 22 points from tip to feet, as on the orb, on 32 points square, `scale` pixels to a point.
    private func pixels(_ who: CursorFaces.Who, scale: Int) throws -> [UInt8] {
        let side = 32 * scale
        var data = [UInt8](repeating: 0, count: side * side * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try data.withUnsafeMutableBytes { raw in
            let page = try XCTUnwrap(CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            page.translateBy(x: 0, y: CGFloat(side))
            page.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            CursorFaces.shared.draw(CursorFaces.Pose(who: who, tip: CGPoint(x: 4, y: 4), tall: 22), in: page)
        }
        return data
    }
}
