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
                return ["ok": true, "holder": payload["surface_id"] ?? "phone", "seq": 4]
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
    }

    @Test("Multimodal gesture and AirPods silent-speech matches dispatch over actor_steer with exact modality")
    @MainActor
    func multimodalAndSilentSpeechDispatch() async {
        let (state, store, suite) = makeTestAppState()
        defer { store.removePersistentDomain(forName: suite) }

        let recorder = DropSocketRecorder()
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            return ["ok": true]
        }

        state.handleMultimodalGesture(
            MultimodalGestureEvent(id: "blink_5x", modality: "eye", action: "decision.approve", confidence: 0.94, timestampMs: 1200, blinkCount: 5)
        )
        try? await Task.sleep(for: .milliseconds(50))
        #expect(recorder.last?["op"] as? String == "actor_steer")
        #expect(recorder.last?["modality"] as? String == "eye")
        #expect(recorder.last?["text"] as? String == "decision.approve")
        #expect((recorder.last?["blink_count"] as? Int) == 5)

        state.handleSilentSpeechMatch(
            SilentSpeechMatch(word: "stop", confidence: 0.91, distance: 0.09)
        )
        try? await Task.sleep(for: .milliseconds(50))
        #expect(recorder.last?["op"] as? String == "actor_steer")
        #expect(recorder.last?["modality"] as? String == "silent_speech")
        #expect(recorder.last?["text"] as? String == "stop")
    }
}
