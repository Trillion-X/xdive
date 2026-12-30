import CoreGraphics
import XdiveRoomKit

/// Our side of the cursors: the owner's cursors out to the room, and friends' cursors in. The only file of ours
/// that calls the experience chat's LiveCursors (`share`, `show`, `forget`). Everything else talks to
/// `RoomCursorPort`, so it builds and tests without that file. Not in tests/our-files.txt until their commit
/// is in: tell the coordinator when only that is missing.
@MainActor
public protocol RoomCursorPort: AnyObject {
    /// A friend's cursor, from the service's `room.cursor.show` frame.
    func showFriendCursor(_ frame: RoomCursorFrame)
    /// A friend and their AIs leave (`nil` removes everyone).
    func forgetFriend(_ whose: String?)
}

@MainActor
public final class LiveCursorRoomPort: RoomCursorPort {
    private weak var cursors: LiveCursors?
    /// Whose computer this is, in the room.
    private let you: String
    /// A person's display name by actor id, from the room's peer list (`peer.joined`). nil: not known.
    private let peerName: (String) -> String?

    public init(cursors: LiveCursors, you: String, peerName: @escaping (String) -> String?) {
        self.cursors = cursors
        self.you = you
        self.peerName = peerName
    }

    public func showFriendCursor(_ frame: RoomCursorFrame) {
        cursors?.show(SharedCursor(
            id: frame.id,
            // A person's name is never taken from the message: the room's list, else Guest. An AI's name is the message's.
            name: frame.isPerson ? (peerName(frame.whose) ?? "Guest") : (frame.name ?? "Guest"),
            whose: frame.whose,
            isPerson: frame.isPerson,
            colour: frame.colour,
            tip: frame.tip,
            state: ActorAvatarStatus(rawValue: frame.state) ?? .idle,
            say: frame.say,
            did: frame.did.map { .init(what: $0.what, run: $0.run) },
            gone: frame.gone
        ))
    }

    public func forgetFriend(_ whose: String?) {
        cursors?.forget(whose)
    }

    /// Sharing starts: each of this computer's cursors reaches the room through `reporter`. `share` never gives
    /// a friend's cursor, and anything with `whose` set is refused here as well.
    public func connectShare(_ reporter: RoomItemReporter) {
        cursors?.share = { [you] cursor in
            guard cursor.whose == nil else { return }
            let kind = cursor.isPerson ? "person" : "ai", id = cursor.isPerson ? you : cursor.id
            let item: ShownItem = cursor.gone
                ? .cursorGone(actorID: id, actorKind: kind)
                : .cursor(
                    actorID: id,
                    actorKind: kind,
                    at: cursor.tip,
                    name: cursor.name,
                    colour: cursor.colour,
                    state: cursor.isPerson ? nil : cursor.state.rawValue,
                    say: cursor.isPerson ? nil : cursor.say,
                    did: cursor.did.flatMap { CursorDid(["what": $0.what, "run": $0.run] as [String: Any]) }
                )
            reporter.report(item, madeBy: .owner)
        }
    }

    /// Sharing stops: nothing more leaves through `share`.
    public func disconnectShare() {
        cursors?.share = nil
    }
}
