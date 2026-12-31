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

/// The repeats that make a still picture sharper are counted apart: a timer sends them.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [RoomPictureSink.Reason] = []
    func add(_ why: RoomPictureSink.Reason) { lock.withLock { all.append(why) } }
    var delivered: Int { lock.withLock { all.filter { $0 != .sharper }.count } }
    var sharper: Int { lock.withLock { all.filter { $0 == .sharper }.count } }
}

@Test func aPictureIsDeliveredFromTheCallingThreadAndKeptAsTheLatest() {
    let counter = Counter()
    let sink = RoomPictureSink(clock: { 0 }) { counter.add($2) }
    let pb = picture()
    sink.push(pb)
    #expect(counter.delivered == 1)
    #expect(sink.latestPicture() === pb)
}

/// No newer picture comes, and what friends have shows something that is hidden by now.
@Test func thePictureThatStandsIsBlackAndGoesOut() throws {
    let counter = Counter()
    let sink = RoomPictureSink(clock: { 0 }) { counter.add($2) }
    let old = SafePicturesTests.picture(), pb = SafePicturesTests.picture()
    sink.push(old)
    sink.push(pb)
    #expect(sink.blacken(old))
    #expect(sink.latestPicture() === pb && counter.delivered == 2, "another one came already")
    #expect(sink.blacken(pb))
    #expect(counter.delivered == 3)
    #expect(SafePicturesTests.light(try #require(sink.latestPicture())).allSatisfy { $0.allSatisfy { $0 == 16 } })
    let strange = SafePicturesTests.picture(kCVPixelFormatType_32ARGB)
    sink.push(strange)
    #expect(!sink.blacken(strange), "nobody knows how to make this one black")
}

/// While pictures are held friends keep the one they have.
@Test func whoeverWaitsHearsWhenTheNextPictureWentOut() {
    let sink = RoomPictureSink(clock: { 0 }) { _, _, _ in }
    let heard = Counter()
    sink.afterHold { heard.add(.new) }
    #expect(heard.delivered == 1, "nobody has a picture yet")
    sink.push(picture())
    sink.afterHold { heard.add(.new) }
    #expect(heard.delivered == 2)
    sink.hold()
    sink.afterHold { heard.add(.new) }
    sink.push(picture())
    sink.release()
    #expect(heard.delivered == 2, "that one was dropped")
    sink.push(picture())
    #expect(heard.delivered == 3)
    sink.hold()
    sink.afterHold { heard.add(.new) }
    sink.close()
    #expect(heard.delivered == 4, "the share is over, so nobody sees anything")
}

@Test func closingStopsEveryDeliveryAtOnce() {
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }) { counter.add($2) }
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
    let sink = RoomPictureSink(clock: { clock.now }) { counter.add($2) }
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
    let sink = RoomPictureSink(clock: { clock.now }) { counter.add($2) }
    sink.push(picture())
    clock.now += 0.1
    sink.restartStill()
    sink.resendIfDue()
    #expect(counter.delivered == 2)
}

@Test func aPictureThatStandsStillComesAgainRightAwayForAWhile() {
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }) { counter.add($2) }
    sink.push(picture())
    sink.sharperIfStill()
    #expect(counter.sharper == 0, "the next one may be on its way")
    clock.now += 0.1
    sink.sharperIfStill()
    #expect(counter.sharper >= 1 && counter.delivered == 1)
    clock.now += 2
    sink.sharperIfStill()
    let sharp = counter.sharper
    sink.sharperIfStill()
    #expect(counter.sharper == sharp, "it is sharp by then")
    sink.restartStill()
    clock.now += 0.1
    sink.sharperIfStill()
    #expect(counter.sharper > sharp, "somebody came who has none yet")
}

/// The owner keeps something out: a repeat that was due before that doesn't go out after it.
@Test func aRepeatThatWasDueNeverGoesOutAfterAKeepOutChoice() async throws {
    let counter = Counter()
    let sink = RoomPictureSink { counter.add($2) }
    for _ in 0..<20 {
        sink.push(picture())
        try await Task.sleep(for: .milliseconds(Int.random(in: 45...75)))  // about when the first repeats are due
        sink.hold()
        let before = (counter.delivered, counter.sharper)
        sink.sharperIfStill()
        sink.restartStill()
        sink.resendIfDue()
        try await Task.sleep(for: .milliseconds(40))
        sink.release()
        sink.sharperIfStill()
        sink.resendIfDue()
        #expect((counter.delivered, counter.sharper) == before, "not even once the new filter is in: only a new picture has it")
    }
    #expect(counter.sharper > 0)
}

@Suite struct SharedPictureSizeTests {
    @Test func aSharpScreenIsSentInItsRealPixels() {
        // A 3456 x 2234 screen that macOS calls 1728 x 1117 points: up to the limit, not at half.
        let screen = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 1728, height: 1117), pixelsPerPoint: 2, maxEdgePx: RoomVideoSender.maxEdgePx)
        #expect(screen == (3456, 2234))
        let large = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 2560, height: 1440), pixelsPerPoint: 2, maxEdgePx: RoomVideoSender.maxEdgePx)
        #expect(large == (3840, 2160))
        // A small window on it has every pixel it shows.
        let window = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 800, height: 600), pixelsPerPoint: 2, maxEdgePx: RoomVideoSender.maxEdgePx)
        #expect(window == (1600, 1200))
    }

    @Test func anOrdinaryScreenIsNeverMadeBigger() {
        let screen = ScreenCaptureKitSurfaceBackend.pictureSize(points: CGSize(width: 1920, height: 1080), pixelsPerPoint: 1, maxEdgePx: 2560)
        #expect(screen == (1920, 1080))
    }
}


@Test func registerAndReopenPreventRoomFromResendingAnOldPicture() {
    let protection = ScreensCaptureProtection(now: { 20 })
    let counter = Counter()
    let clock = FakeClock()
    let sink = RoomPictureSink(clock: { clock.now }, protection: protection) { counter.add($2) }
    defer { sink.close() }

    sink.push(picture(), captured: 19)
    #expect(counter.delivered == 1)

    protection.change(71, protected: true)
    clock.now += 0.6
    sink.resendIfDue()
    #expect(counter.delivered == 1)
    #expect(sink.latestPicture() == nil)

    protection.change(71, protected: false)
    protection.change(72, protected: true)
    sink.push(picture(), captured: 20)
    sink.restartStill()
    sink.resendIfDue()
    #expect(counter.delivered == 1)

    sink.push(picture(), captured: 21)
    #expect(counter.delivered == 2)
}
