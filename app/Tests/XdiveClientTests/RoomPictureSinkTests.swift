import CoreVideo
import Foundation
import Testing
@testable import XdiveClient

private final class FakeClock: @unchecked Sendable {
    var now: TimeInterval = 100
}

private func picture() -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, nil, &pb)
    return pb!
}

private final class Counter: @unchecked Sendable {
    var delivered = 0
}

@Test func aPictureIsDeliveredFromTheCallingThreadAndKeptAsTheLatest() {
    let counter = Counter()
    let sink = RoomPictureSink(clock: { 0 }) { _, _ in counter.delivered += 1 }
    let pb = picture()
    sink.push(pb)
    #expect(counter.delivered == 1)
    #expect(sink.latestPicture() === pb)
}

@Test func closingStopsEveryDeliveryAtOnce() {
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }) { _, _ in counter.delivered += 1 }
    sink.push(picture())
    sink.close()
    sink.push(picture())
    clock.now += 10
    sink.resendIfDue()
    sink.restartStill()
    sink.resendIfDue()
    #expect(counter.delivered == 1)
    #expect(sink.latestPicture() == nil)
}

@Test func theStillPictureIsSentAgainOnlyAfterHalfASecondWithoutAPicture() {
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }) { _, _ in counter.delivered += 1 }
    sink.push(picture())
    clock.now += 0.4
    sink.resendIfDue()
    #expect(counter.delivered == 1)
    clock.now += 0.2
    sink.resendIfDue()
    #expect(counter.delivered == 2)
}

@Test func aNewConnectionGetsTheStillPictureAtOnce() {
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }) { _, _ in counter.delivered += 1 }
    sink.push(picture())
    clock.now += 0.1
    sink.restartStill()
    sink.resendIfDue()
    #expect(counter.delivered == 2)
}

@Suite struct SharedPictureSizeTests {
    @Test func aSharpScreenIsSentInItsRealPixels() {
        // A 3456 x 2234 screen that macOS calls 1728 x 1117 points: up to the limit, not at half.
        let screen = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 1728, height: 1117), pixelsPerPoint: 2, maxEdgePx: 2560)
        #expect(screen == (2560, 1655))
        // A small window on it has every pixel it shows.
        let window = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 800, height: 600), pixelsPerPoint: 2, maxEdgePx: 2560)
        #expect(window == (1600, 1200))
    }

    @Test func anOrdinaryScreenIsNeverMadeBigger() {
        let screen = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 1920, height: 1080), pixelsPerPoint: 1, maxEdgePx: 2560)
        #expect(screen == (1920, 1080))
    }
}
