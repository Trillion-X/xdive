import Foundation
import XCTest
@testable import XdiveRoomKit

final class RoomMessagePartsTests: XCTestCase {
    /// The repository root, from this file's path: app/Tests/XdiveRoomKitTests/<this file>.
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func jsonObject(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The same numbers as the page's test reads: starting-rows.json's `parts` and `limits.message_bytes`.
    func testTheNumbersAreTheSharedParts() throws {
        let rows = try jsonObject(repoRoot.appendingPathComponent("crates/xdive-room/read-data/starting-rows.json"))
        let parts = try XCTUnwrap(rows["parts"] as? [String: Any])
        XCTAssertEqual(RoomParts.channelSafeBytes, parts["channel_safe_bytes"] as? Int)
        XCTAssertEqual(RoomParts.partMaxCount, parts["part_max_count"] as? Int)
        XCTAssertEqual(RoomParts.joinMaxUnfinished, parts["join_max_unfinished"] as? Int)
        XCTAssertEqual(RoomParts.joinMaxBytes, parts["join_max_bytes"] as? Int)
        XCTAssertEqual(RoomParts.joinTimeoutMS, parts["join_timeout_ms"] as? Int)
        let messageBytes = try XCTUnwrap((rows["limits"] as? [String: Any])?["message_bytes"] as? Int)
        XCTAssertEqual(RoomParts.maxWireChars, 4 * ((messageBytes + 16 + 2) / 3) + 1024, "the wire cap is worked out from message_bytes")
    }

    /// A 60-second line of 3,600 points as the wire string sends it: long enough to need splitting.
    private func sixtySecondWire() -> String {
        let points = (0..<3600).map { i -> String in
            let f = Double(i) / 3599
            return "{\"u\":\(0.1 + 0.8 * f),\"v\":\(0.5 + 0.3 * sin(f * .pi * 6))}"
        }
        return "{\"encrypted\":true,\"envelope\":{\"ct_b64\":\"\(points.joined(separator: ","))\"}}"
    }

    func testASixtySecondLineSplitsIntoSafeFramesAndJoinsWholeInOrderAndReversed() {
        let wire = sixtySecondWire()
        XCTAssertGreaterThan(wire.utf8.count, RoomParts.channelSafeBytes)
        let frames = RoomParts.split(wire, id: "line-1")
        XCTAssertGreaterThan(frames.count, 1)
        for frame in frames {
            XCTAssertLessThanOrEqual(frame.utf8.count, 16_384, "a frame is too big for one safe message")
        }
        for order in [frames, Array(frames.reversed())] {
            let joiner = RoomPartsJoiner()
            var whole: String?
            for frame in order {
                if case let .whole(joined) = joiner.accept(frame, at: 0) { whole = joined }
            }
            XCTAssertEqual(whole, wire)
            XCTAssertEqual(joiner.pendingCount, 0)
        }
    }

    /// The browser's own 60-second line (room-e2ee-browser.json, sealed by Node): it splits and joins back exactly.
    func testTheBrowsersSixtySecondWireSplitsAndJoinsExactly() throws {
        let fixture = try jsonObject(repoRoot.appendingPathComponent("tools/share-live-screens-and-surfaces/do-work/rust/tests/data/room-e2ee-browser.json"))
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])
        let wire = try XCTUnwrap(cases.first { ($0["name"] as? String) == "60-second line from a friend (node)" }?["wire"] as? String)
        let joiner = RoomPartsJoiner()
        var whole: String?
        for frame in RoomParts.split(wire, id: "node-60s") {
            if case let .whole(joined) = joiner.accept(frame, at: 0) { whole = joined }
        }
        XCTAssertEqual(whole, wire)
    }

    func testCharactersAreNeverCutInHalf() {
        let wire = "{\"t\":\"" + String(repeating: "👨\u{200D}👩\u{200D}👧\u{200D}👦مرحبا नमस्ते", count: 900) + "\"}"
        let joiner = RoomPartsJoiner()
        var whole: String?
        for frame in RoomParts.split(wire, id: "emoji") {
            if case let .whole(joined) = joiner.accept(frame, at: 0) { whole = joined }
        }
        XCTAssertEqual(whole, wire)
    }

    func testAMessageThatFitsIsItsOwnFrame() {
        let small = "{\"encrypted\":true}"
        XCTAssertEqual(RoomParts.split(small, id: "x"), [small])
        XCTAssertEqual(RoomPartsJoiner().accept(small, at: 0), .whole(small))
    }

    private func frame(_ id: String, _ i: Int, _ n: Int, _ data: String) -> String {
        "{\"chunk\":{\"id\":\"\(id)\",\"i\":\(i),\"n\":\(n)},\"data\":\"\(data)\"}"
    }

    func testTheJoinerRefusesMoreThanItsLimitsAndDropsWhatWaitsTooLong() {
        let joiner = RoomPartsJoiner()
        for k in 0..<RoomParts.joinMaxUnfinished {
            XCTAssertEqual(joiner.accept(frame("m\(k)", 0, 2, "x"), at: 0), .partial)
        }
        XCTAssertEqual(joiner.pendingCount, RoomParts.joinMaxUnfinished)
        XCTAssertEqual(joiner.accept(frame("extra", 0, 2, "a"), at: 0), .rejected, "a fifth unfinished message")
        XCTAssertEqual(joiner.accept(frame("m0", 5, 2, "x"), at: 0), .rejected, "a part past its count")
        XCTAssertEqual(joiner.accept(frame("m0", 0, 1000, "x"), at: 0), .rejected, "too many parts")
        XCTAssertEqual(joiner.accept(frame("m0", 0, 2, "x"), at: 0), .rejected, "the same part twice")
        // Ten seconds later the unfinished messages are gone, and their bytes with them.
        XCTAssertEqual(joiner.accept(frame("late", 0, 2, "y"), at: Double(RoomParts.joinTimeoutMS)), .partial)
        XCTAssertEqual(joiner.pendingCount, 1)
        XCTAssertEqual(joiner.pendingByteCount, 1)
    }

    func testAMessageLongerThanTheWireCapIsDroppedAsItGrows() {
        let joiner = RoomPartsJoiner()
        let big = String(repeating: "y", count: RoomParts.maxWireChars)
        XCTAssertEqual(joiner.accept(frame("huge", 0, 2, big), at: 0), .partial)
        XCTAssertEqual(joiner.accept(frame("huge", 1, 2, "z"), at: 0), .rejected)
        XCTAssertEqual(joiner.pendingCount, 0)
    }
}
