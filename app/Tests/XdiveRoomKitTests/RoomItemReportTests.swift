import CoreGraphics
import XCTest
@testable import XdiveRoomKit

final class RoomItemReportTests: XCTestCase {
    private final class Sent {
        var frames: [[String: Any]] = []
    }

    private let shared = SharedSurface(surfaceID: "s1", origin: CGPoint(x: 100, y: 50), size: CGSize(width: 800, height: 400))

    private func reporter(_ sent: Sent, sharing: Bool = true) -> RoomItemReporter {
        let r = RoomItemReporter(roomID: "room-1") { sent.frames.append($0) }
        if sharing { r.startSharing(shared) }
        return r
    }

    private func event(_ frame: [String: Any]) -> [String: Any] {
        frame["event"] as? [String: Any] ?? [:]
    }

    func testNoShareMeansNothingIsBuiltOrSent() {
        let sent = Sent()
        let r = reporter(sent, sharing: false)
        r.report(.circle(itemID: "c", actorID: "owner", actorKind: "person", centre: CGPoint(x: 300, y: 200), radius: 20, colour: nil), madeBy: .owner)
        r.report(.cursor(actorID: "owner", actorKind: "person", at: CGPoint(x: 300, y: 200), name: "Nora", colour: "#00E5FF", state: nil, say: nil), madeBy: .owner)
        XCTAssertTrue(sent.frames.isEmpty)
        XCTAssertFalse(r.isSharing)
    }

    func testAFriendsItemIsNeverSentEvenWithAnOwnerLookingId() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.circle(itemID: "owner-1", actorID: "friend", actorKind: "person", centre: CGPoint(x: 300, y: 200), radius: 20, colour: nil), madeBy: .friend)
        r.report(.erase(itemID: "owner-1", actorID: "friend", actorKind: "person", at: CGPoint(x: 300, y: 200)), madeBy: .friend)
        r.report(.cursor(actorID: "friend", actorKind: "person", at: CGPoint(x: 300, y: 200), name: "Sam", colour: "#FF0000", state: nil, say: nil), madeBy: .friend)
        XCTAssertTrue(sent.frames.isEmpty)
    }

    func testADrawingOnTheSharedSurfaceIsSentWithItsSurfaceCoordinates() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.circle(itemID: "c1", actorID: "ai-1", actorKind: "ai", centre: CGPoint(x: 500, y: 250), radius: 40, colour: "#00E5FF"), madeBy: .owner)
        XCTAssertEqual(sent.frames.count, 1)
        let e = event(sent.frames[0])
        XCTAssertEqual(sent.frames[0]["origin"] as? String, "owner")
        XCTAssertEqual(sent.frames[0]["room_id"] as? String, "room-1")
        XCTAssertEqual(e["kind"] as? String, "circle")
        XCTAssertEqual(e["surface_id"] as? String, "s1")
        XCTAssertEqual(e["item_id"] as? String, "c1")
        XCTAssertEqual(e["u"] as? Double, 0.5)
        XCTAssertEqual(e["v"] as? Double, 0.5)
        XCTAssertEqual(e["radius_norm"] as? Double, 40.0 / 400.0)
        XCTAssertEqual(e["color"] as? String, "#00E5FF")
    }

    func testAnItemOutsideTheSharedSurfaceIsNotSent() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.circle(itemID: "out", actorID: "ai-1", actorKind: "ai", centre: CGPoint(x: 50, y: 250), radius: 5, colour: nil), madeBy: .owner)
        r.report(.stroke(itemID: "half", actorID: "ai-1", actorKind: "ai", points: [CGPoint(x: 200, y: 100), CGPoint(x: 950, y: 100)], colour: nil), madeBy: .owner)
        XCTAssertTrue(sent.frames.isEmpty)
    }

    func testASixtySecondLineIsSentWhole() {
        let sent = Sent()
        let r = reporter(sent)
        let points = (0..<3600).map { i -> CGPoint in
            let f = CGFloat(i) / 3599
            return CGPoint(x: 100 + 800 * f, y: 250 + 100 * sin(f * .pi * 6))
        }
        r.report(.stroke(itemID: "long", actorID: "ai-1", actorKind: "ai", points: points, colour: nil), madeBy: .owner)
        XCTAssertEqual(sent.frames.count, 1)
        let pts = event(sent.frames[0])["points"] as? [[String: Double]]
        XCTAssertEqual(pts?.count, 3600, "no point may be dropped")
        XCTAssertEqual(pts?.first?["u"], 0)
        XCTAssertEqual(pts?.last?["u"], 1)
    }

    func testAnAIsCursorCarriesItsNameStateAndSayAndAPersonsOnlyItsName() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.cursor(actorID: "ai-1", actorKind: "ai", at: CGPoint(x: 300, y: 200), name: "Claude", colour: "#00E5FF", state: "working", say: "Reading the file"), madeBy: .owner)
        r.report(.cursor(actorID: "owner", actorKind: "person", at: CGPoint(x: 310, y: 200), name: "Nora", colour: "#FFAA00", state: "working", say: "should not go out"), madeBy: .owner)
        let ai = event(sent.frames[0])
        XCTAssertEqual(ai["name"] as? String, "Claude")
        XCTAssertEqual(ai["state"] as? String, "working")
        XCTAssertEqual(ai["say"] as? String, "Reading the file")
        let person = event(sent.frames[1])
        XCTAssertEqual(person["name"] as? String, "Nora")
        XCTAssertNil(person["state"])
        XCTAssertNil(person["say"], "a person's pointer carries no state or words")
    }

    func testAClickSendsItsPositionAndNothingThatIsTyped() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.cursor(actorID: "ai-1", actorKind: "person", at: CGPoint(x: 300, y: 200), name: "Claude", colour: "#00E5FF", state: nil, say: nil), madeBy: .owner)
        let keys = Set(event(sent.frames[0]).keys)
        XCTAssertFalse(keys.contains("label"))
        XCTAssertFalse(keys.contains("text"))
        XCTAssertFalse(keys.contains("title"))
    }

    func testAGoneCursorSaysSo() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(pointer(x: 300), madeBy: .owner)
        r.report(.cursorGone(actorID: "ai-1", actorKind: "ai"), madeBy: .owner)
        XCTAssertEqual(sent.frames.count, 2)
        XCTAssertEqual(event(sent.frames[1])["gone"] as? Bool, true)
    }

    private func pointer(x: CGFloat) -> ShownItem {
        .cursor(actorID: "ai-1", actorKind: "ai", at: CGPoint(x: x, y: 200), name: "Claude", colour: "#00E5FF", state: "working", say: nil)
    }

    func testACursorThatLeavesTheSharedWindowIsTakenAwayOnceAndComesBack() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(pointer(x: 300), madeBy: .owner)
        r.report(pointer(x: 20), madeBy: .owner)
        r.report(pointer(x: 10), madeBy: .owner)
        XCTAssertEqual(sent.frames.count, 2, "said once, not for every move outside")
        XCTAssertEqual(event(sent.frames[1])["gone"] as? Bool, true)
        XCTAssertNil(event(sent.frames[1])["u"], "where it went outside the window stays private")
        r.report(pointer(x: 300), madeBy: .owner)
        XCTAssertEqual(event(sent.frames[2])["u"] as? Double, 0.25)
    }

    func testAStillCursorFollowsTheWindow() {
        let sent = Sent()
        let r = reporter(sent, sharing: false)
        r.startSharing(SharedSurface(surfaceID: "s1", origin: .zero, size: .zero))
        r.report(pointer(x: 300), madeBy: .owner)
        XCTAssertTrue(sent.frames.isEmpty, "the window's place is not known yet")
        r.surfaceMoved(to: shared.origin, size: shared.size)
        XCTAssertEqual(event(sent.frames[0])["u"] as? Double, 0.25)
        r.surfaceMoved(to: CGPoint(x: 200, y: 50), size: shared.size)
        XCTAssertEqual(event(sent.frames[1])["u"] as? Double, 0.125)
        r.surfaceMoved(to: CGPoint(x: 200, y: 50), size: shared.size)
        XCTAssertEqual(sent.frames.count, 2, "nothing changed, so nothing is sent")
        r.surfaceMoved(to: CGPoint(x: 400, y: 50), size: shared.size)
        XCTAssertEqual(event(sent.frames[2])["gone"] as? Bool, true)
    }

    func testAnEraseGoesEvenWhenTheItemIsNowOutside() {
        let sent = Sent()
        reporter(sent).report(.erase(itemID: "c1", actorID: "owner", actorKind: "person", at: CGPoint(x: 5, y: 5)), madeBy: .owner)
        XCTAssertEqual(event(sent.frames[0])["item_id"] as? String, "c1")
    }

    func testAStickersWordsGoOut() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.label(itemID: "st1", actorID: "owner", actorKind: "person", at: CGPoint(x: 300, y: 200), text: "Ship it 👨\u{200D}👩\u{200D}👧", colour: nil), madeBy: .owner)
        XCTAssertEqual(event(sent.frames[0])["text"] as? String, "Ship it 👨\u{200D}👩\u{200D}👧")
        XCTAssertEqual(event(sent.frames[0])["kind"] as? String, "label")
    }

    func testEraseAndClearAreSent() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.erase(itemID: "c1", actorID: "owner", actorKind: "person", at: CGPoint(x: 300, y: 200)), madeBy: .owner)
        r.report(.clear(actorID: "owner", actorKind: "person"), madeBy: .owner)
        XCTAssertEqual(event(sent.frames[0])["kind"] as? String, "erase")
        XCTAssertEqual(event(sent.frames[0])["item_id"] as? String, "c1")
        XCTAssertEqual(event(sent.frames[1])["kind"] as? String, "clear")
    }

    func testStoppingTheShareSendsNothingMore() {
        let sent = Sent()
        let r = reporter(sent)
        r.stopSharing()
        r.report(.circle(itemID: "c", actorID: "ai-1", actorKind: "ai", centre: CGPoint(x: 300, y: 200), radius: 5, colour: nil), madeBy: .owner)
        XCTAssertTrue(sent.frames.isEmpty)
    }

    func testAFriendCursorFrameIsReadWithItsCheckedFriend() {
        let data: [String: Any] = [
            "room_id": "room-1", "whose": "friend-7", "id": "ai-2", "name": "Ava", "is_person": false,
            "colour": "#7CFF6B", "tip": ["x": 412.5, "y": 96.0], "state": "speaking", "say": "Drafting", "gone": false,
        ]
        let frame = RoomCursorFrame(data)
        XCTAssertEqual(frame?.whose, "friend-7")
        XCTAssertEqual(frame?.tip, CGPoint(x: 412.5, y: 96))
        XCTAssertEqual(frame?.gone, false)
    }

    func testWhatACursorDidGoesOutWithItAndIsReadAgain() throws {
        let sent = Sent()
        let r = reporter(sent)
        let did = try XCTUnwrap(CursorDid(["what": "needs-you", "run": 3] as [String: Any]))
        r.report(.cursor(actorID: "ai-1", actorKind: "ai", at: CGPoint(x: 300, y: 200), name: "Claude", colour: "#00E5FF", state: nil, say: nil, did: did), madeBy: .owner)
        r.report(pointer(x: 300), madeBy: .owner)
        // Through JSON, as it travels: numbers and true look alike there.
        let wire = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: event(sent.frames[0]))) as? [String: Any]
        XCTAssertEqual(CursorDid(wire?["did"]), did)
        XCTAssertNil(event(sent.frames[1])["did"], "it did nothing")
    }

    func testAFriendCursorFrameSaysWhatItDidAndComesWithoutItWhenThatIsWrong() throws {
        func frame(_ did: Any) throws -> RoomCursorFrame? {
            let data = try JSONSerialization.data(withJSONObject: [
                "room_id": "room-1", "whose": "friend-7", "id": "ai-2", "name": "Ava", "is_person": false,
                "colour": "#7CFF6B", "tip": ["x": 412.5, "y": 96.0], "state": "idle", "say": "", "did": did, "gone": false,
            ] as [String: Any])
            return RoomCursorFrame(try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
        }
        let good = try XCTUnwrap(frame(["what": "waves", "run": 1] as [String: Any]))
        XCTAssertEqual(good.did?.what, "waves")
        XCTAssertEqual(good.did?.run, 1)
        let wrongs: [[String: Any]] = [
            ["what": 7, "run": 3], ["what": "waves", "run": -1], ["what": String(repeating: "a", count: 25), "run": 3],
            ["what": "", "run": 3], ["what": "Waves!", "run": 3], ["what": "waves", "run": 1_000_000_001],
            ["what": "waves", "run": 1.5], ["what": "waves", "run": true], ["what": "waves"],
        ]
        for wrong in wrongs as [Any] + ["waves", NSNull()] {
            let shown = try XCTUnwrap(frame(wrong), "the cursor always arrives: \(wrong)")
            XCTAssertNil(shown.did, "\(wrong)")
        }
    }

    func testAFriendCursorFrameWithABadColourOrPlaceIsRefused() {
        let base: [String: Any] = [
            "room_id": "room-1", "whose": "friend-7", "id": "ai-2", "name": "Ava", "is_person": false,
            "colour": "#7CFF6B", "tip": ["x": 1.0, "y": 2.0], "state": "idle", "say": "",
        ]
        var newState = base
        newState["state"] = "sleeping"
        XCTAssertNotNil(RoomCursorFrame(newState), "a state from a newer app still shows the cursor")
        var badColour = base
        badColour["colour"] = "red"
        XCTAssertNil(RoomCursorFrame(badColour))
        var badTip = base
        badTip["tip"] = ["x": Double.nan, "y": 2.0]
        XCTAssertNil(RoomCursorFrame(badTip))
    }

    /// Today's behaviour, pinned: a stroke already sent is not sent again when the window moves. Friends keep it where
    /// it was sent (in the window's own 0 to 1 place then); only what is drawn after the move uses the new place.
    func testAStrokeSentBeforeTheWindowMovedIsNotSentAgain() {
        let sent = Sent()
        let r = reporter(sent)
        r.report(.stroke(itemID: "s1", actorID: "owner", actorKind: "person", points: [CGPoint(x: 300, y: 200), CGPoint(x: 400, y: 200)], colour: nil), madeBy: .owner)
        r.surfaceMoved(to: CGPoint(x: 200, y: 50), size: shared.size)
        XCTAssertEqual(sent.frames.count, 1)
        XCTAssertEqual(event(sent.frames[0])["points"] as? [[String: Double]], [["u": 0.25, "v": 0.375], ["u": 0.375, "v": 0.375]])
    }

    /// Timing only, printed: the reporter's build of a 60-second line (3,600 points) and its JSON. This is not an overlay draw.
    func testTheTimingOfA60SecondLineThroughTheReporter() throws {
        let sent = Sent()
        let r = reporter(sent)
        let points = (0..<3600).map { i -> CGPoint in
            let f = CGFloat(i) / 3599
            return CGPoint(x: 100 + 800 * f, y: 250 + 100 * sin(f * .pi * 6))
        }
        let start = Date()
        r.report(.stroke(itemID: "long", actorID: "ai-1", actorKind: "ai", points: points, colour: nil), madeBy: .owner)
        let built = Date().timeIntervalSince(start) * 1000
        let json = try JSONSerialization.data(withJSONObject: sent.frames[0])
        let encoded = Date().timeIntervalSince(start) * 1000 - built
        print("TIMING 3600-point stroke: reporter \(built) ms, JSON \(json.count) bytes at \(encoded) ms")
        XCTAssertEqual(sent.frames.count, 1)
    }
}
