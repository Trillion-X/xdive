import CoreVideo
import Foundation
import Testing
@testable import XdiveClient

private final class HoldClock: @unchecked Sendable {
    var now: TimeInterval = 100
}

private final class HoldCount: @unchecked Sendable {
    var delivered = 0
}

private func heldPicture() -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, nil, &pb)
    return pb!
}

/// A keep-out choice drops the stored picture at once, and nothing is kept or sent (to anyone, late joiners included)
/// until the new filter is in.
@Test func aKeepOutChoiceDropsTheStoredPictureUntilTheNewFilterIsIn() {
    let clock = HoldClock()
    let count = HoldCount()
    let sink = RoomPictureSink(clock: { clock.now }) { if $2 != .sharper { count.delivered += 1 } }
    sink.push(heldPicture())
    #expect(sink.latestPicture() != nil)
    sink.hold()
    #expect(sink.latestPicture() == nil, "a late joiner is not sent the picture from before the choice")
    let before = count.delivered
    clock.now += 10
    sink.resendIfDue()
    sink.push(heldPicture())
    #expect(count.delivered == before, "nothing is sent while the new filter is not in")
    #expect(sink.latestPicture() == nil)
    sink.release()
    sink.push(heldPicture())
    #expect(count.delivered == before + 1)
    #expect(sink.latestPicture() != nil)
}
