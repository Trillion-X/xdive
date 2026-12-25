import Testing
@preconcurrency import WebRTC
@testable import XdiveClient

@Test func aScreenSomebodyShowsSmallIsSentSmallAndOneTheyHideIsNotSent() {
    func asked(_ message: [String: Any]) -> RoomPictureSize? { RoomPictureSize.asked(in: message, for: "mine") }
    #expect(asked(["type": "not_watching", "surfaces": [String](), "small": ["mine", "other"]]) == .small)
    #expect(asked(["type": "not_watching", "surfaces": ["mine"], "small": ["mine"]]) == .hidden)
    #expect(asked(["type": "not_watching", "surfaces": ["other"]]) == .full)
    #expect(asked(["type": "overlay.event", "surfaces": ["mine"]]) == nil)

    let encoding = RTCRtpEncodingParameters()
    RoomPictureSize.small.set(encoding, .small, longestSide: 2560, maxFPS: 120, maxBitrateBps: 9_000_000)
    #expect(encoding.isActive && encoding.scaleResolutionDownBy == 8 && encoding.maxFramerate == 5 && encoding.maxBitrateBps == 100_000)
    RoomPictureSize.hidden.set(encoding, .shared, longestSide: 2560, maxFPS: 120, maxBitrateBps: nil)
    #expect(!encoding.isActive)
    RoomPictureSize.full.set(encoding, .shared, longestSide: 3456, maxFPS: 120, maxBitrateBps: 9_000_000)
    #expect(encoding.isActive && encoding.scaleResolutionDownBy == 1 && encoding.maxFramerate == 120 && encoding.maxBitrateBps == 9_000_000)
}

/// A browser or an older xDive that doesn't read what the video chip makes gets what everybody got before.
@Test func whoReadsNothingOfTheChipsGetsAnEncoderOfTheirOwn() {
    let encoding = RTCRtpEncodingParameters()
    RoomPictureSize.full.set(encoding, .own, longestSide: 3840, maxFPS: 120, maxBitrateBps: 60_000_000)
    #expect(encoding.isActive && encoding.scaleResolutionDownBy == 1.5 && encoding.maxFramerate == 60 && encoding.maxBitrateBps == 6_000_000)
    RoomPictureSize.full.set(encoding, .own, longestSide: 1600, maxFPS: 120, maxBitrateBps: 2_000_000)
    #expect(encoding.scaleResolutionDownBy == 1 && encoding.maxBitrateBps == 2_000_000)

    #expect(RoomPictureWay(.full, codecs: ["VP9", "VP8", "rtx"]) == .own)
    #expect(RoomPictureWay(.small, codecs: ["VP9"]) == .small && RoomPictureWay(.small, codecs: ["H265"]) == .small)
    #expect(RoomPictureWay(.full, codecs: ["VP9"], isThin: true) == .small)
    #expect((RoomPictureWay(.full, codecs: ["H265"], isThin: true) == .shared) == SharedVideoEncoder.makes("H265"), "a Mac without the chip sends it small")
    RoomPictureSize.full.set(encoding, .small, longestSide: 2560, maxFPS: 120, maxBitrateBps: 60_000_000)
    #expect(encoding.scaleResolutionDownBy == 4 && encoding.maxFramerate == 30 && encoding.maxBitrateBps == 6_000_000)
    #expect(RoomPictureWay(.full, codecs: []) == .shared)
    #expect((RoomPictureWay(.full, codecs: ["H265", "VP9"]) == .shared) == SharedVideoEncoder.makes("H265"), "a Mac without the chip makes none")
}

@Test func aProgramThatReadsSixtyASecondIsNotSentMore() {
    #expect(SharedVideoEncoder.pace(.hevc, ["level-id": "156"]) == 120)
    #expect(SharedVideoEncoder.pace(.hevc, ["level-id": "153"]) == 60)
    #expect(SharedVideoEncoder.pace(.hevc, [:]) == 60 && SharedVideoEncoder.pace(.h264, ["profile-level-id": "640c34"]) == 60)
}

@Test func aSlowLineSitsApartAndAVerySlowOneGetsASmallerPicture() {
    let dots = 3456 * 2234, enough = dots / 800
    #expect(SharedVideoEncoder.slowness(20_000, among: [60_000], enough: enough, was: 0) == 0, "more than enough for both")
    #expect(SharedVideoEncoder.slowness(3000, among: [20_000], enough: enough, was: 0) == 1)
    #expect(SharedVideoEncoder.slowness(1000, among: [20_000], enough: enough, was: 0) == 2)
    #expect(SharedVideoEncoder.slowness(1000, among: [], enough: enough, was: 0) == 0, "nobody to be compared with")
    #expect(SharedVideoEncoder.slowness(5000, among: [20_000], enough: enough, was: 1) == 1, "a little better is no reason to move")
    #expect([20_000, 1000, 300].map { SharedVideoEncoder.shrink($0, dots: dots, was: 1) } == [1, 2, 3])
}
