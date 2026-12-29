import Foundation
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private final class DropSocketRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var requests: [[String: Any]] = []

    func record(_ req: [String: Any]) {
        lock.lock()
        requests.append(req)
        lock.unlock()
    }

    var last: [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return requests.last
    }
}

@MainActor
private func makeTestAppState() -> (AppState, UserDefaults, String) {
    let suite = "ai.xdive.p0-drops-continuity.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.status = .connected
    return (state, store, suite)
}

/// Up to ten seconds, so a busy Mac doesn't fail the test.
@MainActor
private func wait(until done: () -> Bool) async throws {
    for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
}

@Suite("P0 Locket Drops Inbox, Image Attachment, Cross-Device Continuity & Multimodal Dispatch")
struct P0DropsAndContinuityTests {

    @Test("sendQuickDrop sends base64 image attachment inside drop_send payload")
    @MainActor
    func sendQuickDropWithImageAttachment() async {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }

        let recorder = DropSocketRecorder()
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            return ["ok": true, "drop_id": "drop-img-1"]
        }

        let peer = ActorSeen(id: "actor:maya", name: "Maya", voice: nil, working_on: nil, speaking: false)
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let ok = await state.sendQuickDrop(to: peer, text: "Check this layout", strokes: [], imageData: fakePNG, imageMimeType: "image/png")
        #expect(ok == true)

        let req = recorder.last
        #expect(req?["op"] as? String == "drop_send")
        #expect(req?["payload_kind"] as? String == "image_note")
        let dropPayload = req?["payload"] as? [String: Any]
        #expect(dropPayload?["text"] as? String == "Check this layout")
        #expect(dropPayload?["image_base64"] as? String == fakePNG.base64EncodedString())
        #expect(dropPayload?["image_mime_type"] as? String == "image/png")
        #expect((dropPayload?["image_size_bytes"] as? Int) == fakePNG.count)
    }

    /// The service refuses a drop to an AI (no grant), so the message is what the AI gets.
    @Test @MainActor
    func aPhotoDroppedOnAnAIReachesItAsAFileItCanOpen() async throws {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-photos-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        state.droppedPhotosFolder = folder

        let recorder = DropSocketRecorder()
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            if payload["op"] as? String == "drop_send" { throw BrainControlSocketError.serverError("no valid grant") }
            return ["ok": true]
        }
        let ada = ActorSeen(id: "bot-a#ada", name: "Ada", voice: nil, working_on: nil, speaking: false)
        let photo = Data([0x89, 0x50, 0x4E, 0x47])
        #expect(await state.sendQuickDrop(to: ada, text: "Fix this", imageData: photo))

        let saved = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        #expect(try Data(contentsOf: saved) == photo)
        let text = recorder.last?["text"] as? String ?? ""
        #expect(text.contains("Fix this"))
        #expect(text.contains(saved.resolvingSymlinksInPath().path) || text.contains(saved.path))

        // Photos dropped over a month ago go when the next one is saved; newer ones and other files stay.
        let old = folder.appendingPathComponent("11111111-2222-3333-4444-555555555555.png")
        let mine = folder.appendingPathComponent("kept by hand.png")
        for file in [old, mine] {
            try photo.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -31 * 86_400)], ofItemAtPath: file.path)
        }
        #expect(await state.sendQuickDrop(to: ada, text: "And this", imageData: photo))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: mine.path) && FileManager.default.fileExists(atPath: saved.path))

        // A photo that can't be saved is a failed drop, not a message about a photo nobody can see.
        state.droppedPhotosFolder = URL(fileURLWithPath: "/dev/null/photos")
        #expect(await state.sendQuickDrop(to: ada, text: "Fix this", imageData: photo) == false)
    }

    @Test func savingInSettingsKeepsHarnessesWrittenByHand() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("harness-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"harnesses":[{"id":"mine","name":"Mine"}]}"#.utf8).write(to: file)
        #expect(HarnessOverridesStore.upsert(harnessID: "codex", entry: HarnessOverrideEntry(endpointURL: "http://127.0.0.1:1"), url: file))
        let after = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect((after["harnesses"] as? [[String: Any]])?.first?["id"] as? String == "mine")
        #expect(HarnessOverridesStore.override(for: "codex", url: file).endpointURL == "http://127.0.0.1:1")

        // A file that can't be read is left alone.
        try Data("{ broken".utf8).write(to: file)
        #expect(!HarnessOverridesStore.upsert(harnessID: "codex", entry: HarnessOverrideEntry(), url: file))
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ broken")
    }

    @Test("refreshDropsInbox and acknowledgeDrop manage DND-diverted drop_list and drop_ack state")
    @MainActor
    func dropsInboxListAndAck() async {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }

        let recorder = DropSocketRecorder()
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            let op = payload["op"] as? String
            if op == "drop_list" {
                return [
                    "ok": true,
                    "count": 2,
                    "drops": [
                        [
                            "drop_id": "drop-1",
                            "from_actor_id": "actor:maya",
                            "to_actor_id": "actor:local",
                            "payload_kind": "note",
                            "delivered_channel": "inbox",
                            "acked": false,
                            "payload": ["text": "Quick coffee check?"],
                        ],
                        [
                            "drop_id": "drop-2",
                            "from_actor_id": "actor:alex",
                            "to_actor_id": "actor:local",
                            "payload_kind": "image",
                            "delivered_channel": "inbox",
                            "acked": false,
                            "payload": ["image_base64": "AQID"],
                        ],
                    ],
                ]
            }
            if op == "drop_ack" {
                return ["ok": true, "drop_id": payload["drop_id"] ?? ""]
            }
            return ["ok": true]
        }

        let drops = await state.refreshDropsInbox()
        #expect(drops.count == 2)
        #expect(state.unreadDropsCount == 2)
        #expect(drops[0].senderDisplayName == "Maya")
        #expect(drops[0].summaryText == "Quick coffee check?")
        #expect(drops[1].hasImage == true)
        #expect(drops[1].summaryText == "Photo drop")

        let acked = await state.acknowledgeDrop(dropID: "drop-1")
        #expect(acked == true)
        #expect(state.dropsInbox.count == 1)
        #expect(state.unreadDropsCount == 1)
        #expect(recorder.last?["op"] as? String == "drop_ack")
        #expect(recorder.last?["drop_id"] as? String == "drop-1")
    }

    @Test("Cross-device attention get/set updates activeAttentionDevice and sequence")
    @MainActor
    func crossDeviceAttentionHandoff() async {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }

        state.controlSocketSend = { _, payload, _ in
            let op = payload["op"] as? String
            if op == "device_attention_get" {
                return ["ok": true, "holder": "mac", "seq": 3]
            }
            if op == "device_attention_set" {
                return ["ok": true, "holder": payload["surface_id"] ?? "phone", "seq": 4, "has_player": false]
            }
            return ["ok": true]
        }

        let initial = await state.refreshDeviceAttention()
        #expect(initial == "mac")
        #expect(state.activeAttentionSeq == 3)

        let handed = await state.handoffAttention(to: "phone")
        #expect(handed == true)
        #expect(state.activeAttentionDevice == "phone")
        #expect(state.activeAttentionSeq == 4)
        #expect(state.attentionProblem == nil && !state.remotePlayerSelected)
        state.handleCoordinatorActivityEvent(type: "desk:event_receipt", payload: [
            "id": "line1", "receipt": ["state": "rendered_unverified_or_mismatch", "confidence": "low",
                "audible": false, "audio": ["partial": true, "rendered_frames": 100, "expected_frames": 200,
                                           "output_route": ["device_uid": "ear"]]]])
        #expect(state.lastVoiceDelivery?.receipt.audio.output_route?.device_uid == "ear")
        #expect(state.lastVoiceDelivery?.receipt.audio.partial == true)
        #expect(state.lastVoiceDelivery?.receipt.audible == false)
        state.voiceOn = true
        #expect(state.liveVoice)
        state.handleCoordinatorActivityEvent(type: "devices.attention_changed", payload: ["payload": ["ok": true, "holder": "phone", "seq": 4, "has_player": true]])
        #expect(state.remotePlayerSelected && !state.liveVoice)
        state.handleCoordinatorActivityEvent(type: "devices.attention_changed", payload: ["payload": [
            "ok": true, "holder": "phone", "seq": 4, "has_player": true,
            "ordinary_fallback_to_mac": true, "player_connected": false]])
        #expect(!state.remotePlayerSelected && state.liveVoice && state.voiceOn)
        state.handleCoordinatorActivityEvent(type: "devices.attention_changed", payload: ["payload": [
            "ok": true, "holder": "phone", "seq": 4, "has_player": true,
            "ordinary_fallback_to_mac": false, "player_connected": true]])
        #expect(state.remotePlayerSelected && !state.liveVoice && state.voiceOn)
        _ = await state.refreshDeviceAttention()
        #expect(state.activeAttentionDevice == "phone")
        state.handleCoordinatorActivityEvent(type: "devices.attention_changed", payload: ["payload": ["ok": true, "holder": "watch", "seq": 5, "has_player": true]])
        #expect(state.activeAttentionDevice == "watch" && !state.liveVoice)
        state.controlSocketSend = { _, _, _ in ["ok": true] }
        #expect(await !state.handoffAttention(to: "mac"))
        #expect(state.activeAttentionDevice == "watch" && state.attentionProblem != nil)
    }

    /// Sent as a message, a nod told every AI in the room "decision.confirm".
    @Test @MainActor
    func aGestureDoesWhatItIsBoundToAndIsNeverSentToTheRoom() async throws {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }
        let recorder = DropSocketRecorder()
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            return ["ok": true, "fired": payload["key"] as? String != "stop"]
        }
        state.handleMultimodalGesture(
            MultimodalGestureEvent(id: "blink_5x", modality: "eye", action: "decision.approve", confidence: 0.94, timestampMs: 1200, blinkCount: 5)
        )
        try await wait { recorder.requests.count == 1 }
        #expect(recorder.requests.map { $0["op"] as? String } == ["trigger_fire"])
        #expect(recorder.last?["action"] as? String == "decision.approve")
        #expect(recorder.last?["key"] as? String == "blink_5x")

        state.handleSilentSpeechMatch(SilentSpeechMatch(word: "undock", confidence: 0.91, distance: 0.09))
        try await wait { recorder.requests.count == 2 }
        #expect(recorder.last?["op"] as? String == "trigger_fire")

        // A word nothing is bound to is still said to the room.
        state.handleSilentSpeechMatch(SilentSpeechMatch(word: "stop", confidence: 0.91, distance: 0.09))
        try await wait { recorder.requests.count == 4 }
        #expect(recorder.last?["op"] as? String == "actor_steer")
        #expect(recorder.last?["text"] as? String == "stop")
    }

    /// The service announces a trigger on the room's activity feed.
    @Test @MainActor
    func aTriggerFromTheServiceReachesTheApp() async throws {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }
        var ran: [String] = []
        state.onChromeTrigger = { op, _ in ran.append(op) }
        state.handleCoordinatorActivityEvent(type: "trigger.operation", payload: ["operation": "undock"])
        state.handleCoordinatorActivityEvent(type: "trigger.operation", payload: ["operation": "pause_mic"])
        try await wait { state.isMicMuted }
        #expect(ran == ["undock"])
        #expect(state.isMicMuted)
    }
}
