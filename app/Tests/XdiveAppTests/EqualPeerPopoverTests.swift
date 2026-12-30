import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@MainActor
@Suite("Equal-Peer Multiplayer Popover Proofs & Direct Routing", .serialized)
struct EqualPeerPopoverTests {
    @Test func theFilterOnlyOffersRealChoices() {
        let one = ActorSeen(id: "a", name: "One", voice: nil, working_on: nil, speaking: false)
        var two = ActorSeen(id: "b", name: "Two", voice: nil, working_on: nil, speaking: false)
        #expect(RoomKindFilter.Choices([]).isEmpty)
        #expect(RoomKindFilter.Choices([one, two]).isEmpty)
        two.capabilities = ["continuous_listen"]
        let choices = RoomKindFilter.Choices([one, two])
        #expect(choices.ways.count == 2)
        for way in choices.ways {
            let key = "type:" + way.id
            #expect(choices.contains(key))
            #expect(RoomKindFilter.filter([one, two], selectedKind: key).count == 1)
            #expect(!RoomKindFilter.Choices([one]).contains(key))
        }
    }

    private func makeIsolatedState(suiteSuffix: String = UUID().uuidString) throws -> (AppState, UserDefaults, String) {
        let suite = "ai.xdive.equal-peer-tests.\(suiteSuffix)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.status = .connected
        state.tasks = []
        state.actors = []
        state.pendingDecisions = []
        state.answer = nil
        state.answerIsProblem = false
        state.peerCatalog = nil
        state.rooms = []
        state.activeRoomID = "main"
        return (state, store, suite)
    }

    private func renderPopoverPNG(
        state: AppState,
        colorScheme: ColorScheme,
        appearanceName: NSAppearance.Name,
        initialAddPeerExpanded: Bool = false,
        initialAddPeerTab: String? = nil,
        initialSelectedCatalogItemID: String? = nil,
        outURL: URL
    ) throws -> CGImage {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let popover = PopoverView(
            state: state,
            initialAddPeerExpanded: initialAddPeerExpanded,
            initialAddPeerTab: initialAddPeerTab,
            initialSelectedCatalogItemID: initialSelectedCatalogItemID,
            initialComposerOpen: state.actors.isEmpty,
            showArrow: true,
            arrowOffsetX: 180
        )
        let view = Group {
            if initialAddPeerExpanded || state.actors.isEmpty {
                popover
            } else {
                popover.peopleHoverPopoverView
            }
        }
        .environment(\.colorScheme, colorScheme)
        .environment(\.popoverShotStatic, true)
        .environment(\.livingAvatarStatic, true)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        var cgImage: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            cgImage = renderer.cgImage
        }
        let img = try #require(cgImage, "Failed to render \(outURL.lastPathComponent)")
        let expectedWidthPx = Int(PopoverView.fixedWidth) * 2
        #expect(img.width == expectedWidthPx, "expected \(Int(PopoverView.fixedWidth))pt @2x = \(expectedWidthPx)px, got \(img.width)")
        #expect(img.height > 200)

        let rep = NSBitmapImageRep(cgImage: img)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: outURL)
        return img
    }

    private func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    }

    @Test func targetedActorIDsRoutesDirectlyToActorSteerWithoutMention() async throws {
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "direct-steer")
        defer { store.removePersistentDomain(forName: suite) }

        let installFresh = ActorSeen(
            id: "agy:install-fresh",
            name: "Install Fresh",
            voice: nil,
            working_on: "Reviewing popover",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let claude = ActorSeen(
            id: "claude:code-1",
            name: "Claude Code",
            voice: nil,
            working_on: "Listening",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        state.actors = [installFresh, claude]

        // 1. Targeted peer with NO @mention routes strictly to targetedActorIDs
        let targetIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "run tests right now",
            targetedActorIDs: [installFresh.id],
            visibleActors: [installFresh, claude]
        )
        #expect(targetIDs == [installFresh.id])

        // 2. Explicit @mention overrides targetedActorIDs
        let mentionIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "@Claude Code check build",
            targetedActorIDs: [installFresh.id],
            visibleActors: [installFresh, claude]
        )
        #expect(mentionIDs == [claude.id])

        // 3. No target and no @mention broadcasts to all live peers (`[]`)
        let broadcastIDs = PopoverView.resolveOutgoingTargetIDs(
            text: "everyone look here",
            targetedActorIDs: [],
            visibleActors: [installFresh, claude]
        )
        #expect(broadcastIDs == [])

        // 4. `steerPeers` sends `op: actor_steer` with exact `targeted_actor_ids` (zero LLM middleman)
        var capturedOp: String?
        var capturedTargets: [String]?
        var capturedText: String?
        var came: [String?] = []
        state.controlSocketSend = { _, payload, _ in
            came.append(payload["modality"] as? String)
            capturedOp = payload["op"] as? String
            capturedTargets = payload["targeted_actor_ids"] as? [String]
            capturedText = payload["text"] as? String
            return ["ok": true]
        }

        let delivered = await state.steerPeers(targetIDs: targetIDs, text: "run tests right now")
        #expect(delivered == true)
        #expect(capturedOp == "actor_steer")
        #expect(capturedTargets == [installFresh.id])
        #expect(capturedText == "run tests right now")
        _ = await state.steerPeersWithReceipt(targetIDs: targetIDs, text: "run them", spoken: true)
        #expect(came == ["text", "voice"], "the service picks who answers something spoken")
        for (sent, isSpoken) in [("run them", true), ("run them now", false)] {
            state.dictationFinalEvent = DictationFinalEvent(id: UUID(), text: "run them ", autoSend: false)
            #expect(state.wasDictated(sent) == isSpoken && !state.wasDictated("run them"), "spoken when nobody changed it, and only once")
        }

        // 5. Disconnected target returns false immediately (no 35s wait)
        state.controlSocketSend = { _, _, _ in ["ok": false, "error": "peer disconnected"] }
        let failed = await state.steerPeers(targetIDs: [installFresh.id], text: "ping")
        #expect(failed == false)
    }

    @Test func popoverAndPeerCatalogHaveZeroClosedVendorOrCoordinatorStrings() throws {
        let appRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for relPath in [
            "Sources/XdiveApp/PopoverView.swift",
            "Sources/XdiveApp/PeerCatalog.swift",
        ] {
            let source = try String(contentsOf: appRoot.appendingPathComponent(relPath), encoding: .utf8)
            for forbidden in [
                "coordinatorSection",
                "resolvedCoordinatorProvider",
                "CoordinatorHeaderWorkingBadge",
                "CoordinatorPulseDots",
                "CoordinatorShimmerLabel",
                "serviceCoordinator",
                "beginCoordinatorThinking",
                "state.ask(",
                "8181",
                "Qwen",
                "qwen",
                "No teammates connected",
                "Mention a teammate",
                "Coordinator",
                "Gemini Live",
                "OpenAI Realtime",
            ] {
                #expect(!source.contains(forbidden), "\(relPath) must not contain '\(forbidden)'")
            }
        }
    }

    @Test func actorSeenBackwardCompatibilityAndOpenDataFields() throws {
        // 1. Legacy JSON without any new fields decodes cleanly
        let legacyJSON = """
        {"id":"peer:1","name":"Legacy Peer","speaking":false,"provider":"custom-p"}
        """
        let legacy = try JSONDecoder().decode(ActorSeen.self, from: Data(legacyJSON.utf8))
        #expect(legacy.id == "peer:1")
        #expect(legacy.name == "Legacy Peer")
        #expect(legacy.harnessKind == nil)
        #expect(legacy.modalities == nil)
        #expect(legacy.operatedTargets == nil)
        #expect(legacy.roomID == nil)
        #expect(legacy.ephemeralRole == nil)
        #expect(legacy.model == nil)
        #expect(legacy.adapterID == nil)

        // 2. Full open-DATA JSON with unseen kind/modalities/targets decodes verbatim
        let openJSON = """
        {
          "id": "peer:v9",
          "name": "Arm Controller",
          "speaking": true,
          "provider": "lab-mesh",
          "on_call": true,
          "harness_kind": "continuous-reactive-v9",
          "modalities": ["neural-bci"],
          "operated_targets": ["robot-arm"],
          "room_id": "lab-floor",
          "ephemeral_role": "referee",
          "model": "model-z",
          "adapter_id": "unseen-99"
        }
        """
        let openPeer = try JSONDecoder().decode(ActorSeen.self, from: Data(openJSON.utf8))
        #expect(openPeer.harnessKind == "continuous-reactive-v9")
        #expect(openPeer.modalities == ["neural-bci"])
        #expect(openPeer.operatedTargets == ["robot-arm"])
        #expect(openPeer.roomID == "lab-floor")
        #expect(openPeer.ephemeralRole == "referee")
        #expect(openPeer.model == "model-z")
        #expect(openPeer.adapterID == "unseen-99")

        // 3. AppState.parseActors handles the same open-DATA fields
        let parsed = AppState.parseActors(from: [
            [
                "id": "peer:v9",
                "name": "Arm Controller",
                "speaking": true,
                "on_call": true,
                "harness_kind": "continuous-reactive-v9",
                "modalities": ["neural-bci"],
                "operated_targets": ["robot-arm"],
                "room_id": "lab-floor",
                "ephemeral_role": "referee",
                "model": "model-z",
                "adapter_id": "unseen-99",
            ],
        ])
        #expect(parsed.count == 1)
        #expect(parsed[0].harnessKind == "continuous-reactive-v9")
        #expect(parsed[0].modalities == ["neural-bci"])
        #expect(parsed[0].operatedTargets == ["robot-arm"])
        #expect(parsed[0].ephemeralRole == "referee")
    }

    @Test func unseenOpenDataCatalogAndRoomPeerRenderWithoutEnumChanges() throws {
        _ = NSApplication.shared
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "unseen-open-data")
        defer { store.removePersistentDomain(forName: suite) }

        let catalogJSON = """
        {
          "ok": true,
          "allow_custom": true,
          "groups": [
            {
              "kind": "experimental-mesh",
              "label": "Mesh",
              "items": [
                {
                  "id": "unseen-99",
                  "name": "Unseen Stream 99",
                  "harness_kind": "continuous-reactive-v9",
                  "modalities": ["neural-bci"],
                  "operated_targets": ["robot-arm"],
                  "default_model": "model-z",
                  "installed": true
                }
              ]
            },
            {
              "kind": "robotics",
              "label": "Robotics",
              "items": [
                {
                  "id": "arm-alpha",
                  "name": "Arm Alpha",
                  "harness_kind": "continuous-reactive-v9",
                  "modalities": ["haptic"],
                  "operated_targets": ["robot-arm"],
                  "default_model": "ctrl-2",
                  "installed": true
                }
              ]
            }
          ]
        }
        """
        let catalog = try JSONDecoder().decode(PeerCatalogPayload.self, from: Data(catalogJSON.utf8))
        #expect(catalog.groups.count == 2)
        #expect(catalog.groups[0].kind == "experimental-mesh")
        #expect(catalog.groups[0].items[0].harnessKind == "continuous-reactive-v9")
        #expect(catalog.groups[0].items[0].modalities == ["neural-bci"])
        #expect(catalog.groups[0].items[0].operatedTargets == ["robot-arm"])

        state.peerCatalog = catalog
        state.actors = [
            ActorSeen(
                id: "peer:unseen-99",
                name: "Unseen Stream 99",
                voice: nil,
                working_on: "Synced",
                speaking: false,
                provider: nil,
                on_call: true,
                harnessKind: "continuous-reactive-v9",
                modalities: ["neural-bci"],
                operatedTargets: ["robot-arm"],
                roomID: "main",
                ephemeralRole: "referee",
                model: "model-z",
                adapterID: "unseen-99"
            ),
        ]

        // Render with open + Add Peer launcher showing unseen group/kind/modality/target
        let outDir = URL(fileURLWithPath: "/tmp/xdive-bucket3-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let img = try renderPopoverPNG(
            state: state,
            colorScheme: .dark,
            appearanceName: .darkAqua,
            initialAddPeerExpanded: true,
            initialAddPeerTab: "experimental-mesh",
            initialSelectedCatalogItemID: "unseen-99",
            outURL: outDir.appendingPathComponent("popover-unseen-open-data-dark.png")
        )
        #expect(img.height > 300)
        #expect(PopoverView.peerSubtitle(for: state.actors[0]) == "model-z")
    }

    @Test func multiRoomFilteringAndSwitching() throws {
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "multi-room")
        defer { store.removePersistentDomain(forName: suite) }

        state.rooms = []
        state.activeRoomID = "main"
        #expect(state.activeRoomDisplayName == "Main")
        state.rooms = [
            RoomSummary(id: "main", name: "Main", peerCount: 2, shared: false),
            RoomSummary(id: "design", name: "Design Review", peerCount: 1, shared: true),
        ]
        state.activeRoomID = "main"
        state.actors = [
            ActorSeen(id: "a1", name: "Peer One", voice: nil, working_on: nil, speaking: false, on_call: true, harnessKind: "continuous-a", roomID: nil),
            ActorSeen(id: "a2", name: "Peer Two", voice: nil, working_on: nil, speaking: false, on_call: true, harnessKind: "turn-b", roomID: "main"),
            ActorSeen(id: "b1", name: "Peer Three", voice: nil, working_on: nil, speaking: false, on_call: true, harnessKind: "mesh-c", roomID: "design"),
        ]

        #expect(state.visibleRoomActors.map(\.id) == ["a1", "a2"])
        #expect(state.activeRoomDisplayName == "Main")

        state.selectRoom(id: "design")
        #expect(state.activeRoomID == "design")
        #expect(state.visibleRoomActors.map(\.id) == ["b1"])
        #expect(state.activeRoomDisplayName == "Design Review")
    }

    /// The service looks for the agents at the top of what it is sent, and an addition it refuses is not kept.
    @Test func anImportedCatalogPackIsSentTheWayTheServiceReadsIt() async throws {
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "catalog-pack")
        defer { store.removePersistentDomain(forName: suite) }
        var sent: [[String: Any]] = []
        var status = 200
        state.peerTransport = { req in
            if req.httpMethod == "POST", let body = req.httpBody {
                sent.append(try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any]))
                let reply = status == 200 ? #"{"ok":true}"# : #"{"ok":false,"error":"no thanks"}"#
                return (Data(reply.utf8), HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            return (Data("{}".utf8), self.makeHTTPResponse(url: req.url!))
        }
        let pack = #"{"pack_id":"team","adapters":[{"id":"a","name":"A"}]}"#
        #expect(await state.importCatalogPack(jsonText: pack, url: nil).ok)
        #expect(sent.last?["pack_id"] as? String == "team")
        #expect((sent.last?["adapters"] as? [[String: Any]])?.count == 1)

        // From an address, the pack itself is sent, not the address.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pack-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"[{"id":"b","name":"B"}]"#.utf8).write(to: file)
        #expect(await state.importCatalogPack(jsonText: nil, url: file.absoluteString).ok)
        #expect((sent.last?["adapters"] as? [[String: Any]])?.first?["id"] as? String == "b")

        let before = sent.count
        #expect(await state.importCatalogPack(jsonText: #"{"name":"empty"}"#, url: nil).ok == false)
        #expect(sent.count == before)
        status = 400
        let refused = await state.importCatalogPack(jsonText: pack, url: nil)
        #expect(!refused.ok)
        #expect(refused.message == "no thanks")
    }

    /// The service takes one layer of percent signs off, and must find the AI's own key under it. Some keys have their own.
    @Test(arguments: ["t3:3f0a", "t3:thread:delegated-task:command%3Amcp%3A7", "seat:cursor:9c1:2"])
    func aRenameNamesTheAIByItsOwnKey(key: String) async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        var sent: URLRequest?
        state.peerTransport = { req in
            sent = req
            return (Data(), self.makeHTTPResponse(url: req.url!))
        }
        await state.persistPeerIdentityRename(canonicalKey: key, name: "Ada")
        let path = try #require(sent?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.percentEncodedPath)
        #expect(path.removingPercentEncoding == "/api/peers/\(key)/identity", "\(path)")
    }

    @Test func voicesMenuFollowsTheRoomWithoutASession() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        var sent: [URLRequest] = []
        state.peerTransport = { req in
            sent.append(req)
            return (Data(), self.makeHTTPResponse(url: req.url!))
        }
        #expect(state.session == nil)
        state.companion.agentVoices = ["Away": "v1"]
        state.voices = [.init(id: "v1", label: "Low", default: true, engine: "one"), .init(id: "v2", label: "High", engine: "one")]
        state.activeRoomID = "work"
        state.actors = [
            .init(id: "a", name: "Writer", voice: "v1", working_on: nil, speaking: false, roomID: "work"),
            .init(id: "human:guest", name: "Guest", voice: nil, working_on: nil, speaking: false, roomID: "work"),
            .init(id: "b", name: "Reader · notes", voice: "record:voice:v2", working_on: nil, speaking: true, roomID: "work", canonicalKey: "chat:2"),
            .init(id: "c", name: "Away", voice: nil, working_on: nil, speaking: false, roomID: "work", rests: true),
            .init(id: "d", name: "Elsewhere", voice: nil, working_on: nil, speaking: false),
        ]
        _ = NSApplication.shared
        let delegate = AppDelegate(state: state)
        let rows = try #require(delegate.agentVoicesMenu().submenu?.items)
        try #require(rows.map(\.title) == ["xdive: Low", "Reader: High", "Writer: Low"])
        for (index, row) in rows.enumerated() {
            let menu = try #require(row.submenu)
            if index > 0 {
                #expect(menu.items.first?.title == "Name…")
                #expect(menu.items.dropFirst().first?.isSeparatorItem == true)
            }
            #expect(menu.items.dropFirst(index == 0 ? 0 : 2).map(\.title) == ["Low", "High"])
            #expect(menu.items.filter { $0.state == .on }.map(\.title) == [index == 1 ? "High" : "Low"])
        }
        rows[0].submenu?.performActionForItem(at: 1)
        #expect(state.ownVoice == "v2" && sent.isEmpty)
        state.voices[0].engine = "other"
        for (index, key) in [(1, "chat:2"), (2, "a")] {
            rows[index].submenu?.performActionForItem(at: index + 1)
            for _ in 0..<100 where sent.count < index { try await Task.sleep(for: .milliseconds(10)) }
            let request = try #require(sent.last)
            #expect(request.url?.path == "/api/peers/\(key)/identity")
            let data = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
            #expect(body == ["voice": "v\(index)", "engine": "one"])
        }
        state.actors[0].voice = "record:voice:missingv1"
        let unknown = try #require(delegate.agentVoicesMenu().submenu?.items.last)
        #expect(unknown.title == "Writer")
        #expect(unknown.submenu?.items.allSatisfy { $0.state == .off } == true)
    }

    /// The voice goes along with the engine whose list the person saw. The service can keep it and answer too late.
    @Test func aVoiceIsOnlyLostWhenTheServiceSaysSo() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        var sent: [String: String]?, now = "x-af_bea", answers = true
        state.peerTransport = { req in
            guard req.httpMethod == "POST" else {
                return (Data(#"{"actors": [{"id": "mcp_1", "canonical_key": "t3:1", "name": "Ada", "voice": "\#(now)"}]}"#.utf8), self.makeHTTPResponse(url: req.url!))
            }
            sent = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
            if !answers { throw URLError(.timedOut) }
            return (Data(), self.makeHTTPResponse(url: req.url!))
        }
        #expect(await state.setVoice("af_ada", from: "one", ofAI: "t3:1") && sent == ["voice": "af_ada", "engine": "one"])
        answers = false
        #expect(await state.setVoice("af_ada", from: nil, ofAI: "t3:1") == false && sent == ["voice": "af_ada"])
        now = "x-af_ada"
        #expect(await state.setVoice("af_ada", from: nil, ofAI: "t3:1"))
        #expect(await state.setVoice("x-af_ada", from: nil, ofAI: "mcp_1"))
    }

    /// What the service refuses isn't shown as kept: the old value comes back, and the person reads why.
    @Test func whatIsNotKeptGoesBackAndIsSaid() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        var code = 500, keyIsKept = false, kept: [String] = []
        state.peerTransport = { req in (Data(#"{"ok": true}"#.utf8), HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!) }
        var isBack = false
        state.syncVoiceSettings(speakReplies: false) { isBack = true }
        for _ in 0..<500 where !isBack { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isBack && state.voiceProblem == "That wasn't saved. Make sure xdive is running.")
        #expect(await state.persistPeerIdentityRename(canonicalKey: "t3:1", name: "Ada") == false)

        let adapter = CustomAdapterRegistrationRequest(name: "Mine", harnessKind: "turn", protocolDialect: nil, endpointURL: "https://a.example.com", command: nil, defaultModel: nil, apiKeyEnv: "MINE_API_KEY")
        let keep: (String, String) -> Bool = { _, account in kept.append(account); return keyIsKept }
        #expect(await state.add(adapter, key: "k", keep: keep) != nil && kept.isEmpty, "no key for somebody who isn't there")
        code = 200
        #expect(await state.add(adapter, key: "k", keep: keep) == "Your Mac didn't save the key. Try again." && kept.count == 1)
        keyIsKept = true
        #expect(await state.add(adapter, key: "k", keep: keep) == nil && kept == ["MINE_API_KEY", "MINE_API_KEY"])
        state.syncVoiceSettings(speakReplies: false)
        for _ in 0..<500 where state.voiceProblem != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.voiceProblem == nil)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("capabilities-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let switches = CapabilitiesSettingsStore(fileURL: file) { _ in ["ok": false] }
        let original = switches.livestreamCameraQuietMode
        switches.setLivestreamQuietMode(!original)
        switches.setLivestreamQuietMode(original)
        switches.setLivestreamQuietMode(!original)
        for _ in 0..<500 where switches.problem == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(switches.livestreamCameraQuietMode == original && switches.problem == "That wasn't saved. Make sure xdive is running.")
        #expect(CapabilitiesSettingsStore(fileURL: file).livestreamCameraQuietMode == original, "and the next start says the same")
    }

    /// For what nobody has touched yet the service names a value of its own. Opening the page turns nothing on by that.
    @Test func openingTheVoicePageTurnsNothingOn() async throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        let says = Data(#"{"ok": true, "speak_replies": true, "speech_rate": 1.35, "muted": false}"#.utf8)
        state.peerTransport = { req in (says, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
        state.voiceMuted = true
        await state.refreshVoiceSettings()
        #expect(!state.voiceOn && state.voiceRate == 0.5 && state.voiceMuted)
        (state.voiceOn, state.voiceRate) = (false, 0.5)
        await state.refreshVoiceSettings()
        #expect(state.voiceOn && state.voiceRate == 1 && state.voiceMuted, "once they are the person's own, the page shows what counts")
    }

    /// A slider moves faster than it's saved. Only the newest value is sent on, and what isn't kept goes back to the last one that was.
    @Test func theNewestValueIsSavedLastAndGoesBackToTheLastOneKept() async throws {
        let saves = SavesInOrder()
        var value = 0, sent: [Int] = []
        func move(to new: Int, isKept: Bool) {
            let before = value
            value = new
            saves.save(back: { value = before }) {
                sent.append(new)
                try? await Task.sleep(for: .milliseconds(20))
                return isKept
            }
        }
        move(to: 1, isKept: true)
        while sent.isEmpty { await Task.yield() }
        for new in 2...5 { move(to: new, isKept: false) }
        #expect(value == 5)
        for _ in 0..<500 where value == 5 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sent == [1, 5] && value == 1)
    }

    @Test func peerCatalogAndRoomWireContracts() async throws {
        let (state, store, suite) = try makeIsolatedState(suiteSuffix: "wire-contract")
        defer { store.removePersistentDomain(forName: suite) }

        var recorded: [(method: String, path: String, body: [String: Any]?)] = []
        state.peerTransport = { req in
            let url = req.url ?? URL(string: "http://127.0.0.1:8765/")!
            let method = req.httpMethod ?? "GET"
            let path = url.path
            let bodyObj = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            recorded.append((method, path, bodyObj))

            switch (method, path) {
            case ("GET", "/api/peer-catalog"):
                let json = """
                {
                  "ok": true,
                  "allow_custom": true,
                  "groups": [
                    {
                      "kind": "live-stream",
                      "label": "Streaming",
                      "items": [
                        {
                          "id": "adapter-1",
                          "name": "Stream Peer Alpha",
                          "harness_kind": "continuous-stream",
                          "modalities": ["audio", "vision"],
                          "operated_targets": ["screen"],
                          "provider": "provider-a",
                          "protocol_dialect": "ws-pcm-v1",
                          "default_model": "alpha-1",
                          "endpoint_url": "wss://example.invalid/live",
                          "installed": true,
                          "billing_tier": "api"
                        }
                      ]
                    }
                  ]
                }
                """
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            case ("POST", "/api/peers/spawn"):
                let json = """
                {
                  "ok": true,
                  "peer": {
                    "id": "peer:spawned-1",
                    "name": "Stream Peer Alpha",
                    "harness_kind": "continuous-stream",
                    "modalities": ["audio", "vision"],
                    "operated_targets": ["screen"],
                    "adapter_id": "adapter-1",
                    "provider": "provider-a",
                    "model": "alpha-2",
                    "room_id": "main",
                    "ephemeral_role": "referee",
                    "status": "Listening"
                  }
                }
                """
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            case ("POST", "/api/peers/peer:spawned-1/role"):
                let roleVal = bodyObj?["role"] as? String
                let roleJSON = roleVal.map { "\"\($0)\"" } ?? "null"
                let json = "{\"ok\":true,\"id\":\"peer:spawned-1\",\"ephemeral_role\":\(roleJSON)}"
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            case ("DELETE", "/api/peers/peer:spawned-1"):
                let json = "{\"ok\":true,\"id\":\"peer:spawned-1\",\"removed\":true}"
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            case ("GET", "/api/rooms"):
                let json = """
                {
                  "ok": true,
                  "active_room_id": "main",
                  "rooms": [
                    {"id": "main", "name": "Main", "peer_count": 2, "shared": false},
                    {"id": "war-room", "name": "War Room", "peer_count": 1, "shared": true}
                  ]
                }
                """
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            case ("POST", "/api/rooms"):
                let json = """
                {
                  "ok": true,
                  "active_room_id": "sprint-42",
                  "room": {"id": "sprint-42", "name": "Sprint 42"}
                }
                """
                return (Data(json.utf8), self.makeHTTPResponse(url: url))

            default:
                return (Data("{}".utf8), self.makeHTTPResponse(url: url, statusCode: 404))
            }
        }

        await state.refreshPeerCatalog()
        #expect(state.peerCatalog?.groups.first?.items.first?.id == "adapter-1")

        let spawned = await state.spawnPeer(
            PeerSpawnRequest(
                name: "Stream Peer Alpha",
                harnessKind: "continuous-stream",
                modalities: ["audio", "vision"],
                operatedTargets: ["screen"],
                adapterID: "adapter-1",
                model: "alpha-2",
                ephemeralRole: "referee"
            )
        )
        #expect(spawned?.id == "peer:spawned-1")
        let spawnedPeer = state.actors.first(where: { $0.id == "peer:spawned-1" })
        #expect(spawnedPeer?.ephemeralRole == "referee")

        let roleSet = await state.setPeerRole(peerID: "peer:spawned-1", role: "scribe")
        #expect(roleSet == true)
        #expect(state.actors.first(where: { $0.id == "peer:spawned-1" })?.ephemeralRole == "scribe")

        let roleCleared = await state.setPeerRole(peerID: "peer:spawned-1", role: nil)
        #expect(roleCleared == true)
        #expect(state.actors.first(where: { $0.id == "peer:spawned-1" })?.ephemeralRole == nil)

        let stopped = await state.stopPeer(peerID: "peer:spawned-1")
        #expect(stopped == true)
        let stillPresent = state.actors.contains(where: { $0.id == "peer:spawned-1" })
        #expect(!stillPresent)

        await state.refreshRooms()
        #expect(state.rooms.count == 2)
        #expect(state.activeRoomID == "main")

        let created = await state.createRoom(name: "Sprint 42")
        #expect(created?.id == "sprint-42")
        #expect(state.activeRoomID == "sprint-42")

        // Verify exact routes & HTTP verbs
        let routes = recorded.map { "\($0.method) \($0.path)" }
        #expect(routes.contains("GET /api/peer-catalog"))
        #expect(routes.contains("POST /api/peers/spawn"))
        #expect(routes.contains("POST /api/peers/peer:spawned-1/role"))
        #expect(routes.contains("DELETE /api/peers/peer:spawned-1"))
        #expect(routes.contains("GET /api/rooms"))
        #expect(routes.contains("POST /api/rooms"))
    }

    @Test func rendersBucket3VisualProofsForAddPeerAndMixedPeersLightAndDark() throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: "/tmp/xdive-bucket3-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // 1. Mixed equal-peer room: 2 concurrent streaming peers + 1 turn-based peer + 1 human + optional ephemeral role tag
        let (mixedState, mixedStore, mixedSuite) = try makeIsolatedState(suiteSuffix: "bucket3-mixed")
        defer { mixedStore.removePersistentDomain(forName: mixedSuite) }
        mixedState.rooms = [
            RoomSummary(id: "main", name: "Main", peerCount: 4, shared: false),
            RoomSummary(id: "lab", name: "Lab", peerCount: 1, shared: true),
        ]
        mixedState.activeRoomID = "main"
        mixedState.actors = [
            ActorSeen(
                id: "stream:alpha",
                name: "Voice Alpha",
                voice: "alloy",
                working_on: "Watching diff",
                speaking: true,
                provider: "provider-a",
                on_call: true,
                harnessKind: "stream",
                modalities: ["audio", "vision"],
                operatedTargets: ["screen"],
                roomID: "main",
                ephemeralRole: "referee",
                model: "alpha-rt"
            ),
            ActorSeen(
                id: "stream:beta",
                name: "Voice Beta",
                voice: "nova",
                working_on: "Listening",
                speaking: false,
                provider: "provider-b",
                on_call: true,
                harnessKind: "stream",
                modalities: ["audio"],
                operatedTargets: ["terminal"],
                roomID: "main",
                model: "beta-live"
            ),
            ActorSeen(
                id: "turn:builder",
                name: "Code Peer",
                voice: nil,
                working_on: "Running swift test",
                speaking: false,
                provider: "provider-c",
                on_call: true,
                harnessKind: "turn",
                modalities: ["text"],
                operatedTargets: ["repo"],
                roomID: "main",
                model: "coder-x"
            ),
            ActorSeen(
                id: "human:alex",
                name: "Alex",
                voice: nil,
                working_on: nil,
                speaking: false,
                provider: "human",
                on_call: true,
                harnessKind: "human",
                modalities: ["audio"],
                roomID: "main"
            ),
        ]

        _ = try renderPopoverPNG(
            state: mixedState,
            colorScheme: .light,
            appearanceName: .aqua,
            outURL: outDir.appendingPathComponent("popover-mixed-peers-light.png")
        )
        _ = try renderPopoverPNG(
            state: mixedState,
            colorScheme: .dark,
            appearanceName: .darkAqua,
            outURL: outDir.appendingPathComponent("popover-mixed-peers-dark.png")
        )

        // 2. Open-DATA + Add Peer launcher showing dynamic groups (including unseen experimental group)
        let (launcherState, launcherStore, launcherSuite) = try makeIsolatedState(suiteSuffix: "bucket3-add-peer")
        defer { launcherStore.removePersistentDomain(forName: launcherSuite) }
        launcherState.peerCatalog = PeerCatalogPayload(
            ok: true,
            allowCustom: true,
            groups: [
                PeerCatalogGroup(
                    kind: "stream",
                    label: "Streaming",
                    items: [
                        PeerCatalogItem(
                            id: "stream-a",
                            name: "Stream Peer A",
                            harnessKind: "stream",
                            modalities: ["audio", "vision"],
                            operatedTargets: ["screen"],
                            provider: "provider-a",
                            defaultModel: "alpha-rt",
                            installed: true,
                            billingTier: "api"
                        ),
                        PeerCatalogItem(
                            id: "stream-b",
                            name: "Stream Peer B",
                            harnessKind: "stream",
                            modalities: ["audio"],
                            operatedTargets: ["terminal"],
                            provider: "provider-b",
                            defaultModel: "beta-live",
                            installed: true,
                            billingTier: "api"
                        ),
                    ]
                ),
                PeerCatalogGroup(
                    kind: "turn",
                    label: "Turn-based",
                    items: [
                        PeerCatalogItem(
                            id: "turn-cli",
                            name: "CLI Peer",
                            harnessKind: "turn",
                            modalities: ["text"],
                            operatedTargets: ["repo"],
                            provider: "provider-c",
                            defaultModel: "coder-x",
                            installed: true,
                            billingTier: "local"
                        ),
                    ]
                ),
                PeerCatalogGroup(
                    kind: "experimental-mesh",
                    label: "Mesh",
                    items: [
                        PeerCatalogItem(
                            id: "unseen-99",
                            name: "Unseen Stream 99",
                            harnessKind: "continuous-reactive-v9",
                            modalities: ["neural-bci"],
                            operatedTargets: ["robot-arm"],
                            defaultModel: "model-z",
                            installed: true
                        ),
                    ]
                ),
            ]
        )

        _ = try renderPopoverPNG(
            state: launcherState,
            colorScheme: .light,
            appearanceName: .aqua,
            initialAddPeerExpanded: true,
            initialAddPeerTab: "stream",
            initialSelectedCatalogItemID: "stream-a",
            outURL: outDir.appendingPathComponent("popover-add-peer-light.png")
        )
        _ = try renderPopoverPNG(
            state: launcherState,
            colorScheme: .dark,
            appearanceName: .darkAqua,
            initialAddPeerExpanded: true,
            initialAddPeerTab: "stream",
            initialSelectedCatalogItemID: "stream-a",
            outURL: outDir.appendingPathComponent("popover-add-peer-dark.png")
        )
    }

    /// Proof renders use a room shaped like the ones people really have: T3 sessions with titles, a live peer, 13 in all.
    private var roomLikeARealMac: [ActorSeen] {
        let sessions: [(String, String)] = [
            ("Sloane", "Neon Invite and Talk Button Lag"), ("Joel", "Decision Dashboard UI Comparison"),
            ("Owen", "X-Dive Mobile and Apple Watch Timeline"), ("Jennifer", "neon lead for lots of stuff"),
            ("Nora", "Matchmaker History and Migration"), ("Cora", "Custom Typeface Shootout"),
            ("Elle", "Organize Brand Canon"), ("Mark", "Unified Creative Direction"),
            ("Colin", "Catalog Skills by Leverage"), ("Jude", "Community App and Identity"),
            ("Sam", "livestream chat ui"), ("Luke", "livestream chat ui"),
        ]
        var room = sessions.enumerated().map { index, session in
            ActorSeen(
                id: "agy:real-\(index)", name: session.0, voice: nil, working_on: nil, speaking: false,
                provider: "antigravity", on_call: true, model: "gemini-4-neon",
                sessionTitle: session.1, harnessId: "t3-code"
            )
        }
        room.append(ActorSeen(
            id: "peer:stream:cascaded", name: "Cascaded Local", voice: nil, working_on: nil, speaking: false,
            provider: "local", on_call: true, harnessKind: "stream", capabilities: ["realtime_stream", "continuous_listen"]
        ))
        return room
    }

    @Test func rendersEqualPeerPopoverProofsInZeroPeerAndTwoPeerLightAndDark() throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: "/tmp/xdive-equal-peer-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let variants: [(label: String, actors: [ActorSeen], decision: CoordinatorDecisionItem?)] = [
            ("0peers", [], nil),
            (
                "2peers",
                Array(roomLikeARealMac.prefix(2)),
                nil
            ),
            ("13peers", roomLikeARealMac, nil),
        ]

        for variant in variants {
            let (state, store, suite) = try makeIsolatedState(suiteSuffix: "proof-\(variant.label)")
            defer { store.removePersistentDomain(forName: suite) }
            state.actors = variant.actors
            if let decision = variant.decision {
                state.pendingDecisions = [decision]
            }

            for (scheme, appearanceName, modeName) in [
                (ColorScheme.light, NSAppearance.Name.aqua, "light"),
                (ColorScheme.dark, NSAppearance.Name.darkAqua, "dark"),
            ] {
                _ = try renderPopoverPNG(
                    state: state,
                    colorScheme: scheme,
                    appearanceName: appearanceName,
                    outURL: outDir.appendingPathComponent("popover-\(variant.label)-\(modeName).png")
                )
            }
        }
    }

    /// Every popover control is one height in every state, so no button can outgrow its neighbours.
    @Test func everyPopoverControlSharesOneHeight() {
        _ = NSApplication.shared
        let variants: [ScreenLookTactileButton] = [
            ScreenLookTactileButton(symbol: "plus", variant: .subtle) {},
            ScreenLookTactileButton(title: "All", variant: .subtle) {},
            ScreenLookTactileButton(title: "Filter", variant: .subtle, isOpen: true, opensMenu: true) {},
            ScreenLookTactileButton(title: "Live", symbol: "waveform", variant: .subtle) {},
            ScreenLookTactileButton(title: "Live", symbol: "waveform", variant: .subtle, isActive: true) {},
            ScreenLookTactileButton(symbol: "arrow.up", variant: .primary) {},
            ScreenLookTactileButton(symbol: "xmark", variant: .subtle) {},
        ]
        for (index, variant) in variants.enumerated() {
            let size = NSHostingView(rootView: variant).fittingSize
            #expect(size.height == ScreenLookControlMetrics.height, "variant \(index)")
        }
    }

    /// The opened composer fits at the minimum width, and the Controls drawer fits within it.
    @Test func controlRowsFitAtMinimumWidth() throws {
        let (state, store, suite) = try makeIsolatedState()
        defer { store.removePersistentDomain(forName: suite) }
        state.actors = roomLikeARealMac
        state.answer = "Accessibility is off."
        state.answerIsProblem = true
        let popover = PopoverView(state: state, initialComposerOpen: true, preferredWidth: PopoverView.minWidth)
        let view = popover
            .environment(\.colorScheme, .dark)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        var image: CGImage?
        try #require(NSAppearance(named: .darkAqua)).performAsCurrentDrawingAppearance { image = renderer.cgImage }
        let img = try #require(image)
        #expect(img.width == Int(PopoverView.minWidth) * 2)
        let controls = ImageRenderer(content: popover.controlsHoverPopoverView
            .environment(\.colorScheme, .dark)
            .environment(\.popoverShotStatic, true))
        controls.scale = renderer.scale
        let drawer = try #require(controls.cgImage)
        #expect(drawer.width <= img.width, "Controls must fit at the minimum popover width")
        let png = try #require(NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]))
        let outDir = URL(fileURLWithPath: "/tmp/xdive-equal-peer-proofs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try png.write(to: outDir.appendingPathComponent("popover-narrow-dark.png"))
    }

    /// The menu names the permission the way System Settings does, and opens it through
    /// `PermissionsModel`, which first asks macOS to list xdive there.
    @Test func permissionNoticeUsesTheNameSystemSettingsShows() {
        let prompt = PopoverView.permissionPrompt(for: "Accessibility is off for xdive.")
        #expect(prompt?.label == "Your AIs can't click or type for you.")
        #expect(prompt?.pane == "Privacy_Accessibility")
        #expect(PopoverView.permissionPrompt(for: "The brain is offline.") == nil)
    }
}
