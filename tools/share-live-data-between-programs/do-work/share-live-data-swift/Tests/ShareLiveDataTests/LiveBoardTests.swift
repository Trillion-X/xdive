import CoreVideo
import Foundation
@testable import ShareLiveData
import Testing

/// These need the Rust library: `cargo build --release` in ../rust.
@Suite struct LiveBoardTests {
    init() {
        let rust = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../rust/target/release/libshare_live_data.dylib").standardized
        setenv("SHARE_LIVE_DATA_LIBRARY", rust.path, 1)
    }

    /// A picture of one colour, with some areas of another.
    func picture(_ width: Int, _ height: Int, light: UInt8 = 200, but areas: [(LiveArea, UInt8)] = []) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made)
        let p = try #require(made)
        CVPixelBufferLockBaseAddress(p, [])
        defer { CVPixelBufferUnlockBaseAddress(p, []) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
        let plane = try #require(CVPixelBufferGetBaseAddressOfPlane(p, 0))
        memset(plane, Int32(light), row * height)
        for (a, value) in areas {
            for y in a.y..<a.y + a.h { memset(plane + Int(y) * row + Int(a.x), Int32(value), Int(a.w)) }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(p, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(p, 1) * CVPixelBufferGetHeightOfPlane(p, 1))
        return p
    }

    func note(_ at: UInt64) -> LivePictureNote {
        LivePictureNote(shown_at: at, left: 0, top: 0, scale: 2, source: 1, left_out: 0, width: 300, height: 200, missed: 0, rest: 0)
    }

    @Test func onlyWhatChangedIsWrittenAndTheRestIsKnownNotToHave() throws {
        let board = try #require(LiveBoard(width: 300, height: 200, after: 40))
        #expect(board.show(try picture(300, 200), changed: [], cover: [], note: note(1)) == .init(number: 41, changed: 20), "the first picture is all new")
        #expect(board.show(try picture(300, 200), changed: nil, cover: [], note: note(2)) == .init(number: 41, changed: 0))
        let spot = LiveArea(x: 70, y: 70, w: 4, h: 4), far = LiveArea(x: 200, y: 130, w: 50, h: 50)
        let moved = try picture(300, 200, but: [(spot, 90)])
        #expect(board.show(moved, changed: [spot], cover: [], note: note(3)) == .init(number: 42, changed: 1))
        #expect(board.changed(after: 41, in: spot) && !board.changed(after: 42, in: spot) && !board.changed(after: 41, in: far) && board.changed(after: 40, in: far))
        // Covering a place changes it, though the picture is the same.
        #expect(board.show(moved, changed: [], cover: [far], note: note(4)) == .init(number: 43, changed: 1))
        #expect(board.changed(after: 42, in: far))
        #expect(board.show(moved, changed: [], cover: [far], note: note(5), noteIsNews: true) == .init(number: 44, changed: 0))
        #expect(board.memory > 0)
    }

    @Test func aPictureOfAnotherSizeOrKindIsRefused() throws {
        let board = try #require(LiveBoard(width: 300, height: 200))
        #expect(board.show(try picture(200, 200), changed: nil, cover: [], note: note(1)) == nil)
        var plain: CVPixelBuffer?
        CVPixelBufferCreate(nil, 300, 200, kCVPixelFormatType_32BGRA, nil, &plain)
        #expect(board.show(try #require(plain), changed: nil, cover: [], note: note(1)) == nil)
        #expect(LiveBoard(width: 0, height: 5) == nil && LiveBoard(width: -1, height: 5) == nil)
        #expect(!board.handOver(to: -1, with: "x"))
    }
}
