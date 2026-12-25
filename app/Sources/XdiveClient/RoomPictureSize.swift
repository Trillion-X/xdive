import Foundation
@preconcurrency import WebRTC

/// How this Mac's screen goes to one person, from what they say they show (JOIN-A-ROOM.md, "To save your line").
enum RoomPictureSize: Equatable, Sendable {
    case full, small, hidden

    static let smallSide = 320.0, smallFPS = 5, smallBitrateBps = 100_000
    /// What an encoder that runs on the processor keeps up with.
    static let ownSide = 2560.0, ownFPS = 60, ownBitrateBps = 6_000_000

    /// nil when the message is about something else.
    static func asked(in message: [String: Any], for surfaceID: String) -> RoomPictureSize? {
        guard message["type"] as? String == "not_watching", let hidden = message["surfaces"] as? [String] else { return nil }
        if hidden.contains(surfaceID) { return .hidden }
        return (message["small"] as? [String])?.contains(surfaceID) == true ? .small : .full
    }

    /// `longestSide` is that of the captured picture, in pixels.
    func set(_ encoding: RTCRtpEncodingParameters, _ way: RoomPictureWay, longestSide: Double, maxFPS: Int, maxBitrateBps: Int?) {
        let side: Double, fps: Int, bps: Int?
        switch way {
        case .shared: (side, fps, bps) = (longestSide, maxFPS, maxBitrateBps)
        case .own: (side, fps, bps) = (Self.ownSide, min(Self.ownFPS, maxFPS), min(Self.ownBitrateBps, maxBitrateBps ?? .max))
        case .small: (side, fps, bps) = (Self.smallSide, Self.smallFPS, Self.smallBitrateBps)
        }
        encoding.isActive = self != .hidden
        encoding.scaleResolutionDownBy = NSNumber(value: max(1, longestSide / side))
        encoding.maxFramerate = NSNumber(value: fps)
        encoding.maxBitrateBps = bps.map { NSNumber(value: $0) }
    }
}

/// Who makes somebody's pictures. WebRTC gives everybody who takes from the same source what the slowest of them asks for, so a
/// shared screen has a source for each of these (RoomSharedScreen).
enum RoomPictureWay: CaseIterable, Sendable {
    /// The Mac's video chip, once for everybody (SharedVideoEncoder).
    case shared
    /// An encoder of their own: their program doesn't read what the chip makes.
    case own
    /// They show it small.
    case small

    /// `codecs`: what the two programs agreed on, the first one is used. None yet: most read what the chip makes.
    init(_ size: RoomPictureSize, codecs: [String]) {
        let isShared = codecs.first.map(SharedVideoEncoder.makes) ?? true
        self = size == .small ? .small : isShared ? .shared : .own
    }
}
