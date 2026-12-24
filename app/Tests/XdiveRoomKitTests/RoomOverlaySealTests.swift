import Foundation
import XCTest
@testable import XdiveCore
@testable import XdiveRoomKit

// The envelope below was made by the page's own envelope code (test/fixtures/sealed-stroke.json in
// tools/share-live-screens-and-surfaces). The key is a test key of 0x42 bytes, not a key of any room.
final class RoomOverlaySealTests: XCTestCase {
    private let fixtureRoom = "room-swift-fixture"
    private let fixtureKey = Data(repeating: 0x42, count: 32)
    private let fixtureEnvelope = RoomDataSeal.Envelope(
        v: 1,
        alg: "A256GCM",
        room_id: "room-swift-fixture",
        surface_id: "screen-1",
        actor_id: "maya-phone",
        seq: 7,
        content_type: "application/json",
        iv_b64: "jh4VHQAAAAAAAAAH",
        ct_b64: "Q8W4i4HQ6hgZ911bW3WKkI73RApnmfBT5KLPN_3WVHyxM51gnuH-FRAlqyWehVj_zKBgWW1LiAFOHYzGCLx7ecUkIszWRFRH8N0BdM0_b9whHePdQ7LTG8xgYJxNwVBawSMdX30dw6SKsHMdLm0SElQ6jREnidsv1EcPva4o9QUrZhfA76OIuGvqBlAYattH5IdgX7PBy1Snk5bULyv8RQ0LdX_UClarvX-KM5Y7c2x119d_1LZ7jYu31IUZZJV0NaLNazwcQkMFC2dsWp4aoUC6PaiZcTSXQozAMspNuNvFWhhCsHwA2Ei8bMwTF-iTlt_pyZ7reWo"
    )

    private func stroke() throws -> SpatialStroke {
        let json = ##"{"id":"11111111-2222-4333-8444-555555555555","actor_id":"maya-phone","surface_id":"screen-1","color_css":"#00aaff","line_width_norm":0.008,"points":[{"x":0.25,"y":0.5},{"x":0.5,"y":0.4},{"x":0.75,"y":0.5}],"pinned":false,"created_at_ms":1}"##
        return try JSONDecoder().decode(SpatialStroke.self, from: Data(json.utf8))
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testFixtureFromThePageOpensWithTheFieldsTheAppReads() throws {
        let plain = try RoomDataSeal.open(fixtureEnvelope, keyData: fixtureKey, roomID: fixtureRoom)
        let message = try object(plain)
        XCTAssertEqual(message["type"] as? String, "overlay.event")
        let event = try XCTUnwrap(message["event"] as? [String: Any])
        XCTAssertEqual(event["kind"] as? String, "stroke")
        XCTAssertEqual(event["item_id"] as? String, "6F1D2C3B-0000-4000-8000-000000000001")
        let points = try XCTUnwrap(event["points"] as? [[String: Double]])
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points[1]["u"], 0.5)
        XCTAssertEqual(points[1]["v"], 0.4)
    }

    func testFixtureDoesNotOpenWithAnotherKey() {
        XCTAssertThrowsError(try RoomDataSeal.open(fixtureEnvelope, keyData: Data(repeating: 0x43, count: 32), roomID: fixtureRoom)) { error in
            XCTAssertEqual(error as? RoomDataSeal.Failure, .openFailed)
        }
    }

    func testStrokeSealedByTheAppOpensAndCarriesNoPlainPoints() throws {
        let event = RoomOverlaySeal.strokeEvent(try stroke(), actorID: "maya-phone")
        let body = try RoomOverlaySeal.sealedBody(event: event, surfaceID: "screen-1", actorID: "maya-phone", keyData: fixtureKey, roomID: fixtureRoom, seq: 1)
        let outer = try object(body)
        XCTAssertEqual(outer["kind"] as? String, "sl_event")
        XCTAssertEqual(outer["surface_id"] as? String, "screen-1")
        XCTAssertNil(outer["points"], "no plain points leave the app")
        let envelopeData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(outer["e2ee_envelope"]))
        let envelope = try JSONDecoder().decode(RoomDataSeal.Envelope.self, from: envelopeData)
        let plain = try RoomDataSeal.open(envelope, keyData: fixtureKey, roomID: fixtureRoom)
        let message = try object(plain)
        XCTAssertEqual(message["type"] as? String, "overlay.event")
        let opened = try XCTUnwrap(message["event"] as? [String: Any])
        XCTAssertEqual(opened["kind"] as? String, "stroke")
        XCTAssertEqual(opened["actor_id"] as? String, "maya-phone")
        XCTAssertEqual(opened["color"] as? String, "#00aaff")
        XCTAssertEqual((opened["points"] as? [[String: Double]])?.count, 3)
    }

    func testPingIsSentAsACursorAtItsPoint() throws {
        let json = #"{"id":"p1","actor_id":"maya-phone","surface_id":"screen-1","point":{"x":0.3,"y":0.4},"color_css":null,"created_at_ms":1}"#
        let ping = try JSONDecoder().decode(PointPing.self, from: Data(json.utf8))
        let event = RoomOverlaySeal.pingEvent(ping, actorID: "maya-phone")
        XCTAssertEqual(event["kind"] as? String, "cursor")
        XCTAssertEqual(event["u"] as? Double, 0.3)
        XCTAssertEqual(event["v"] as? Double, 0.4)
    }

    func testKeyOfTheWrongLengthIsRefused() {
        XCTAssertThrowsError(try RoomDataSeal.seal(Data("x".utf8), keyData: Data(repeating: 0x42, count: 16), roomID: fixtureRoom, surfaceID: "s", actorID: "a", seq: 1)) { error in
            XCTAssertEqual(error as? RoomDataSeal.Failure, .invalidKey)
        }
    }

    func testActorIDIsReadFromTheTokenPayload() {
        let payload = Data(#"{"actor_id":"maya-phone","acl_mode":"draw"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(RoomOverlaySeal.actorID(fromBearerToken: "head.\(payload).sig"), "maya-phone")
        XCTAssertNil(RoomOverlaySeal.actorID(fromBearerToken: "not-a-token"))
    }
}
