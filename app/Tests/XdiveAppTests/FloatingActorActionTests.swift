import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private final class RecordedControlCall: @unchecked Sendable {
    struct Entry {
        let socketPath: String
        let op: String
        let actorID: String?
        let actorName: String?
        let harnessID: String?
        let provider: String?
        let text: String?
        let modality: String?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(socketPath: String, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(
            socketPath: socketPath,
            op: (payload["op"] as? String) ?? "",
            actorID: payload["actor_id"] as? String,
            actorName: payload["actor_name"] as? String,
            harnessID: payload["harness_id"] as? String,
            provider: payload["provider"] as? String,
            text: payload["text"] as? String,
            modality: payload["modality"] as? String
        ))
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

@Suite struct FloatingActorActionTests {

    @MainActor
    @Test func clickingAndRightClickingFloatingActorBadgeOpensPopoverWithLiveHostPinnedFirstAndOnCallStatus() async throws {
        let suite = "ai.xdive.floating-actor-click-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let recorder = RecordedControlCall()

        let harnessesPayload: [[String: Any]] = [
            [
                "id": "t3-code",
                "name": "T3 Code",
                "provider": "t3-code",
                "category": "ide",
                "app_path": "/Applications/T3 Code (Nightly).app",
                "launch_kind": "app",
                "is_host": true,
            ],
            [
                "id": "antigravity",
                "name": "Antigravity",
                "provider": "antigravity",
                "category": "ide",
                "app_path": "/Applications/Antigravity.app",
                "launch_kind": "app",
                "is_host": false,
            ],
            [
                "id": "claude-code",
                "name": "Claude Code",
                "provider": "claude",
                "category": "cli",
                "binary_path": "/usr/local/bin/claude",
                "launch_kind": "terminal",
                "is_host": false,
            ],
        ]

        state.controlSocketSend = { socketPath, payload, _ in
            recorder.record(socketPath: socketPath, payload: payload)
            let op = (payload["op"] as? String) ?? ""
            if op == "installed_harnesses" {
                return ["ok": true, "harnesses": harnessesPayload]
            }
            return ["ok": true]
        }

        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Shipping V80-23B",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let diskCodex = ActorSeen(
            id: "proc:codex:512",
            name: "Codex",
            voice: nil,
            working_on: "Idle on disk",
            speaking: false,
            provider: "openai",
            on_call: false
        )
        state.actors = [neon, diskCodex]

        // Overlay model syncs live actors automatically from AppState.
        #expect(state.overlay.model.floatingActors.map(\.id) == ["present:mcp_neon", "proc:codex:512"])

        // 1. Left-click on floating actor cursor badge opens popover for that actor (composer collapsed by default).
        let badgeRect = CGRect(x: 420, y: 260, width: 118, height: 30)
        state.overlay.presentActorActions(
            for: neon,
            anchorRect: badgeRect,
            expandMessage: false,
            openPanelWindow: false
        )

        // Wait briefly for async installed_harnesses load to land on MainActor.
        for _ in 0..<25 where state.overlay.floatingActorActions.state.installedHarnesses.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let actionState = state.overlay.floatingActorActions.state
        #expect(actionState.isPresented == true)
        #expect(actionState.actor?.id == "present:mcp_neon")
        #expect(actionState.messageExpanded == false)
        #expect(ActiveActors.isOnCall(try #require(actionState.actor), connectedNames: actionState.connectedNames) == true)
        #expect(ActiveActors.callStatusLabel(for: try #require(actionState.actor), connectedNames: actionState.connectedNames) == "On the call")
        #expect(actionState.installedHarnesses.count == 3)
        #expect(actionState.installedHarnesses.first?.id == "t3-code")
        #expect(actionState.installedHarnesses.first?.is_host == true)

        // 2. Right-click on the floating actor badge opens with inline Message composer already expanded.
        state.overlay.presentActorActions(
            for: neon,
            anchorRect: badgeRect,
            expandMessage: true,
            openPanelWindow: false
        )
        #expect(actionState.isPresented == true)
        #expect(actionState.actor?.id == "present:mcp_neon")
        #expect(actionState.messageExpanded == true)

        // 3. Clicking a non-call actor badge reflects "Not on call yet".
        state.overlay.presentActorActions(
            for: diskCodex,
            anchorRect: CGRect(x: 560, y: 260, width: 110, height: 30),
            expandMessage: false,
            openPanelWindow: false
        )
        #expect(actionState.actor?.id == "proc:codex:512")
        #expect(ActiveActors.isOnCall(try #require(actionState.actor), connectedNames: actionState.connectedNames) == false)
        #expect(ActiveActors.callStatusLabel(for: try #require(actionState.actor), connectedNames: actionState.connectedNames) == "Not on call yet")

        // Clicking the same actor again toggles the floating card cleanly closed.
        state.overlay.presentActorActions(
            for: diskCodex,
            anchorRect: CGRect(x: 560, y: 260, width: 110, height: 30),
            expandMessage: false,
            openPanelWindow: false
        )
        #expect(actionState.isPresented == false)
        #expect(actionState.actor == nil)
    }

    @MainActor
    @Test func inlineMessageRoutesThroughActorSteerAndHarnessSelectionRoutesThroughActorOpenIn() async throws {
        let suite = "ai.xdive.floating-actor-routing-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let recorder = RecordedControlCall()

        state.controlSocketSend = { socketPath, payload, _ in
            recorder.record(socketPath: socketPath, payload: payload)
            return ["ok": true]
        }

        let ada = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_heart",
            working_on: "Reviewing overlay PR",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        state.actors = [ada]

        state.overlay.presentActorActions(
            for: ada,
            anchorRect: CGRect(x: 300, y: 200, width: 108, height: 30),
            expandMessage: true,
            openPanelWindow: false
        )

        // Inline message routes cleanly through `actor_steer` (non-blocking).
        let sent = await state.overlay.floatingActorActions.sendMessage("Please check dark mode contrast too")
        #expect(sent == true)

        let steerCalls = recorder.snapshot().filter { $0.op == "actor_steer" }
        #expect(steerCalls.count == 1)
        #expect(steerCalls.first?.actorID == "present:mcp_ada")
        #expect(steerCalls.first?.text == "Please check dark mode contrast too")
        #expect(steerCalls.first?.modality == "text")

        // Picking an installed harness routes through `actor_open_in` and dismisses the floating card.
        let chosen = InstalledHarnessItem(
            id: "t3-code",
            name: "T3 Code",
            provider: "t3-code",
            category: "ide",
            app_path: "/Applications/T3 Code (Nightly).app",
            launch_kind: "app",
            is_host: true
        )
        state.overlay.floatingActorActions.selectHarness(chosen)
        #expect(state.overlay.floatingActorActions.isPresented == false)

        // Wait briefly for the non-blocking fire-and-forget `actor_open_in` task.
        for _ in 0..<25 where !recorder.snapshot().contains(where: { $0.op == "actor_open_in" }) {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let openCalls = recorder.snapshot().filter { $0.op == "actor_open_in" }
        #expect(openCalls.count == 1)
        #expect(openCalls.first?.actorID == "present:mcp_ada")
        #expect(openCalls.first?.actorName == "Ada")
        #expect(openCalls.first?.harnessID == "t3-code")
        #expect(openCalls.first?.provider == "claude")
    }

    @Test func emptyDesktopRemains100PercentClickThroughWhileSmallActorBadgesCaptureClicks() {
        let model = BuddyModel()
        model.visible = true

        let badgeA = CGRect(x: 420, y: 260, width: 112, height: 30)
        let badgeB = CGRect(x: 920, y: 540, width: 108, height: 30)
        model.setActorBadgeRects(["present:mcp_neon": badgeA, "present:mcp_ada": badgeB], for: 1)
        // Display 2 reporting empty must not clobber display 1's badges.
        model.setActorBadgeRects([:], for: 2)
        #expect(model.actorBadgeRects.count == 2)

        // Hovering over either small actor badge enables mouse capture so left/right click works.
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 470, y: 275),
            visible: model.visible,
            pillRect: nil,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: false
        ) == true)
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 960, y: 555),
            visible: model.visible,
            pillRect: nil,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: false
        ) == true)

        // Every empty desktop point stays 100% click-through (ignoresMouseEvents == true).
        let emptyDesktopPoints: [CGPoint] = [
            CGPoint(x: 50, y: 50),
            CGPoint(x: 420, y: 310),
            CGPoint(x: 700, y: 400),
            CGPoint(x: 1380, y: 820),
        ]
        for pt in emptyDesktopPoints {
            #expect(OverlayController.shouldCaptureMouseEvents(
                pointer: pt,
                visible: model.visible,
                pillRect: nil,
                actorBadgeRects: model.actorBadgeRects,
                isDraggingPill: false
            ) == false, "empty desktop point \(pt) must stay 100% click-through")
        }

        // Hidden overlay never captures mouse events even directly over stale badge coords.
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 470, y: 275),
            visible: false,
            pillRect: nil,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: false
        ) == false)

        // Placement calculation clamps cleanly inside screen visibleFrame and flips above near bottom edge.
        let visibleQuartz = CGRect(x: 0, y: 25, width: 1440, height: 835)
        let cardSize = CGSize(width: ActorQuickActionCard.fixedWidth, height: 140)
        let nearTop = FloatingActorPopoverPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: CGRect(x: 420, y: 200, width: 112, height: 30),
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: 900
        )
        #expect(nearTop.flippedAbove == false)
        #expect(nearTop.cardFrameQuartz.minY >= 230)
        #expect(nearTop.cardFrameQuartz.maxX <= visibleQuartz.maxX - FloatingActorPopoverPlacement.screenEdgeMargin)

        let nearBottomRight = FloatingActorPopoverPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: CGRect(x: 1350, y: 800, width: 100, height: 30),
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: 900
        )
        #expect(nearBottomRight.flippedAbove == true)
        #expect(nearBottomRight.cardFrameQuartz.maxY <= 800)
        #expect(nearBottomRight.cardFrameQuartz.maxX <= visibleQuartz.maxX - FloatingActorPopoverPlacement.screenEdgeMargin + 0.5)
    }

    @MainActor
    @Test func renderFloatingCursorActionsVisualProofInDarkAndLightModes() throws {
        _ = NSApplication.shared

        let outDir = URL(fileURLWithPath: "/tmp/v80-23b-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Coordinating floating cursor actions",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        let ada = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_heart",
            working_on: "Speaking live",
            speaking: true,
            provider: "claude",
            on_call: true
        )
        let codex = ActorSeen(
            id: "proc:codex:42",
            name: "Codex",
            voice: nil,
            working_on: "Idle in terminal",
            speaking: false,
            provider: "openai",
            on_call: false
        )

        let installedHarnesses: [InstalledHarnessItem] = [
            InstalledHarnessItem(
                id: "t3-code",
                name: "T3 Code",
                provider: "t3-code",
                category: "ide",
                app_path: "/Applications/T3 Code (Nightly).app",
                launch_kind: "app",
                is_host: true
            ),
            InstalledHarnessItem(
                id: "antigravity",
                name: "Antigravity",
                provider: "antigravity",
                category: "ide",
                app_path: "/Applications/Antigravity.app",
                launch_kind: "app",
                is_host: false
            ),
            InstalledHarnessItem(
                id: "claude-desktop",
                name: "Claude",
                provider: "claude",
                category: "desktop",
                app_path: "/Applications/Claude.app",
                launch_kind: "app",
                is_host: false
            ),
            InstalledHarnessItem(
                id: "cursor",
                name: "Cursor",
                provider: "cursor",
                category: "ide",
                app_path: "/Applications/Cursor.app",
                launch_kind: "app",
                is_host: false
            ),
            InstalledHarnessItem(
                id: "terminal",
                name: "Terminal",
                provider: "local",
                category: "cli",
                app_path: "/System/Applications/Utilities/Terminal.app",
                launch_kind: "terminal",
                is_host: false
            ),
            InstalledHarnessItem(
                id: "opencode",
                name: "OpenCode",
                provider: "opencode",
                category: "cli",
                binary_path: "/usr/local/bin/opencode",
                launch_kind: "terminal",
                is_host: false
            ),
            InstalledHarnessItem(
                id: "pi",
                name: "Pi",
                provider: "pi",
                category: "cli",
                binary_path: "/usr/local/bin/pi",
                launch_kind: "terminal",
                is_host: false
            ),
        ]

        let configs: [(scheme: ColorScheme, appearance: NSAppearance.Name, filename: String)] = [
            (.dark, .darkAqua, "floating-cursor-actions-dark.png"),
            (.light, .aqua, "floating-cursor-actions-light.png"),
        ]

        for cfg in configs {
            let isDark = cfg.scheme == .dark
            let canvasBg = isDark
                ? Color(red: 0.055, green: 0.058, blue: 0.068)
                : Color(red: 0.925, green: 0.933, blue: 0.949)

            let scene = VStack(alignment: .leading, spacing: 18) {
                // Row 1: Floating on-screen actor cursor / avatar pills over the desktop
                HStack(spacing: 12) {
                    FloatingActorCursorBadge(
                        actor: neon,
                        speechLevel: 0.25,
                        selected: true,
                        showCursorArrow: true,
                        onInteract: { _ in }
                    )
                    FloatingActorCursorBadge(
                        actor: ada,
                        speechLevel: 0.65,
                        selected: false,
                        showCursorArrow: false,
                        onInteract: { _ in }
                    )
                    FloatingActorCursorBadge(
                        actor: codex,
                        speechLevel: 0,
                        selected: false,
                        showCursorArrow: false,
                        onInteract: { _ in }
                    )
                }

                // Row 2: Active on-call ActorQuickActionCard (with inline Message expanded)
                // + Open-in scrollable installed harness popover + Not-on-call Invite card
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        ActorQuickActionCard(
                            actor: neon,
                            installedHarnesses: installedHarnesses,
                            openInPresented: .constant(false),
                            messageExpanded: .constant(true),
                            speechLevel: 0.25,
                            initialMessageDraft: "Focus on the overlay tests next",
                            onOpenIn: { _, _ in },
                            onSendMessage: { _, _ in true },
                            onInvite: { _ in },
                            onLeave: { _ in },
                            onDismiss: {}
                        )

                        // Anchored Open-in popover (installed-only harnesses, live host pinned first)
                        AgentOpenInPopover(
                            actorName: neon.name,
                            harnesses: installedHarnesses,
                            loading: false,
                            staticRender: true,
                            onSelect: { _ in }
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                                .strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.11), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(isDark ? 0.42 : 0.14), radius: 16, y: 6)
                        .padding(.leading, 84)
                    }

                    ActorQuickActionCard(
                        actor: codex,
                        installedHarnesses: installedHarnesses,
                        openInPresented: .constant(false),
                        messageExpanded: .constant(false),
                        speechLevel: 0,
                        onOpenIn: { _, _ in },
                        onSendMessage: { _, _ in true },
                        onInvite: { _ in },
                        onLeave: { _ in },
                        onDismiss: {}
                    )
                }
            }
            .padding(24)
            .background(canvasBg)
            .environment(\.colorScheme, cfg.scheme)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: scene)
            renderer.scale = 2

            let appearance = try #require(NSAppearance(named: cfg.appearance))
            var cgImage: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                cgImage = renderer.cgImage
            }
            let image = try #require(cgImage, "Failed to render \(cfg.filename)")
            #expect(image.width >= 1000 && image.height >= 600, "Unexpected PNG dimensions \(image.width)x\(image.height)")

            let rep = NSBitmapImageRep(cgImage: image)
            let pngData = try #require(rep.representation(using: .png, properties: [:]))
            let outURL = outDir.appendingPathComponent(cfg.filename)
            try pngData.write(to: outURL)

            // Verify zero ImageRenderer yellow prohibition placeholder boxes anywhere in the rendered PNG.
            var yellowPlaceholderPixels = 0
            for y in stride(from: 0, to: image.height, by: 4) {
                for x in stride(from: 0, to: image.width, by: 4) {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.redComponent > 0.94 && c.greenComponent > 0.72 && c.greenComponent < 0.88 && c.blueComponent < 0.08 {
                        yellowPlaceholderPixels += 1
                    }
                }
            }
            #expect(yellowPlaceholderPixels == 0, "Found \(yellowPlaceholderPixels) yellow placeholder pixels in \(cfg.filename)")

            // Verify pure #FFFFFF white light card (zero yellow/beige cast) in Light mode.
            if !isDark {
                // Sample inside the right-hand card's clean header background.
                let sampleX = min(image.width - 60, Int(Double(image.width) * 0.75))
                let sampleY = 166
                let px = try #require(rep.colorAt(x: sampleX, y: sampleY)?.usingColorSpace(.sRGB))
                #expect(px.redComponent > 0.98 && px.greenComponent > 0.98 && px.blueComponent > 0.98,
                        "Light mode card must be pure #FFFFFF white, got r=\(px.redComponent) g=\(px.greenComponent) b=\(px.blueComponent)")
                #expect(abs(px.redComponent - px.blueComponent) < 0.015,
                        "Light mode card must have zero yellow/beige cast, got r=\(px.redComponent) b=\(px.blueComponent)")
            }
        }
    }

    @MainActor @Test func floatingVoiceOrbDefaultsHiddenPersistsToggleAndControlsOverlay() throws {
        let suite = "ai.xdive.floating-orb-setting-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        #expect(state.showFloatingVoiceOrb == false)
        #expect(state.overlay.model.visible == false)

        // Toggling ON persists and immediately makes the intact overlay visible.
        state.showFloatingVoiceOrb = true
        #expect(state.overlay.model.visible == true)
        #expect(store.object(forKey: "showFloatingVoiceOrb") as? Bool == true)

        // Fresh launch restores the persisted ON state.
        let relaunched = AppState(store: store)
        #expect(relaunched.showFloatingVoiceOrb == true)
        #expect(relaunched.overlay.model.visible == true)

        // Toggling OFF hides it again.
        relaunched.showFloatingVoiceOrb = false
        #expect(relaunched.overlay.model.visible == false)
        #expect(store.object(forKey: "showFloatingVoiceOrb") as? Bool == false)

        // Settings sidebar search finds the General pane for "floating voice orb".
        #expect(SettingsView.Pane.matching("floating voice orb").contains(.general))
    }

    @MainActor @Test func fetchInstalledHarnessesDecodesLiveNineItemEnvelope() async throws {
        let suite = "ai.xdive.live-harnesses-envelope.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let liveReplyJSON = #"""
        {"value":{"count":9,"harnesses":[{"accepts_workspace_arg":false,"app_path":"/Applications/Antigravity.app","binary_path":"/usr/local/bin/agy","category":"ide","cli_resume_flag":["--conversation"],"id":"antigravity","is_host":false,"launch_kind":"app","name":"Antigravity","provider":"antigravity","terminal":null},{"accepts_workspace_arg":false,"app_path":"/Applications/Claude.app","binary_path":"/usr/local/bin/claude","category":"cli","cli_resume_flag":["--resume"],"id":"claude-code","is_host":false,"launch_kind":"terminal","name":"Claude Code","provider":"claude","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":"/Applications/ChatGPT.app","binary_path":"/usr/local/bin/codex","category":"cli","cli_resume_flag":["resume"],"id":"codex","is_host":false,"launch_kind":"terminal","name":"Codex","provider":"openai","terminal":"terminal"},{"accepts_workspace_arg":true,"app_path":"/Applications/Cursor.app","binary_path":"/usr/local/bin/cursor","category":"ide","cli_resume_flag":["--resume"],"id":"cursor","is_host":false,"launch_kind":"app","name":"Cursor","provider":"cursor","terminal":null},{"accepts_workspace_arg":false,"app_path":"/Applications/T3 Code (Nightly).app","binary_path":"/usr/local/bin/t3","category":"ide","cli_resume_flag":["--thread"],"id":"t3-code","is_host":false,"launch_kind":"app","name":"T3 Code","provider":"t3-code","terminal":null},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/gemini","category":"cli","cli_resume_flag":["--resume"],"id":"gemini-cli","is_host":false,"launch_kind":"terminal","name":"Gemini CLI","provider":"gemini","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/hermes","category":"orchestrator","cli_resume_flag":["--session"],"id":"hermes","is_host":false,"launch_kind":"terminal","name":"Hermes","provider":"hermes","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/opencode","category":"cli","cli_resume_flag":["--session"],"id":"opencode","is_host":false,"launch_kind":"terminal","name":"OpenCode","provider":"opencode","terminal":"terminal"},{"app_path":"/System/Applications/Utilities/Terminal.app","binary_path":null,"category":"terminal","id":"terminal","is_host":false,"launch_kind":"terminal","name":"Terminal","provider":"local","terminal":"terminal"}],"ok":true,"terminal":"terminal"}}
        """#
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(liveReplyJSON.utf8)) as? [String: Any])

        let state = AppState(store: store)
        state.controlSocketSend = { _, _, _ in parsed }

        let actor = ActorSeen(id: "present:agy", name: "Antigravity", voice: nil, working_on: nil, speaking: false, provider: "antigravity", on_call: true)
        let harnesses = await state.fetchInstalledHarnesses(for: actor)
        #expect(harnesses.count == 9)
        #expect(harnesses.first?.id == "antigravity")
        #expect(harnesses.last?.id == "terminal")
    }
}
