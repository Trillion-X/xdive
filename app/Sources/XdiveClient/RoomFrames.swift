import Foundation

/// A room frame on the owner's web socket (room-messages.md). The app sends room.message.in and room.person.left, and
/// receives room.message.out. They are {type, data} frames, not control-socket operations.
public enum RoomFrame: Sendable, Equatable {
    case messageIn(roomID: String, fromActor: String, payload: String)
    case personLeft(roomID: String, actorID: String, removed: Bool)
}

struct RoomMessageInData: Encodable, Equatable {
    let room_id: String
    let from_actor: String
    let payload: String
}

struct RoomPersonLeftData: Encodable, Equatable {
    let room_id: String
    let actor_id: String
    let removed: Bool
}

/// A message the service hands the app for friends. `from_actor` may be missing until the service sends it; the message
/// is still delivered, it is never dropped.
public struct RoomMessageOutData: Decodable, Equatable, Sendable {
    public let room_id: String
    public let to_actor: String?
    public let from_actor: String?
    public let lane: String
    public let payload: String
}

public enum RoomFrames {
    /// Only the room being shared is delivered. A message for another room, or with no room shared, is ignored.
    public static func isForShare(_ message: RoomMessageOutData, roomID: String?) -> Bool {
        roomID != nil && message.room_id == roomID
    }

    /// The people a room message goes to: only those whose connection is checked. `toActor` (nil: everyone) narrows it.
    static func recipients(toActor: String?, people: [(id: String, checked: Bool)]) -> Set<String> {
        Set(people.filter { $0.checked && (toActor == nil || toActor == $0.id) }.map(\.id))
    }
}
