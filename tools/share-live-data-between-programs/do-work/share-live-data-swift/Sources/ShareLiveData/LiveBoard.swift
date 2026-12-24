import CoreVideo
@_exported import CShareLiveData
import Foundation
import os

/// Pictures of one size, always the newest, that any number of other programs look at in this program's memory. They can
/// only look. Only what changed is written, a covered place is black before anybody can see it, and when the board goes
/// away everybody is told and what they could see is wiped.
public final class LiveBoard: @unchecked Sendable {
    public struct Shown: Equatable, Sendable {
        /// The newest look. It stays the same when nothing really changed.
        public let number: UInt64
        /// How many pieces of 64 by 64 pixels really changed.
        public let changed: Int
    }

    public let width: Int
    public let height: Int
    private let board: OSAllocatedUnfairLock<OpaquePointer>

    /// Looks are numbered from `after` + 1, so a board that takes another one's place goes on where that one stopped.
    /// Nil when there is no memory for it, or the app doesn't carry the library.
    public init?(width: Int, height: Int, after: UInt64 = 0) {
        guard let w = UInt32(exactly: width), let h = UInt32(exactly: height),
              let made = live_board_new(w, h, 32, UInt32(MemoryLayout<LivePictureNote>.size), after) else { return nil }
        self.width = width
        self.height = height
        board = OSAllocatedUnfairLock(uncheckedState: made)
    }

    deinit { live_board_end(board.withLockUnchecked { $0 }) }

    /// Shows a picture (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, Rec. 709). `changed` is where it may differ from
    /// the one before, or nil when nobody knows. `cover` is black before anybody can see it. Nil: it could not be shown.
    public func show(_ picture: CVPixelBuffer, changed: [LiveArea]?, cover: [LiveArea], note: LivePictureNote, noteIsNews: Bool = false) -> Shown? {
        guard CVPixelBufferGetPixelFormatType(picture) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        func plane(_ i: Int) -> (UnsafePointer<UInt8>?, Int, Int) {
            let row = CVPixelBufferGetBytesPerRowOfPlane(picture, i)
            return (CVPixelBufferGetBaseAddressOfPlane(picture, i).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) },
                    row * CVPixelBufferGetHeightOfPlane(picture, i), row)
        }
        let (light, lightBytes, lightRow) = plane(0), (colour, colourBytes, colourRow) = plane(1)
        let shown = (changed ?? []).withUnsafeBufferPointer { changedAreas in
            cover.withUnsafeBufferPointer { covered in
                withUnsafeBytes(of: note) { bytes in
                    var p = LivePicture(
                        light: light, light_bytes: lightBytes, light_row: lightRow, colour: colour, colour_bytes: colourBytes, colour_row: colourRow,
                        changed: changedAreas.baseAddress, changed_count: changedAreas.count, cover: covered.baseAddress, cover_count: covered.count,
                        note: bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), note_bytes: bytes.count, true_at: note.shown_at,
                        look_everywhere: changed == nil, note_is_news: noteIsNews)
                    return board.withLockUnchecked { live_board_show($0, &p) }
                }
            }
        }
        return shown.number > 0 ? Shown(number: shown.number, changed: Int(shown.changed)) : nil
    }

    /// The newest look is still right, though nothing changed.
    public func stillTrue(at nanoseconds: UInt64) { board.withLockUnchecked { live_board_still_true($0, nanoseconds) } }

    /// Whether anything in an area changed after that look.
    public func changed(after number: UInt64, in area: LiveArea) -> Bool { board.withLockUnchecked { live_board_changed_after($0, area, number) } }

    /// Gives the program at the other end of a Unix socket the right to look, beside one line of text.
    public func handOver(to socket: Int32, with line: String) -> Bool {
        let line = Array((line + "\n").utf8)
        return board.withLockUnchecked { live_board_hand_over($0, socket, line, line.count) } == 0
    }

    /// How much memory it takes now, in bytes.
    public var memory: Int { board.withLockUnchecked { live_board_memory($0) } }
}
