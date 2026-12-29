import Foundation
import XCTest
import FluidAudio
@testable import xdive_voice

final class OutputTests: XCTestCase {
    func testMalformedSelectionsAndStaleAutomaticTarget() throws {
        for body: [String: Any] in [["user_pinned": true], ["user_pinned": true, "target_uid": NSNull()],
                                   ["target_uid": " "], ["target_uid": 3], ["user_pinned": 1]] {
            XCTAssertThrowsError(try Selection(body)) { XCTAssertEqual(($0 as? Refusal)?.status, 400) }
        }
        XCTAssertTrue(try Selection(["target_uid": "speaker"]).conflicts(with: "ear"))
        XCTAssertTrue(try Selection(["target_uid": NSNull()]).conflicts(with: "ear"))
        XCTAssertFalse(try Selection(["target_uid": "speaker", "user_pinned": true]).conflicts(with: "ear"))
        XCTAssertFalse(try Selection([:]).conflicts(with: "ear"))
    }

    func testRealInventoryHasNullableTelemetryAndStableUIDs() throws {
        let player = Player(muted: true)
        let status = player.status(devices: true)
        let rows = try XCTUnwrap(status["devices"] as? [[String: Any]])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(status))
        for row in rows {
            for key in ["device_uid", "device_name", "device_id", "transport", "route_kind", "sink_class",
                        "is_default", "alive", "system_muted", "system_volume", "sample_rate_hz",
                        "channel_count", "is_virtual", "may_be_private", "output_latency_ms"] {
                XCTAssertNotNil(row[key], key)
            }
            if row["alive"] as? Bool == true {
                let uid = try XCTUnwrap(row["device_uid"] as? String)
                try player.pin(uid)
                XCTAssertEqual(player.status(devices: false)["target_uid"] as? String, uid)
                XCTAssertThrowsError(try player.pin("nonexistent-xdive-test-device"))
                XCTAssertEqual(player.status(devices: false)["target_uid"] as? String, uid)
                XCTAssertFalse(player.begin(volume: 1, whileListening: false, selection: try Selection(["target_uid": "stale"]), stopped: false))
                let conflict = try decode(player.receipt(voice: "test"))
                XCTAssertEqual(conflict["error_code"] as? String, "sticky_pin_conflict")
                try player.pin(nil)
                XCTAssertTrue(player.status(devices: false)["target_uid"] is NSNull)
            }
        }
    }

    func testDisconnectAndCaptureAreRefused() {
        let room: [String: Any] = ["alive": true, "device_uid": "room", "is_virtual": false]
        let capture: [String: Any] = ["alive": true, "device_uid": "virtual", "is_virtual": true]
        XCTAssertFalse(OutputDevice.permits(room, target: "ear", allowVirtual: true))
        XCTAssertFalse(OutputDevice.permits(nil, target: "ear", allowVirtual: true))
        XCTAssertFalse(OutputDevice.permits(capture, target: nil, allowVirtual: false))
        XCTAssertTrue(OutputDevice.permits(room, target: nil, allowVirtual: false))
        XCTAssertTrue(OutputDevice.permits(capture, target: "virtual", allowVirtual: true))
    }

    private func decode(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testReceiptRequiresPositiveEvidence() throws {
        var r = PlaybackReceipt(volume: 0.5)
        r.expected = 120
        r.rendered = 120
        r.route = ["alive": true, "system_muted": NSNull(), "system_volume": NSNull(), "device_uid": "ear"]
        func body() throws -> [String: Any] { try decode(r.data(voice: "test", muted: false, target: "ear")) }
        XCTAssertEqual(try body()["audible_reason"] as? String, "mute_state_unknown")
        r.route?["system_muted"] = false
        XCTAssertEqual(try body()["audible_reason"] as? String, "volume_state_unknown")
        r.route?["system_volume"] = 0.5
        XCTAssertEqual(try body()["audible"] as? Bool, true)
        XCTAssertEqual(try body()["effective_volume"] as? Double, 0.25)
        r.interrupted = "device_disconnect"
        r.error = "target_unavailable"
        r.changed = true
        XCTAssertEqual(try body()["audible"] as? Bool, false)
        XCTAssertEqual(try body()["route_changed_mid_utterance"] as? Bool, true)
        XCTAssertEqual(try body()["interrupted_by"] as? String, "device_disconnect")
    }

    func testMutedForAWhileIsNotHeardThoughTheMacIsLoudAtTheEnd() throws {
        var r = PlaybackReceipt()
        r.expected = 120
        for muted in [true, false, false] {
            r.see(["alive": true, "system_muted": muted, "system_volume": Float(0.5), "device_uid": "room"])
            r.hear(40)
        }
        let body = try decode(r.data(voice: "test", muted: false, target: nil))
        XCTAssertEqual(body["silenced_frames"] as? Int, 40)
        XCTAssertEqual(body["audible_reason"] as? String, "system_muted")
        XCTAssertEqual(body["route_changed_mid_utterance"] as? Bool, false)
    }

    func testFailureBeforeFirstSampleReportsZeroFrames() throws {
        let player = Player(muted: true)
        XCTAssertTrue(player.begin(volume: 1, whileListening: false, selection: try Selection([:]), stopped: false))
        XCTAssertFalse(player.synthesisFailed())
        let body = try decode(player.receipt(voice: "test"))
        XCTAssertEqual(body["error_code"] as? String, "synthesis_failed")
        XCTAssertEqual(body["rendered_frames"] as? Int, 0)
        XCTAssertEqual(body["partial"] as? Bool, false)
    }

    func testMutedPlayerWaitsButCertifiesNoFramesAndStopCancels() async throws {
        let player = Player(muted: true)
        for stop in [false, true] {
            XCTAssertTrue(player.begin(volume: 0.5, whileListening: false, selection: try Selection([:]), stopped: false))
            XCTAssertTrue(player.add(Array(repeating: 0, count: 2400)))
            if stop { player.stop(fade: 0) }
            await player.finish()
            let r = try decode(player.receipt(voice: "test"))
            XCTAssertEqual(r["backend"] as? String, "mute")
            XCTAssertEqual(r["stopped"] as? Bool, stop)
            XCTAssertEqual(r["audible"] as? Bool, false)
            XCTAssertEqual(r["expected_frames"] as? Int, 2400)
            XCTAssertEqual(r["rendered_frames"] as? Int, 0)
            XCTAssertTrue(r["effective_volume"] is NSNull)
        }
    }

    func testOrdinaryRepliesCanUseVirtualDefaultAndPrivateRepliesNeedTheExactPin() throws {
        let player = Player(muted: false, outputs: Outputs(
            defaultID: { 1 }, find: { $0 == "default-virtual" ? 1 : 2 },
            info: { id, _ in ["device_uid": id == 1 ? "default-virtual" : "other-virtual",
                              "is_virtual": true, "alive": true] },
            current: { _, bound in bound ?? 1 }
        ))
        XCTAssertTrue(player.begin(volume: 1, whileListening: false, selection: try Selection([:])))
        XCTAssertFalse(player.begin(volume: 1, whileListening: false, selection: try Selection(["target_uid": "other-virtual"])))
        XCTAssertFalse(player.begin(volume: 1, whileListening: false, selection: try Selection(["private_output": true])))
        XCTAssertTrue(player.begin(volume: 1, whileListening: false, selection: try Selection([
            "target_uid": "other-virtual", "user_pinned": true, "private_output": true,
        ])))
    }

    @available(macOS 15, *)
    func testHTTPSelectionInventoryAndInvalidPinsWithoutLoadingModels() async throws {
        let manager = KokoroAneManager(defaultVoice: Voices.standard, directory: FileManager.default.temporaryDirectory,
                                      version: .v3, foldedGenerator: false)
        let speaker = Speaker(kokoro: manager, muted: true)
        func request(_ path: String, _ payload: [String: Any] = [:]) async throws -> [String: Any] {
            let body = try JSONSerialization.data(withJSONObject: payload)
            let (_, data) = try await answer(path + " HTTP/1.1\r\nHost: localhost", body, speaker)
            return try decode(data)
        }
        let inventory = try await request("GET /v1/audio/devices?fresh=1")
        XCTAssertTrue(inventory["devices"] is [[String: Any]])
        let playback = try await request("GET /v1/audio/playback")
        XCTAssertEqual(playback["backend"] as? String, "mute")
        for path in ["POST /v1/audio/say", "PUT /v1/audio/route"] {
            do {
                _ = try await request(path, ["input": "test", "user_pinned": true])
                XCTFail("accepted an incomplete pin")
            } catch let error as Refusal { XCTAssertEqual(error.status, 400) }
        }
        let cleared = try await request("PUT /v1/audio/route", ["target_uid": NSNull()])
        XCTAssertTrue(cleared["target_uid"] is NSNull)
    }

    func testMissingPinFailsClosedWithoutChangingSystemDefault() throws {
        let before = OutputDevice.defaultID
        let player = Player(muted: false)
        XCTAssertFalse(player.begin(volume: 1, whileListening: false, selection: try Selection(["target_uid": "xdive-device-not-attached", "user_pinned": true]), stopped: false))
        let refused = try decode(player.receipt(voice: "test"))
        XCTAssertEqual(refused["interrupted_by"] as? String, "device_disconnect")
        XCTAssertEqual(refused["error_code"] as? String, "target_unavailable")
        XCTAssertEqual(refused["rendered_frames"] as? Int, 0)
        XCTAssertEqual(before, OutputDevice.defaultID)
    }
}
