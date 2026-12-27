import CoreGraphics
import Testing
import WebRTC
@testable import XdiveClient

// Made-up display layouts, in the window server's space (origin at the top left of the main display).
private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)

@Test func aPointOnAScreenAboveTheMainOneIsFoundOnThatScreen() {
    let above = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: 100, y: -500), in: [main, above]) == 1)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: 100, y: 300), in: [main, above]) == 0)
}

@Test func aPointOnAScreenBelowTheMainOneIsFoundOnThatScreen() {
    let below = CGRect(x: 0, y: 900, width: 1920, height: 1080)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: 100, y: 1000), in: [main, below]) == 1)
}

@Test func aPointOnAScreenLeftOfTheMainOneIsFoundOnThatScreen() {
    let left = CGRect(x: -1280, y: 0, width: 1280, height: 1024)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: -500, y: 300), in: [main, left]) == 1)
}

@Test func aScreenOfAnotherHeightIsFoundByItsOwnFrame() {
    let tall = CGRect(x: 1440, y: 0, width: 2560, height: 1600)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: 2000, y: 1500), in: [main, tall]) == 1)
    #expect(RoomDisplayLayout.displayIndex(containing: CGPoint(x: 5000, y: 5000), in: [main, tall]) == nil)
}

@Test func aWindowShareShowsTheOwnersPointerInTheRoomVideoOnly() {
    #expect(ScreenCaptureKitSurfaceBackend.windowShowsCursor(buffers: true))
    #expect(!ScreenCaptureKitSurfaceBackend.windowShowsCursor(buffers: false))
}

@Test func aGoneWindowHasNoFrame() {
    #expect(RoomVideoSender.windowFrame(0xFFFF_FFF0) == nil)
}

@Test func onlyTheOwnerOfAnOpeningPairStartsANewConnectionAfterAFailure() {
    #expect(RoomPeerRules.reconnectsAfterFailure(opensPair: true))
    #expect(!RoomPeerRules.reconnectsAfterFailure(opensPair: false))
    #expect(RoomPeerRules.failureGrace == 8)
}

@Test func onTheCursorLaneOneTypeNeverThrowsAnotherOneAway() {
    var lane = RoomCursorLane()
    lane.record(actor: "maya", type: "moment", payload: "game 1", now: 0)
    lane.record(actor: "maya", payload: "cursor 1", now: 0)
    lane.record(actor: "maya", type: "moment", payload: "game 2", now: 0)
    #expect(Set(lane.due(now: 0)) == ["game 2", "cursor 1"])
}

@Test func theCursorLaneKeepsTheNewestPositionPerPerson() {
    var lane = RoomCursorLane()
    lane.record(actor: "maya", payload: "m1", now: 0)
    lane.record(actor: "owen", payload: "o1", now: 0)
    #expect(Set(lane.due(now: 0)) == ["m1", "o1"])
    lane.record(actor: "maya", payload: "m2", now: 0.05)
    #expect(lane.due(now: 0.05) == ["m2"])
}

@Test func aQuietCursorIsSentOnceMoreAfterItStops() {
    var lane = RoomCursorLane()
    lane.record(actor: "maya", payload: "m1", now: 0)
    #expect(lane.due(now: 0) == ["m1"])
    #expect(lane.due(now: 0.2).isEmpty)
    #expect(lane.due(now: 0.3) == ["m1"])
    #expect(lane.slots.isEmpty)
    #expect(lane.due(now: 5).isEmpty)
}

@Test func aDepartedPersonsCursorSlotIsCleared() {
    var lane = RoomCursorLane()
    lane.record(actor: "maya", payload: "m1", now: 0)
    lane.record(actor: "owen", payload: "o1", now: 0)
    lane.remove(actor: "owen")
    #expect(lane.slots.keys.map(\.actor).sorted() == ["maya"])
    #expect(lane.due(now: 0) == ["m1"])
}

@MainActor
@Test func aRemovedPersonIsLetInAgainOnlyByAnInvite() {
    let sender = RoomVideoSender()
    sender.refused.insert("owen")
    #expect(sender.refused.contains("owen"))
    sender.allowAgain("owen")
    #expect(!sender.refused.contains("owen"))
}

@MainActor
@Test func aFriendsFirstMessageHasAListenerTheMomentTheirLineOpens() throws {
    let known = ["xdive-cursors", "xdive-control"], factory = RTCPeerConnectionFactory()
    let link = RoomViewerLink(remoteID: "ana", session: nil, connectionID: "c", initiator: false, lines: known, owner: nil)
    let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let pc = try #require(factory.peerConnection(with: RTCConfiguration(), constraints: none, delegate: nil))
    defer { pc.close() }
    for label in known + ["a-newer-line"] {
        let channel = try #require(pc.dataChannel(forLabel: label, configuration: RTCDataChannelConfiguration()))
        link.peerConnection(pc, didOpen: channel)
        // Asked at once: a message that comes before the main queue has its turn must find somebody.
        #expect((channel.delegate === link) == known.contains(label), "\(label)")
    }
}
