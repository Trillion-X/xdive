import Foundation
import XCTest
@testable import XdiveRoomKit

final class XdiveRoomKitTests: XCTestCase {

    // MARK: - 1. Fragment link parsing & strict query-secret rejection

    func testFragmentLinkRoundTripAndBuild() throws {
        let key = RoomEnvelopeCrypto.generateRoomKey(byteCount: 32)
        let origin = URL(string: "https://join.goxdive.com")!
        let original = try RoomFragmentLink(roomID: "room-abc-123", token: "tok_secret_99", keyData: key, origin: origin)

        let url = original.buildURL()
        XCTAssertNil(url.query, "Generated room URL must never contain query parameters")
        XCTAssertNotNil(url.fragment)

        let parsed = try RoomFragmentLink.parse(url)
        XCTAssertEqual(parsed.roomID, "room-abc-123")
        XCTAssertEqual(parsed.token, "tok_secret_99")
        XCTAssertEqual(parsed.keyData, key)
        XCTAssertEqual(parsed.origin, origin)

        let deepLink = original.buildDeepLink(urlScheme: "xdive")
        let parsedDeep = try RoomFragmentLink.parse(deepLink)
        XCTAssertEqual(parsedDeep.roomID, "room-abc-123")
        XCTAssertEqual(parsedDeep.token, "tok_secret_99")
        XCTAssertEqual(parsedDeep.keyData, key)
    }

    func testFragmentLinkRejectsSecretsInQuery() {
        let keyB64 = RoomFragmentLink.base64URLEncode(Data(repeating: 0xAB, count: 32))
        let badURLs = [
            "https://join.goxdive.com/r/r1?token=leak#k=\(keyB64)",
            "https://join.goxdive.com/r/r1?t=leak#k=\(keyB64)",
            "https://join.goxdive.com/r/r1?k=\(keyB64)#t=tok",
            "https://join.goxdive.com/r/r1?key=leak#t=tok",
            "https://join.goxdive.com/r/r1?room_token=leak#t=tok&k=\(keyB64)",
        ]
        for bad in badURLs {
            XCTAssertThrowsError(try RoomFragmentLink.parse(bad), "Should reject: \(bad)") { err in
                guard case RoomFragmentError.querySecretForbidden = err else {
                    XCTFail("Expected querySecretForbidden for \(bad), got \(err)")
                    return
                }
            }
        }
        XCTAssertThrowsError(try RoomFragmentLink.parse("https://join.goxdive.com/r/r1")) { err in
            XCTAssertEqual(err as? RoomFragmentError, .missingFragment)
        }
    }

    // MARK: - 2. AES-GCM HKDF-SHA256 seal/open round-trip

    func testRoomEnvelopeCryptoRoundTripAndTamperRejection() throws {
        let masterKey = RoomEnvelopeCrypto.generateRoomKey(byteCount: 32)
        let plaintext = Data("hello multiplayer spatial room".utf8)

        let sealed = try RoomEnvelopeCrypto.seal(plaintext, masterKeyData: masterKey, roomID: "room-42")
        let opened = try RoomEnvelopeCrypto.open(sealed, masterKeyData: masterKey, roomID: "room-42")
        XCTAssertEqual(opened, plaintext)

        // Wrong room AAD must fail closed.
        XCTAssertThrowsError(try RoomEnvelopeCrypto.open(sealed, masterKeyData: masterKey, roomID: "room-wrong")) { err in
            XCTAssertEqual(err as? RoomFragmentError, .invalidCiphertext)
        }

        // Wrong key must fail closed.
        let otherKey = RoomEnvelopeCrypto.generateRoomKey(byteCount: 32)
        XCTAssertThrowsError(try RoomEnvelopeCrypto.open(sealed, masterKeyData: otherKey, roomID: "room-42")) { err in
            XCTAssertEqual(err as? RoomFragmentError, .invalidCiphertext)
        }

        // Unsupported version must fail closed.
        var badVersion = sealed
        badVersion.v = 99
        XCTAssertThrowsError(try RoomEnvelopeCrypto.open(badVersion, masterKeyData: masterKey, roomID: "room-42")) { err in
            XCTAssertEqual(err as? RoomFragmentError, .unsupportedVersion)
        }
    }

    // MARK: - 3. Open-DATA peer catalog decoding with hostile unseen custom peer

    func testPeerCatalogDecodesHostileUnseenCustomPeer() throws {
        let groupedJSON = """
        {
          "ok": true,
          "allow_custom": true,
          "groups": [
            {
              "kind": "quantum-local",
              "label": "Custom Local",
              "default_capabilities": ["realtime_stream", "ink"],
              "items": [
                {
                  "id": "deep-thinker-local",
                  "name": "Deep Thinker Local",
                  "harness_kind": "quantum-local",
                  "category": "local-runner",
                  "provider": "self-hosted",
                  "default_model": "weights-v9",
                  "installed": true,
                  "accent_css": "#33CCFF",
                  "capabilities": ["voice", "ink", "screen"],
                  "modalities": ["voice", "ink"]
                }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let catalog = try JSONDecoder().decode(PeerCatalogResponse.self, from: groupedJSON)
        XCTAssertTrue(catalog.ok)
        XCTAssertTrue(catalog.allowCustom)
        XCTAssertEqual(catalog.allPeers.count, 1)

        let peer = try XCTUnwrap(catalog.allPeers.first)
        XCTAssertEqual(peer.id, "deep-thinker-local")
        XCTAssertEqual(peer.displayName, "Deep Thinker Local")
        XCTAssertEqual(peer.kind, .custom("quantum-local"))
        XCTAssertEqual(peer.modelLabel, "weights-v9")
        XCTAssertEqual(peer.accentCSS, "#33CCFF")
        XCTAssertEqual(peer.monogram, "DT")
    }

    func testConfirmItemDestructiveGuard() {
        let lowRisk = ConfirmActionItem(id: "a1", actorID: "p1", actorLabel: "Peer", summary: "Preview change", risk: "low")
        let destructive = ConfirmActionItem(id: "a2", actorID: "p1", actorLabel: "Peer", summary: "Delete files", risk: "destructive")
        let spend = ConfirmActionItem(id: "a3", actorID: "p1", actorLabel: "Peer", summary: "Purchase item", risk: "spend")

        XCTAssertFalse(lowRisk.isDestructive)
        XCTAssertTrue(destructive.isDestructive)
        XCTAssertTrue(spend.isDestructive)
    }

    // MARK: - 4. CursorHandoffEngine physics bounds, edge mapping & handoff_id dedupe

    func testCursorHandoffEngineCurveAndBounds() {
        let engine = CursorHandoffEngine()
        let bounds = CGSize(width: 390, height: 844)
        let event = CursorHandoffEvent(
            handoffID: "hf_test_01",
            fromDeviceID: "desktop",
            toDeviceID: "phone",
            fromEdge: .right,
            toEdge: .left,
            normalizedY: 0.48,
            targetXNorm: 0.50,
            targetYNorm: 0.60,
            velocityPtS: 1600.0
        )

        // Start frame (t = 0)
        let f0 = engine.frame(event: event, elapsed: 0.0, bounds: bounds)
        XCTAssertEqual(f0.normalizedProgress, 0.0, accuracy: 0.001)
        XCTAssertFalse(f0.isFinished)
        XCTAssertEqual(f0.portalCenter.x, 2.0, accuracy: 0.01)

        // Mid-sprint frame (t = 0.14s) must show elastic stretch & comet points
        let fMid = engine.frame(event: event, elapsed: 0.14, bounds: bounds)
        XCTAssertGreaterThan(fMid.stretchAlongAxis, 1.0)
        XCTAssertLessThanOrEqual(fMid.stretchAlongAxis, 1.0 + CursorHandoffEngine.maxVelocityStretch + 0.0001)
        XCTAssertGreaterThan(fMid.portalOpacity, 0.0)
        XCTAssertGreaterThanOrEqual(fMid.cometPoints.count, 2)

        // Extreme velocity stretch clamps at max 0.32
        let extreme = CursorHandoffEngine.stretchFactor(velocityPtS: 99_999.0)
        XCTAssertEqual(extreme.along, 1.32, accuracy: 0.0001)

        // Completion frame (t = 0.52s)
        let fEnd = engine.frame(event: event, elapsed: 0.52, bounds: bounds)
        XCTAssertTrue(fEnd.isFinished)
        XCTAssertEqual(fEnd.portalOpacity, 0.0, accuracy: 0.001)

        // Reduce Motion uses 220 ms crossfade with no comet points
        let fRM = engine.frame(event: event, elapsed: 0.11, bounds: bounds, reduceMotion: true)
        XCTAssertTrue(fRM.cometPoints.isEmpty)
        XCTAssertEqual(fRM.stretchAlongAxis, 1.0, accuracy: 0.0001)
        XCTAssertTrue(engine.frame(event: event, elapsed: 0.22, bounds: bounds, reduceMotion: true).isFinished)

        // Edge mappings
        XCTAssertEqual(CursorHandoffEngine.portalGeometry(edge: .right, normalizedY: 0.5, bounds: bounds).inwardNormal.dx, -1.0)
        XCTAssertEqual(CursorHandoffEngine.portalGeometry(edge: .top, normalizedY: 0.5, bounds: bounds).inwardNormal.dy, 1.0)
        XCTAssertEqual(CursorHandoffEngine.portalGeometry(edge: .bottom, normalizedY: 0.5, bounds: bounds).inwardNormal.dy, -1.0)
    }

    @MainActor
    func testTransportClientHandoffDeduplication() {
        let client = RoomTransportClient()
        let ev = CursorHandoffEvent(handoffID: "hf_dup_99", fromDeviceID: "a", toDeviceID: "b")
        XCTAssertTrue(client.ingestHandoff(ev))
        XCTAssertFalse(client.ingestHandoff(ev), "Duplicate handoff_id must be ignored")
        XCTAssertEqual(client.handoffCount, 1)
    }

    @MainActor
    func testUnconnectedTransportDoesNotSilentlyQueueActions() async {
        let key = "ai.xdive.test.idle.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let seededQueue = SurfaceActionQueue(storageKey: key)
        seededQueue.enqueue(SurfaceAction(id: "stale-1", roomID: "preview-room", kind: .voiceSteer, payloadJSON: Data("old".utf8)))
        seededQueue.enqueue(SurfaceAction(id: "stale-2", roomID: "local", kind: .pointPing, payloadJSON: Data("old".utf8)))
        XCTAssertEqual(seededQueue.count, 2)

        let client = RoomTransportClient(actionQueue: seededQueue)
        XCTAssertEqual(client.phase, .idle)
        XCTAssertNil(client.activeRoomURL)
        XCTAssertEqual(client.actionQueue.count, 0, "Stale demo queue items must be cleared when idle")

        await client.sendActorSteer(targetIDs: nil, text: "Open my notes", modality: "voice")
        XCTAssertEqual(client.actionQueue.count, 0, "Unconnected voice steer must not silently queue offline")
        XCTAssertEqual(client.lastSpokenText, "Open my notes")
        XCTAssertNotNil(client.lastDeliveryNotice)
        XCTAssertTrue(client.lastDeliveryNotice?.contains("Open my notes") == true)

        await client.emitCursorHandoff(toDeviceID: "host")
        XCTAssertEqual(client.actionQueue.count, 0, "Unconnected cursor handoff must not silently queue offline")
        XCTAssertTrue(client.lastDeliveryNotice?.contains("Not connected yet") == true)

        client.actionQueue.enqueue(SurfaceAction(id: "manual-1", roomID: "real-room", kind: .voiceSteer, payloadJSON: Data("x".utf8)))
        XCTAssertEqual(client.actionQueue.count, 1)
        client.clearOfflineQueue()
        XCTAssertEqual(client.actionQueue.count, 0)
    }

    // MARK: - 5. SurfaceActionQueue offline FIFO persistence & replay

    @MainActor
    func testSurfaceActionQueueFIFOPersistenceAndReplay() async {
        let key = "ai.xdive.test.queue.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let q1 = SurfaceActionQueue(storageKey: key)
        let a1 = SurfaceAction(id: "id-1", roomID: "r1", kind: .voiceSteer, payloadJSON: Data("1".utf8))
        let a2 = SurfaceAction(id: "id-2", roomID: "r1", kind: .spatialStroke, payloadJSON: Data("2".utf8))
        let a3 = SurfaceAction(id: "id-3", roomID: "r1", kind: .confirmDecision, payloadJSON: Data("3".utf8))
        q1.enqueue(a1)
        q1.enqueue(a2)
        q1.enqueue(a1) // duplicate ignored
        q1.enqueue(a3)
        XCTAssertEqual(q1.count, 3)

        // Reload in a fresh instance to verify persistence.
        let q2 = SurfaceActionQueue(storageKey: key)
        XCTAssertEqual(q2.items.map(\.id), ["id-1", "id-2", "id-3"])

        var delivered: [String] = []
        let count = await q2.replay { action in
            if action.id == "id-3" {
                throw RoomTransportError.noActiveRoom
            }
            delivered.append(action.id)
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(delivered, ["id-1", "id-2"])
        XCTAssertEqual(q2.items.map(\.id), ["id-3"])
        XCTAssertEqual(q2.items.first?.attempts, 1)
    }

    // MARK: - 6. WatchFeelCatalog 9 moments + 1500 ms debounce

    func testWatchFeelCatalogNineMomentsAndDebounce() {
        final class Recorder: @unchecked Sendable {
            var ids: [String] = []
        }
        let recorder = Recorder()
        let catalog = WatchFeelCatalog { moment in
            recorder.ids.append(moment.id)
        }
        XCTAssertEqual(catalog.moments.count, 9)

        let expectedIDs = [
            "ai-needs-you-notice",
            "ai-needs-approval",
            "ai-urgent-handoff",
            "xdive-confirm-pill-ok",
            "xdive-peer-arrived",
            "xdive-silent-cue-ack",
            "xdive-voice-queued",
            "xdive-barge-in-paused",
            "xdive-room-error",
        ]
        for id in expectedIDs {
            XCTAssertNotNil(catalog.moment(id: id), "Missing feel moment \(id)")
        }

        XCTAssertTrue(catalog.trigger(id: "xdive-confirm-pill-ok", nowMs: 10_000))
        XCTAssertFalse(catalog.trigger(id: "xdive-confirm-pill-ok", nowMs: 10_500), "Must debounce within 1500 ms")
        XCTAssertFalse(catalog.trigger(id: "xdive-confirm-pill-ok", nowMs: 11_499), "Must debounce at 1499 ms")
        XCTAssertTrue(catalog.trigger(id: "xdive-confirm-pill-ok", nowMs: 11_500), "Must allow at exactly 1500 ms")
        XCTAssertEqual(recorder.ids, ["xdive-confirm-pill-ok", "xdive-confirm-pill-ok"])
    }

    // MARK: - 7. WristCursorWire 20-byte quaternion codec + SessionGate

    func testWristCursorWireRoundTripAllDroppedAxesAndCRC() throws {
        let quaternions: [WristCursorFrame.Quaternion] = [
            .init(x: 0.90, y: 0.20, z: -0.15, w: 0.35), // drops x
            .init(x: 0.15, y: -0.88, z: 0.22, w: 0.39), // drops y (negative flip)
            .init(x: -0.20, y: 0.18, z: 0.91, w: 0.30), // drops z
            .init(x: 0.10, y: -0.25, z: 0.15, w: 0.95), // drops w
        ]
        for (idx, quat) in quaternions.enumerated() {
            let input = WristCursorFrame(
                flags: [.primaryClick, .scrollActive],
                seq: UInt16(100 + idx),
                ageMs: UInt16(17 + idx * 5),
                dx: Int16(-42 + idx * 10),
                dy: Int16(88 - idx * 7),
                scrollDelta: Int16(-3),
                orientation: quat
            )
            let bytes = input.encode()
            XCTAssertEqual(bytes.count, 20)

            let decoded = try XCTUnwrap(WristCursorFrame.decode(bytes))
            XCTAssertEqual(decoded.flags, input.flags)
            XCTAssertEqual(decoded.seq, input.seq)
            XCTAssertEqual(decoded.ageMs, input.ageMs)
            XCTAssertEqual(decoded.dx, input.dx)
            XCTAssertEqual(decoded.dy, input.dy)
            XCTAssertEqual(decoded.scrollDelta, input.scrollDelta)

            // Quaternion equivalence allows global sign flip (q == -q).
            let normIn = quat.normalized
            let dot = abs(
                normIn.x * decoded.orientation.x +
                normIn.y * decoded.orientation.y +
                normIn.z * decoded.orientation.z +
                normIn.w * decoded.orientation.w
            )
            XCTAssertGreaterThan(dot, 0.9999, "Quaternion round-trip mismatch for index \(idx)")
        }

        // Corrupted byte must fail CRC validation.
        var tampered = WristCursorFrame(seq: 7).encode()
        tampered[6] ^= 0xFF
        XCTAssertNil(WristCursorFrame.decode(tampered))
    }

    func testWristCursorSessionGateFailClosed() {
        let gate = WristCursorSessionGate()
        XCTAssertFalse(gate.isEnabled)
        XCTAssertFalse(gate.canEmitPointer)

        gate.setEnabled(true)
        XCTAssertTrue(gate.canEmitPointer)

        gate.handleWristDown()
        XCTAssertFalse(gate.isEnabled)
        XCTAssertFalse(gate.canEmitPointer)

        gate.handleWristRaised()
        XCTAssertFalse(gate.isEnabled, "Raising wrist alone must not re-arm cursor")

        gate.setEnabled(true)
        gate.handleReconnect()
        XCTAssertFalse(gate.isEnabled, "Reconnect must disarm fail-closed")

        XCTAssertTrue(gate.shouldVetoTap(angularSpeedRadPerS: 3.5))
        XCTAssertFalse(gate.shouldVetoTap(angularSpeedRadPerS: 1.2))
    }

    // MARK: - 8. Static source hygiene guardrails

    func testZeroBannedControlsVendorsAndInlineLiterals() throws {
        let thisFile = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        let appRoot = thisFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourcesDir = appRoot.appendingPathComponent("Sources/XdiveRoomKit").resolvingSymlinksInPath()

        let files = try FileManager.default.contentsOfDirectory(at: sourcesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 10)

        let bannedControls = [
            "\\bMenu\\s*\\{",
            "\\.contextMenu\\b",
            "\\.alert\\s*\\(",
            "\\.confirmationDialog\\s*\\(",
            "\\bUIAlertController\\b",
            "\\bUIMenu\\b",
            "\\bForm\\s*\\{",
            "\\bList\\s*[({]",
            "\\bPicker\\s*\\(",
            "\\bToggle\\s*\\(",
            "\\bNSAlert\\b",
            "\\bNSMenuItem\\s*\\(\\s*title\\s*:",
            "\\bSFSafariViewController\\b",
        ]
        // Construct banned vendor tokens dynamically.
        let bannedVendors = [
            "Open" + "AI",
            "Chat" + "GPT",
            "Cla" + "ude",
            "Gem" + "ini",
            "Co" + "dex",
            "Sky" + "dive",
            "Coord" + "inator",
        ]
        let bannedLiterals = [
            "\\bColor\\s*\\(\\s*(red|\\.sRGB|\\.displayP3|white|hue)\\b",
            "\\b(UI|NS)Color\\s*\\(\\s*(red|white|srgbRed|calibratedRed|calibratedWhite|deviceRed|displayP3Red|hue|hex)\\b",
            "\\b(UI|NS)?Color\\.(white|black|red|green|blue|orange|yellow|gray|grey|pink|purple|brown|cyan|mint|teal|indigo|darkGray|lightGray|system[A-Z]\\w*)\\b",
            "[(\\[:,]\\s*\\.(white|black|red|green|blue|orange|yellow|gray|pink|purple|brown|cyan|mint|teal|indigo)\\b",
            "\"#[0-9a-fA-F]{3,8}\"",
            "\\bFont\\s*\\.\\s*(system|custom)\\s*\\(|\\.font\\(\\s*\\.(system|custom)\\s*\\(",
        ]

        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            let name = file.lastPathComponent

            for pattern in bannedControls {
                let regex = try NSRegularExpression(pattern: pattern)
                let range = NSRange(content.startIndex..., in: content)
                XCTAssertNil(regex.firstMatch(in: content, range: range), "Banned SwiftUI control '\(pattern)' found in \(name)")
            }

            for vendor in bannedVendors {
                XCTAssertFalse(
                    content.range(of: vendor, options: .caseInsensitive) != nil,
                    "Hardcoded vendor name '\(vendor)' found in \(name)"
                )
            }

            // Look tokens file is the sole authorized place for palette & font definitions.
            if name != "XdiveLookTokens.swift" {
                for pattern in bannedLiterals {
                    let regex = try NSRegularExpression(pattern: pattern)
                    let range = NSRange(content.startIndex..., in: content)
                    XCTAssertNil(regex.firstMatch(in: content, range: range), "Inline color/font literal '\(pattern)' found in \(name)")
                }
            }
        }
    }

    // MARK: - 9. On-device MobileAgent action parser & zero-API-key local model config

    func testMobileAgentActionParserMapsNormalizedCoordinatesAndAllActions() {
        // Click with <think> block and 0-1000 normalized point_2d
        let clickReply = "<think>Tap the search field at top center</think>\n{\"action_type\":\"click\",\"point_2d\":[500,250]}"
        let clickActions = MobileAgentActionParser.parseActions(from: clickReply, screenWidth: 400, screenHeight: 800)
        XCTAssertEqual(clickActions, [.tapPoint(x: 200, y: 200)])

        // Open app
        let openActions = MobileAgentActionParser.parseActions(
            from: "{\"action_type\":\"open_app\",\"app_name\":\"Messages\"}",
            screenWidth: 393,
            screenHeight: 852
        )
        XCTAssertEqual(openActions, [.open(app: "Messages")])

        // Input text + submit
        let typeActions = MobileAgentActionParser.parseActions(
            from: "{\"action_type\":\"input_text\",\"text\":\"hello\",\"press_enter\":true}",
            screenWidth: 393,
            screenHeight: 852
        )
        XCTAssertEqual(typeActions, [.type(text: "hello"), .enter])

        // Scroll, home, back, answer, status complete
        XCTAssertEqual(
            MobileAgentActionParser.parseActions(from: "{\"action_type\":\"scroll\",\"direction\":\"down\"}", screenWidth: 393, screenHeight: 852),
            [.swipe(.down)]
        )
        XCTAssertEqual(
            MobileAgentActionParser.parseActions(from: "{\"action_type\":\"navigate_home\"}", screenWidth: 393, screenHeight: 852),
            [.home]
        )
        XCTAssertEqual(
            MobileAgentActionParser.parseActions(from: "{\"action_type\":\"navigate_back\"}", screenWidth: 393, screenHeight: 852),
            [.swipe(.right)]
        )
        XCTAssertEqual(
            MobileAgentActionParser.parseActions(from: "{\"action_type\":\"answer\",\"text\":\"72 degrees\"}", screenWidth: 393, screenHeight: 852),
            [.say(text: "72 degrees"), .done(summary: "72 degrees")]
        )
        XCTAssertEqual(
            MobileAgentActionParser.parseActions(from: "{\"action_type\":\"status\",\"goal_status\":\"complete\"}", screenWidth: 393, screenHeight: 852),
            [.done(summary: "Done")]
        )
    }

    func testSelfHostedProfileAllowsZeroAPIKeyAndStarterLocalCatalogHasGGUFs() throws {
        let localServer = try XCTUnwrap(PhoneModelProfile.starterProfiles.first(where: { $0.id == "local-server" }))
        XCTAssertFalse(localServer.requiresAPIKey)

        let req = try ChatCompletionsActionModel(
            .init(endpoint: URL(string: localServer.endpointURL)!, apiKey: "", model: localServer.modelID)
        ).makeURLRequest(for: ModelRequest(
            instruction: "Open Messages",
            observation: Observation(jpeg: nil, width: 393, height: 852, elements: [])
        ))
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "Self-hosted server without key must omit Authorization header")

        XCTAssertGreaterThanOrEqual(OnDeviceModelDescriptor.starterCatalog.count, 3)
        XCTAssertTrue(OnDeviceModelDescriptor.defaultModel?.modelFileName.hasSuffix(".gguf") == true)
        XCTAssertTrue(OnDeviceModelDescriptor.defaultModel?.mmprojFileName.hasSuffix(".gguf") == true)
    }
    func testCatalogAcceptsAnUnseenModelAndRejectsAnUnsafePath() throws {
        let source = try XCTUnwrap(OnDeviceModelDescriptor.bundledShelf)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: source) as? [String: Any])
        let rows = try XCTUnwrap(document["on_device_vision"] as? [[String: Any]])
        var model = try XCTUnwrap(rows.first)
        model["id"] = "new-pocket-vision"
        var unsafe = model
        unsafe["id"] = "../other-folder"
        document["on_device_vision"] = [model, unsafe]

        let catalog = try OnDeviceModelDescriptor.loadShelf(JSONSerialization.data(withJSONObject: document))
        XCTAssertEqual(catalog.map(\.id), ["new-pocket-vision"])
    }

}
