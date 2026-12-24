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
    RoomPictureSize.small.set(encoding, longestSide: 2560, maxFPS: 60, maxBitrateBps: 9_000_000)
    #expect(encoding.isActive && encoding.scaleResolutionDownBy == 8 && encoding.maxFramerate == 5 && encoding.maxBitrateBps == 100_000)
    RoomPictureSize.hidden.set(encoding, longestSide: 2560, maxFPS: 60, maxBitrateBps: nil)
    #expect(!encoding.isActive)
    RoomPictureSize.full.set(encoding, longestSide: 2560, maxFPS: 60, maxBitrateBps: 9_000_000)
    #expect(encoding.isActive && encoding.scaleResolutionDownBy == 1 && encoding.maxFramerate == 60 && encoding.maxBitrateBps == 9_000_000)
}
