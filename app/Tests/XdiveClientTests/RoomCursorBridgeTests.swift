import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveRoomKit

/// The port between the owner's overlay and the room, on the real LiveCursors (same clock and window as LiveCursorsTests).
@MainActor
@Suite struct RoomCursorBridgeTests {
    final class Sent {
        var frames: [[String: Any]] = []
    }

    static let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    /// Starts a share the way LiveSurfaceShareController does: the reporter, then the port, then connectShare.
    static func share(_ day: LiveCursorsTests.Day, surface: CGRect = screen) -> (port: LiveCursorRoomPort, sent: Sent) {
        let sent = Sent()
        let reporter = RoomItemReporter(roomID: "room-1") { sent.frames.append($0) }
        reporter.startSharing(SharedSurface(surfaceID: "s1", origin: surface.origin, size: surface.size))
        let port = LiveCursorRoomPort(cursors: day.cursors, you: "alex", peerName: { $0 == "friend-7" ? "Sam" : nil })
        port.connectShare(reporter)
        return (port, sent)
    }

    static func friend(_ id: String, person: Bool, name: String?, at tip: CGPoint, did: [String: Any]? = nil, gone: Bool = false) -> RoomCursorFrame {
        var data: [String: Any] = [
            "room_id": "room-1", "whose": "friend-7", "id": id, "is_person": person,
            "colour": "#7CFF6B", "tip": ["x": Double(tip.x), "y": Double(tip.y)],
            "state": "speaking", "say": "Drafting", "gone": gone,
        ]
        if let name { data["name"] = name }
        if let did { data["did"] = did }
        return RoomCursorFrame(data)!
    }

    static func actorID(_ frame: [String: Any]) -> String? {
        (frame["event"] as? [String: Any])?["actor_id"] as? String
    }

    @Test func anOwnersAICursorIsSentAtItsPlaceOnTheSharedScreen() throws {
        let day = try LiveCursorsTests.Day()
        let (_, sent) = Self.share(day)
        day.hear(LiveCursorsTests.Day.row("Ada"))
        day.pass(0.5)
        let ada = try #require(day["Ada"])
        let event = try #require(sent.frames.last?["event"] as? [String: Any])
        #expect(event["actor_id"] as? String == "chat-Ada")
        #expect(event["actor_kind"] as? String == "ai")
        #expect(event["state"] != nil, "an AI's cursor carries its state")
        let u = try #require(event["u"] as? Double)
        let v = try #require(event["v"] as? Double)
        #expect(abs(u - Double(ada.place.tip.x / 1600)) < 0.002)
        #expect(abs(v - Double(ada.place.tip.y / 1000)) < 0.002)
    }

    @Test func yourOwnCursorGoesOutAsYouWhenItWavesAtFriends() throws {
        let day = try LiveCursorsTests.Day([])
        let (_, sent) = Self.share(day)
        day.pointer = CGPoint(x: 800, y: 500)
        day.cursors.yours = "Alex"
        day.pass(0.2)
        #expect(sent.frames.isEmpty, "until then it is only for you")
        day.cursors.yours(does: "waves", now: day.now)
        day.pass(0.2)
        let event = try #require(sent.frames.last?["event"] as? [String: Any])
        #expect(event["actor_id"] as? String == "alex" && event["actor_kind"] as? String == "person")
        #expect(event["u"] as? Double == 0.5 && event["v"] as? Double == 0.5)
        #expect((event["did"] as? [String: Any])?["what"] as? String == "waves")
        day.cursors.yours = nil
        day.pass(0.1)
        #expect((sent.frames.last?["event"] as? [String: Any])?["gone"] as? Bool == true)
    }

    @Test func aFriendsCursorShowsOnThisScreenAtItsPlace() throws {
        let day = try LiveCursorsTests.Day()
        let (port, _) = Self.share(day)
        port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: 412.5, y: 96)))
        day.pass(1)
        let cursor = try #require(day.cursors.shown.first { $0.whose == "friend-7" })
        #expect(abs(cursor.place.tip.x - 412.5) < 2)
        #expect(abs(cursor.place.tip.y - 96) < 2)
    }

    @Test func aClickOnTheSharedScreenGoesOutWithTheCursor() throws {
        let day = try LiveCursorsTests.Day()
        let (_, sent) = Self.share(day)
        day.hear(LiveCursorsTests.Day.row("Ada"))
        day.pass(1)
        day.act("Ada", 400, 300)
        day.pass(1.5)
        let event = try #require(sent.frames.last?["event"] as? [String: Any])
        let did = try #require(CursorDid(event["did"]))
        #expect(did.what == "clicks" && did.run == 1)
    }

    @Test func aFriendsCursorClicksHereTooAndComesWithoutItWhenThatIsWrong() throws {
        let day = try LiveCursorsTests.Day()
        let (port, _) = Self.share(day)
        func show(_ x: CGFloat, _ did: [String: Any]?) {
            port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: x, y: 96), did: did))
            day.pass(1)
        }
        show(400, nil)
        let ava = try #require(day.cursors.shown.first { $0.whose == "friend-7" })
        let wrong: [[String: Any]] = [["what": 7, "run": 3], ["what": "clicks", "run": -1], ["what": String(repeating: "a", count: 25), "run": 3]]
        for (number, did) in wrong.enumerated() {
            let x = CGFloat(500 + 100 * number)
            show(x, did)
            #expect(abs(ava.place.tip.x - x) < 2 && ava.arrow == nil && ava.clicks == 0)
        }
        show(400, ["what": "clicks", "run": 3])
        #expect(ava.clicks == 1)
        show(500, ["what": "clicks", "run": 3])
        #expect(ava.clicks == 1, "said again, it is still the same click")
    }

    @Test func aFriendsCursorIsNeverSentBackOut() throws {
        let day = try LiveCursorsTests.Day()
        let (port, sent) = Self.share(day)
        day.hear(LiveCursorsTests.Day.row("Ada"))
        port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: 412.5, y: 96)))
        port.showFriendCursor(Self.friend("person-1", person: true, name: nil, at: CGPoint(x: 300, y: 200)))
        day.pass(1)
        #expect(!sent.frames.isEmpty, "the owner's own AI is sent")
        #expect(sent.frames.allSatisfy { Self.actorID($0) == "chat-Ada" }, "nothing a friend shows goes back out")
    }

    @Test func aFriendsGoneFrameTakesTheCursorAway() throws {
        let day = try LiveCursorsTests.Day()
        let (port, _) = Self.share(day)
        port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: 412.5, y: 96)))
        day.pass(1)
        #expect(day.cursors.shown.contains { $0.whose == "friend-7" })
        port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: 412.5, y: 96), gone: true))
        day.pass(1)
        #expect(!day.cursors.shown.contains { $0.whose == "friend-7" })
    }

    @Test func stoppingTheShareRemovesFriendsAndSendsNothingMore() throws {
        let day = try LiveCursorsTests.Day()
        let (port, sent) = Self.share(day)
        port.showFriendCursor(Self.friend("ai-2", person: false, name: "Ava", at: CGPoint(x: 412.5, y: 96)))
        day.hear(LiveCursorsTests.Day.row("Ada"))
        day.pass(0.5)
        #expect(day.cursors.shown.contains { $0.whose == "friend-7" })
        port.disconnectShare()
        port.forgetFriend(nil)
        let before = sent.frames.count
        day.pass(1)
        #expect(!day.cursors.shown.contains { $0.whose == "friend-7" }, "a friend's cursor is gone when sharing stops")
        #expect(sent.frames.count == before, "nothing more is sent once sharing stops")
    }
}
