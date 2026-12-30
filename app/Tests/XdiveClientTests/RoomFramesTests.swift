import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

private func outbound(_ json: String) throws -> RoomMessageOutData {
    try JSONDecoder().decode(RoomMessageOutData.self, from: Data(json.utf8))
}

@Test func aServiceFrameReachesOnlyTheFriendItNames() throws {
    let message = try outbound(#"{"room_id":"room-1","to_actor":"maya","from_actor":"owen","lane":"cursor","payload":"c1"}"#)
    let people = [(id: "maya", checked: true), (id: "owen", checked: true)]
    #expect(RoomFrames.recipients(toActor: message.to_actor, people: people) == ["maya"])
}

@Test func aServiceFrameForEveryoneReachesEveryCheckedFriend() throws {
    let message = try outbound(#"{"room_id":"room-1","to_actor":null,"lane":"control","payload":"d"}"#)
    let people = [(id: "maya", checked: true), (id: "owen", checked: true)]
    #expect(RoomFrames.recipients(toActor: message.to_actor, people: people) == ["maya", "owen"])
}

@Test func nothingGoesToAPersonWhoseConnectionIsNotChecked() throws {
    let everyone = try outbound(#"{"room_id":"room-1","to_actor":null,"lane":"cursor","payload":"c"}"#)
    #expect(RoomFrames.recipients(toActor: everyone.to_actor, people: [(id: "maya", checked: false), (id: "owen", checked: true)]) == ["owen"])
    let one = try outbound(#"{"room_id":"room-1","to_actor":"maya","lane":"cursor","payload":"c"}"#)
    #expect(RoomFrames.recipients(toActor: one.to_actor, people: [(id: "maya", checked: false)]).isEmpty)
}

@Test func aMessageForAnotherRoomIsIgnored() throws {
    let other = try outbound(#"{"room_id":"room-2","lane":"cursor","payload":"c"}"#)
    #expect(!RoomFrames.isForShare(other, roomID: "room-1"))
    #expect(!RoomFrames.isForShare(other, roomID: nil))
    let mine = try outbound(#"{"room_id":"room-1","lane":"cursor","payload":"c"}"#)
    #expect(RoomFrames.isForShare(mine, roomID: "room-1"))
}

@Test func aFriendsMessageGoesOutAsTheRightFrame() throws {
    let data = try JSONEncoder().encode(RoomMessageInData(room_id: "room-1", from_actor: "maya", payload: "sealed"))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: String]
    #expect(json == ["room_id": "room-1", "from_actor": "maya", "payload": "sealed"])
    #expect(EventType.roomMessageIn == "room.message.in")
    #expect(EventType.roomPersonLeft == "room.person.left")
    #expect(EventType.roomMessageOut == "room.message.out")
}

@Test func aMessageWithoutFromActorIsStillDecodedAndNotDropped() throws {
    let message = try outbound(#"{"room_id":"room-1","lane":"cursor","payload":"c"}"#)
    #expect(message.from_actor == nil)
    #expect(message.payload == "c")
}
