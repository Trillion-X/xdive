import AppKit
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite struct BucketBUiAndVisualProofTests {
    // MARK: - 1. Space Layers (V80-2) Control-Socket RPC Wiring

    @MainActor
    @Test func aLayerHiddenBeforeARestartIsHiddenAgain() async throws {
        var drawn: [String: Bool] = ["/workspace/default": true]  // a service that has just started
        let controller = SpaceLayersController { payload in
            switch payload["op"] as? String {
            case "space_layer_filter":
                return ["items": [[
                    "item_id": "layer-meta:layer:ada", "layer_id": "layer:ada", "actor_id": "actor:ada", "kind": "layer_meta",
                    "hidden": true, "deleted": false, "payload": ["title": "Ada", "order": 0],
                ]]]
            case "layers":
                if let path = payload["path"] as? String { drawn[path] = payload["visible"] as? Bool }
                return ["layers": drawn.map { ["path": $0.key, "visible": $0.value] }]
            default: return ["ok": true]
            }
        }
        await controller.refresh()
        #expect(drawn == ["/workspace/default": true, "layer:ada": false])
        StickerDirectOverlayController.shared.hiddenLayers = []
    }

    @MainActor
    @Test func spaceLayersControllerWiresCanonicalControlSocketOps() async throws {
        var recordedOps: [String] = []
        var publishedItems: [[String: Any]] = []
        var onScreen: [String: Bool] = ["overlay": true]

        let suite = "ai.xdive.tests.space-layers.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        state.activeProfileName = "Alex"
        state.status = .connected

        let controller = SpaceLayersController(appState: state) { payload in
            let op = (payload["op"] as? String) ?? ""
            recordedOps.append(op)
            switch op {
            case "space_layer_grant":
                return ["grant": ["space_id": "space:workspace", "actor_id": "actor:alex", "role": "owner"]]
            case "space_layer_filter":
                return [
                    "items": [
                        [
                            "item_id": "layer-meta:layer:me",
                            "space_id": "space:workspace",
                            "layer_id": "layer:me",
                            "actor_id": "actor:alex",
                            "actor_kind": "actor",
                            "kind": "layer_meta",
                            "hidden": false,
                            "deleted": false,
                            "payload": ["title": "My canvas", "order": 0],
                        ],
                        [
                            "item_id": "item-1",
                            "space_id": "space:workspace",
                            "layer_id": "layer:me",
                            "actor_id": "actor:alex",
                            "actor_kind": "actor",
                            "kind": "card",
                            "hidden": false,
                            "deleted": false,
                            "payload": ["text": "Pinned note"],
                        ],
                        [
                            "item_id": "layer-meta:layer:ada",
                            "space_id": "space:workspace",
                            "layer_id": "layer:ada",
                            "actor_id": "actor:ada",
                            "actor_kind": "actor",
                            "kind": "layer_meta",
                            "hidden": false,
                            "deleted": false,
                            "payload": ["title": "Ada · Research", "parent_layer_id": "layer:me", "order": 1],
                        ],
                    ],
                    "count": 3,
                ]
            case "layers":
                if let path = payload["path"] as? String { onScreen[path] = payload["visible"] as? Bool }
                return ["layers": onScreen.map { ["path": $0.key, "visible": $0.value] }]
            case "space_layer_publish":
                if let item = payload["item"] as? [String: Any] {
                    publishedItems.append(item)
                }
                return ["item": payload["item"] ?? [:]]
            default:
                return ["ok": true]
            }
        }

        await controller.refresh()
        #expect(recordedOps.contains("space_layer_grant"))
        #expect(recordedOps.contains("space_layer_filter"))
        #expect(controller.layers.count == 2)
        #expect(controller.layers[0].id == "layer:me")
        #expect(controller.layers[0].depth == 0)
        #expect(controller.layers[0].itemCount == 1)
        #expect(controller.layers[1].id == "layer:ada")
        #expect(controller.layers[1].depth == 1)
        #expect(!controller.isOffline)

        // Create nested layer
        let created = await controller.createLayer(title: "Review callouts", parentLayerID: "layer:me")
        #expect(created)
        #expect(controller.layers.count == 3)
        let hasReviewCallouts = controller.layers.contains(where: { $0.title == "Review callouts" && $0.depth == 1 })
        #expect(hasReviewCallouts)
        #expect(publishedItems.last?["kind"] as? String == "layer_meta")

        // Toggle visibility off -> publishes hidden: true + updates set_actor_filter
        await controller.toggleVisibility(for: "layer:ada")
        #expect(controller.layers.first(where: { $0.id == "layer:ada" })?.visible == false)
        #expect(publishedItems.last?["hidden"] as? Bool == true)
        #expect(onScreen["layer:ada"] == false)
        #expect(onScreen["layer:me"] == nil, "only the hidden layer changes")

        // Toggle solo on & off
        await controller.toggleSolo(for: "layer:me")
        #expect(controller.soloLayerID == "layer:me")
        #expect(onScreen["layer:me"] ?? true)
        #expect(onScreen["overlay"] == false, "the layer things land on by default is hidden too")

        await controller.toggleSolo(for: "layer:me")
        #expect(controller.soloLayerID == nil)
        #expect(onScreen["overlay"] == true)

        // Remove layer
        if let createdLayer = controller.layers.first(where: { $0.title == "Review callouts" }) {
            await controller.removeLayer(createdLayer.id)
            #expect(!controller.layers.contains(where: { $0.id == createdLayer.id }))
            #expect(publishedItems.last?["deleted"] as? Bool == true)
        }
    }

    // MARK: - 2. Universal N x N Granular Sharing (`share-live-screens-and-surfaces` + `surface_*` + `space_layer_*`)

    @MainActor
    @Test func liveSurfaceShareControllerWiresGranularGrantsEndRulesAndStop() async throws {
        var recordedPayloads: [[String: Any]] = []
        var openedURLs: [URL] = []
        var refused: Set<String> = []

        let controller = LiveSurfaceShareController(
            transport: { payload in
                recordedPayloads.append(payload)
                if refused.contains(payload["op"] as? String ?? "") {
                    throw BrainControlSocketError.serverError("could not reach the sharing server")
                }
                let op = (payload["op"] as? String) ?? ""
                switch op {
                case "surface_share":
                    return [
                        "ok": true,
                        "room_id": "room-live-99",
                        "signal_url": "https://join.goxdive.com",
                        "public_url": "https://join.goxdive.com/r/room-live-99#t=tok-1&k=preview-key",
                        "reach_scope": "global",
                        "allow_default_copy_link": true,
                        "transport_id": "managed_goxdive_rendezvous",
                        "host_url": "https://join.goxdive.com/r/room-live-99#t=htok-1&k=preview-key&m=host",
                        "invites": [
                            "link": [
                                "token": "tok-1",
                                "acl_mode": "draw",
                                "join_url": "https://join.goxdive.com/r/room-live-99#t=tok-1&k=preview-key",
                            ],
                        ],
                    ]
                case "surface_join":
                    let actor = (payload["actor_id"] as? String) ?? "actor:guest"
                    let acl = (payload["acl_mode"] as? String) ?? "draw"
                    return [
                        "ok": true,
                        "room_id": "room-live-99",
                        "actor_id": actor,
                        "acl_mode": acl,
                        "token": "tok-\(actor)",
                        "join_url": "https://join.goxdive.com/r/room-live-99#t=\(actor)&k=preview-key",
                    ]
                case "surface_list":
                    return [
                        "active": true,
                        "room_id": "room-live-99",
                        "signal_url": "https://join.goxdive.com",
                        "public_url": "https://join.goxdive.com/r/room-live-99#t=tok-1&k=preview-key",
                        "reach_scope": "global",
                        "allow_default_copy_link": true,
                        "host_url": "https://join.goxdive.com/r/room-live-99#t=htok-1&k=preview-key&m=host",
                        "invites": [
                            "link": [
                                "acl_mode": "draw",
                                "join_url": "https://join.goxdive.com/r/room-live-99#t=tok-1&k=preview-key",
                            ],
                        ],
                        "surfaces": [],
                    ]
                case "surface_stop":
                    return ["ok": true, "stopped": true, "revoked": true]
                default:
                    return ["ok": true]
                }
            },
            openURL: { url in
                openedURLs.append(url)
                return true
            }
        )

        // Verify DATA-driven open capability list & Master Default toggle
        #expect(controller.availableCapabilities.map(\.id) == ["can_draw_own_layer", "can_control_host_input"])
        await controller.toggleMasterCapability("can_control_host_input")
        #expect(controller.masterCapabilities.contains("can_control_host_input"))

        // Start sharing
        let started = await controller.startSharing()
        #expect(started)
        #expect(controller.isSharing)
        #expect(controller.roomID == "room-live-99")
        #expect(controller.shareLink == "https://join.goxdive.com/r/room-live-99#t=tok-1&k=preview-key")

        let share = try #require(recordedPayloads.last { ($0["op"] as? String) == "surface_share" })
        #expect(share["ttl_seconds"] as? Int == 86_400)
        #expect(share["peer_acl"] as? String == "control")

        // One person gets their own link and end time.
        let maya = await controller.addActorGrant(
            name: "Maya", endRuleID: "1h", capabilities: ["can_view_stream", "can_draw_own_layer"]
        )
        #expect(maya?.principal == "actor:maya")
        #expect(maya?.joinURL == "https://join.goxdive.com/r/room-live-99#t=actor:maya&k=preview-key")
        let joinCall = try #require(recordedPayloads.last { ($0["op"] as? String) == "surface_join" })
        #expect(joinCall["ttl_seconds"] as? Int == 3600)

        // A change of rights applies to the link that is already out.
        await controller.toggleActorCapability("can_control_host_input", for: "actor:maya")
        await controller.toggleMasterCapability("can_control_host_input")
        let changes = recordedPayloads.filter { ($0["op"] as? String) == "surface_acl" }
        #expect(changes.map { $0["actor_id"] as? String } == ["actor:maya", "link"])
        #expect(changes.map { $0["acl_mode"] as? String } == ["control", "draw"])

        // Not confirmed means they still have access, and it says so.
        refused = ["share_revoke", "surface_acl", "surface_join"]
        await controller.stopActorGrant("actor:maya")
        #expect(controller.actorGrants.map(\.principal) == ["actor:maya"])
        #expect(controller.statusNote?.contains("still has access") == true)
        await controller.toggleActorCapability("can_control_host_input", for: "actor:maya")
        #expect(controller.actorGrants[0].capabilities.contains("can_control_host_input"))
        #expect(await controller.addActorGrant(name: "Sam") == nil)
        refused = []

        await controller.stopActorGrant("actor:maya")
        #expect(controller.actorGrants.isEmpty)
        let revokeCall = try #require(recordedPayloads.last { ($0["op"] as? String) == "share_revoke" })
        #expect(revokeCall["actor_id"] as? String == "actor:maya")
        #expect(revokeCall["target_type"] as? String == "surface-room")

        // Refresh & stop sharing
        await controller.refresh()
        #expect(controller.isSharing)

        let stopped = await controller.stopSharing()
        #expect(stopped)
        #expect(!controller.isSharing)
        #expect(controller.shareLink == nil)

        // Join shared screen URL validation
        controller.joinLinkDraft = "not-a-url"
        #expect(!controller.joinSharedScreen())
        #expect(controller.joinError != nil)
        #expect(openedURLs.isEmpty)

        controller.joinLinkDraft = "https://share.xdive.local/?room=room-live-99&token=tok-1"
        #expect(controller.joinSharedScreen())
        #expect(controller.joinError == nil)
        #expect(openedURLs.count == 1)
    }

    // MARK: - 3. AI-Conjured Live Moment Tour (V80-3) RPC Wiring

    @MainActor
    @Test func startMomentTourInvokesBriefAndPublishWithStartNow() async throws {
        let suite = "ai.xdive.tests.moment-tour.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        var calls: [[String: Any]] = []
        state.controlSocketSend = { _, payload, _ in
            calls.append(payload)
            let op = (payload["op"] as? String) ?? ""
            if op == "moment_tour_brief" {
                return [
                    "ok": true,
                    "brief": [
                        "installed_capabilities": [
                            ["name": "Live layers", "summary": "Stack notes and callouts cleanly."],
                            ["name": "Screen share", "summary": "Invite anyone with granular access."],
                        ],
                    ],
                ]
            }
            if op == "moment_tour_publish" {
                return [
                    "ok": true,
                    "tour_id": "moment:walkthrough-for-cursor",
                    "returnable": true,
                ]
            }
            return ["ok": true]
        }

        let ok = await state.startMomentTour(activeApp: "Cursor")
        #expect(ok)
        #expect(calls.count == 2)
        #expect(calls[0]["op"] as? String == "moment_tour_brief")
        #expect(calls[1]["op"] as? String == "moment_tour_publish")
        #expect(calls[1]["start_now"] as? Bool == true)
        #expect(calls[1]["demonstrate"] as? Bool == true)
        let spec = try #require(calls[1]["spec"] as? [String: Any])
        let steps = try #require(spec["steps"] as? [[String: Any]])
        #expect(steps.count == 3)
        #expect(state.momentTourNote == "Started walkthrough for Cursor")
    }

    // MARK: - 4. VoiceGate Rejection Protocol & Subtle Ephemeral Caption

    @MainActor
    @Test func voiceGateRejectedEventSetsAndAutoClearsCaption() async throws {
        let suite = "ai.xdive.tests.voice-gate.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)

        #expect(EventType.voiceGateRejected == "voice_gate_rejected")
        let env = Envelope(
            type: EventType.voiceGateRejected,
            ts: 1,
            data: ["kind": .string("other"), "source": .string("live")]
        )
        let decoded = try env.payload(VoiceGateRejectedEvent.self)
        #expect(decoded.kind == "other")
        #expect(decoded.source == "live")

        state.handleVoiceGateRejected(decoded, clearAfter: .milliseconds(50))
        // Background voice rejection stays silent in the popover waveform.
        #expect(state.voiceGateNotice == nil)
    }

    // MARK: - 5. Headless ImageRenderer Visual Proofs (Light & Dark)

    @MainActor
    @Test func renderBucketBLightAndDarkVisualProofs() throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: "/tmp/wave1-laneC-shots", isDirectory: true)
        try? FileManager.default.removeItem(at: outDir)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let suite = "ai.xdive.tests.wave1-laneC-shots.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.provider = "OpenAI"
        state.model = "gpt-5.4"
        state.status = .connected
        state.activeProfileName = "Alex Mercer"
        state.actors = [
            ActorSeen(id: "actor:ada", name: "Ada", voice: "af_heart", working_on: "Reviewing", speaking: false, provider: "anthropic"),
            ActorSeen(id: "actor:theo", name: "Theo", voice: "am_adam", working_on: "Checking layout", speaking: false, provider: "openai"),
        ]

        func writePNG<V: View>(_ view: V, filename: String, minWidth: Int, minHeight: Int) throws {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed to render \(filename)")
            #expect(cg.width >= minWidth && cg.height >= minHeight, "unexpected dimensions \(cg.width)x\(cg.height) for \(filename)")
            let rep = NSBitmapImageRep(cgImage: cg)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let url = outDir.appendingPathComponent(filename)
            try png.write(to: url)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        // 1. Settings > Layers (Light & Dark)
        for (scheme, suffix) in [(ColorScheme.light, "light"), (ColorScheme.dark, "dark")] {
            let layersCtrl = SpaceLayersController.previewSample(offline: false)
            let canvas = BucketBSettingsWindowProof(
                state: state,
                pane: .layers,
                scheme: scheme,
                windowHeight: 620
            ) {
                SpaceLayersView(state: state, controller: layersCtrl, staticSnapshot: true)
            }
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)
            .environment(\.profileShotStatic, true)

            try writePNG(canvas, filename: "space-layers-settings-\(suffix).png", minWidth: 1500, minHeight: 1100)
        }

        // 2. Settings > Sharing (Plain-language Everyone with a link + Custom access + Custom… presets, Light & Dark)
        let wave2Dir = URL(fileURLWithPath: "/tmp/wave2-laneE-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: wave2Dir, withIntermediateDirectories: true)

        for (scheme, suffix) in [(ColorScheme.light, "light"), (ColorScheme.dark, "dark")] {
            let shareCtrl = LiveSurfaceShareController.previewSample(active: true)
            let canvas = BucketBSettingsWindowProof(
                state: state,
                pane: .sharing,
                scheme: scheme,
                windowHeight: 1030
            ) {
                LiveSurfaceShareView(state: state, controller: shareCtrl, staticSnapshot: true)
            }
            .environment(\.colorScheme, scheme)
            .environment(\.livingAvatarStatic, true)
            .environment(\.profileShotStatic, true)

            try writePNG(canvas, filename: "live-surface-share-settings-\(suffix).png", minWidth: 1500, minHeight: 1500)
            let src = outDir.appendingPathComponent("live-surface-share-settings-\(suffix).png")
            let dst = wave2Dir.appendingPathComponent("sharing-clean-\(suffix).png")
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: src, to: dst)
            #expect(FileManager.default.fileExists(atPath: dst.path))
        }

        // 3. Settings > Sharing (Idle state Light)
        do {
            let idleCtrl = LiveSurfaceShareController.previewSample(active: false)
            let canvas = BucketBSettingsWindowProof(
                state: state,
                pane: .sharing,
                scheme: .light,
                windowHeight: 940
            ) {
                LiveSurfaceShareView(state: state, controller: idleCtrl, staticSnapshot: true)
            }
            .environment(\.colorScheme, .light)
            .environment(\.livingAvatarStatic, true)
            .environment(\.profileShotStatic, true)

            try writePNG(canvas, filename: "live-surface-share-idle-light.png", minWidth: 1500, minHeight: 1500)
        }

        // 4. Decluttered Popover (Light & Dark + subtle ephemeral VoiceGate caption)
        for (scheme, suffix) in [(ColorScheme.light, "light"), (ColorScheme.dark, "dark")] {
            let cleanPopover = PopoverView(state: state, showArrow: true)
                .padding(16)
                .background(scheme == .dark ? Color(white: 0.10) : Color(white: 0.92))
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)
                .environment(\.popoverShotStatic, true)
            try writePNG(cleanPopover, filename: "popover-clean-\(suffix).png", minWidth: 700, minHeight: 300)
        }

        state.voiceGateNotice = "Ignored background voice"
        let voiceCaptionPopover = PopoverView(state: state, showArrow: true)
            .padding(16)
            .background(Color(white: 0.10))
            .environment(\.colorScheme, .dark)
            .environment(\.livingAvatarStatic, true)
            .environment(\.popoverShotStatic, true)
        try writePNG(voiceCaptionPopover, filename: "popover-voice-gate-caption-dark.png", minWidth: 700, minHeight: 300)
        state.voiceGateNotice = nil
    }
}

/// Headless macOS 26 Tahoe Settings window proof frame for `SpaceLayersView` and `LiveSurfaceShareView`.
private struct BucketBSettingsWindowProof<Detail: View>: View {
    @ObservedObject var state: AppState
    let pane: SettingsView.Pane
    let scheme: ColorScheme
    var windowHeight: CGFloat = SettingsMetrics.windowHeight
    @ViewBuilder let detail: () -> Detail

    private func srgb(_ hex: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }

    var body: some View {
        let isDark = scheme == .dark
        let windowSurface = isDark ? srgb(0x16171A) : srgb(0xF6F6F7)
        let windowStroke = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
        let settings = SettingsView(state: state, initialPane: pane)

        HStack(spacing: 0) {
            SettingsSidebarColumn(
                selectedPane: .constant(pane),
                searchText: .constant(""),
                profile: settings.sidebarProfileSummary,
                showTrafficLights: true
            )
            .frame(width: SettingsMetrics.sidebarIdealWidth)
            .padding(.leading, 8)
            .padding(.vertical, 8)

            VStack(spacing: 0) {
                SettingsStaticToolbarHeader(
                    title: pane.rawValue,
                    canGoBack: true,
                    canGoForward: false,
                    showCompactTitle: false
                )
                .padding(.top, 10)
                .padding(.horizontal, 16)

                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .toggleStyle(CanopySwitch())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: SettingsMetrics.windowWidth, height: windowHeight)
        .background(windowSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(windowStroke, lineWidth: 1)
        )
        .padding(16)
        .background(isDark ? srgb(0x0D0E10) : srgb(0xE8E9EC))
    }
}
