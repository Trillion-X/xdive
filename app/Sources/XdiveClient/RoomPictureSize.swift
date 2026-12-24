import Foundation
@preconcurrency import WebRTC

/// How this Mac's screen goes to one person, from what they say they show (JOIN-A-ROOM.md, "To save your line").
enum RoomPictureSize: Equatable, Sendable {
    case full, small, hidden

    static let smallSide = 320.0, smallFPS = 5, smallBitrateBps = 100_000

    /// nil when the message is about something else.
    static func asked(in message: [String: Any], for surfaceID: String) -> RoomPictureSize? {
        guard message["type"] as? String == "not_watching", let hidden = message["surfaces"] as? [String] else { return nil }
        if hidden.contains(surfaceID) { return .hidden }
        return (message["small"] as? [String])?.contains(surfaceID) == true ? .small : .full
    }

    /// `longestSide` is that of the captured picture, in pixels.
    func set(_ encoding: RTCRtpEncodingParameters, longestSide: Double, maxFPS: Int, maxBitrateBps: Int?) {
        let isSmall = self == .small
        encoding.isActive = self != .hidden
        encoding.scaleResolutionDownBy = NSNumber(value: isSmall ? max(1, longestSide / Self.smallSide) : 1)
        encoding.maxFramerate = NSNumber(value: isSmall ? Self.smallFPS : maxFPS)
        encoding.maxBitrateBps = (isSmall ? Self.smallBitrateBps : maxBitrateBps).map { NSNumber(value: $0) }
    }
}
