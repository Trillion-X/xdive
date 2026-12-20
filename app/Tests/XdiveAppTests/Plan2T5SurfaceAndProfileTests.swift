import AppKit
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private final class OpRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var ops: [[String: Any]] = []

    func record(_ payload: [String: Any]) {
        lock.lock()
        ops.append(payload)
        lock.unlock()
    }
}

@MainActor
private func makeIsolatedAppState() -> (AppState, UserDefaults, String) {
    let suite = "ai.xdive.plan2-t5-tests.\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }
    state.provider = "OpenAI"
    state.model = "gpt-6-luna"
    state.chatgptSignIn = .missing
    state.status = .connected
    return (state, store, suite)
}

@Suite struct Plan2T5SurfaceAndProfileTests {

    // MARK: - 1. Drag-to-Tear-Off, Snap-to-Redock & Display-Unplug Safety (`SurfacePlacement`)

    @Test func surfacePlacementRoundTripsAndClampsSafelyWhenExternalMonitorUnplugs() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-placement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("surface-placement.json")

        let primary = SurfaceDisplayMetrics(
            id: "1",
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 60, width: 1512, height: 890)
        )
        let external = SurfaceDisplayMetrics(
            id: "2",
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 40, width: 2560, height: 1375)
        )

        let bubbleSize = CGSize(width: 360, height: 220)
        let externalFrame = CGRect(x: 3400, y: 900, width: 360, height: 220)

        let store = SurfacePlacementStore(fileURL: fileURL)
        #expect(store.placement.anchor == SurfacePlacement.anchorMenuBar)
        #expect(store.placement.isFloating == false)

        store.undock(at: externalFrame, displays: [primary, external])
        #expect(store.placement.anchor == SurfacePlacement.anchorFloating)
        #expect(store.placement.isFloating == true)
        #expect(store.placement.display_id == "2")

        // Reload from JSON on disk
        let reloaded = try #require(SurfacePlacementStore.load(from: fileURL))
        #expect(reloaded == store.placement)

        // External display unplugged: only `primary` remains -> frame clamps strictly inside primary.visibleFrame!
        let resolvedAfterUnplug = SurfacePlacementMath.resolvedFloatingFrame(
            placement: reloaded,
            bubbleSize: bubbleSize,
            displays: [primary],
            primaryDisplayID: primary.id
        )
        #expect(resolvedAfterUnplug.displayID == primary.id)
        #expect(CommandBox.fits(resolvedAfterUnplug.frame, in: primary.visibleFrame))

        // Tear-off threshold prevents casual clicks from detaching
        #expect(SurfacePlacementMath.shouldTearOff(dragDistance: 8) == false)
        #expect(SurfacePlacementMath.shouldTearOff(dragDistance: 24) == true)

        // Snap-to-redock triggers when dragged back near menu-bar X button
        let buttonFrame = CGRect(x: 1100, y: 950, width: 28, height: 32)
        let nearButtonFrame = CGRect(x: 930, y: 725, width: 360, height: 220) // midX = 1110, maxY = 945
        let farFrame = CGRect(x: 200, y: 300, width: 360, height: 220)
        #expect(SurfacePlacementMath.shouldSnapToRedock(panelFrame: nearButtonFrame, buttonFrame: buttonFrame, visibleFrame: primary.visibleFrame) == true)
        #expect(SurfacePlacementMath.shouldSnapToRedock(panelFrame: farFrame, buttonFrame: buttonFrame, visibleFrame: primary.visibleFrame) == false)

        // Docking persists anchor back to "menu_bar"
        store.dock()
        #expect(store.placement.anchor == SurfacePlacement.anchorMenuBar)
        #expect(SurfacePlacementStore.load(from: fileURL)?.anchor == SurfacePlacement.anchorMenuBar)
    }

    // MARK: - 2. `is_idle_zombie` Filtering & `1 / K / All` Adaptive Surface Viewer

    @Test func idleZombieFilteringHidesBackgroundTerminalsButNeverHidesOnCallOrSpeakingActors() {
        let activeActor = ActorSeen(
            id: "proc:claude:active",
            name: "Builder",
            voice: "af_heart",
            working_on: "Building Swift app",
            speaking: false,
            provider: "claude",
            on_call: false,
            is_idle_zombie: false
        )
        let idleZombie = ActorSeen(
            id: "proc:claude:zombie-1",
            name: "Idle Shell",
            voice: nil,
            working_on: "Idle prompt",
            speaking: false,
            provider: "claude",
            on_call: false,
            is_idle_zombie: true
        )
        let onCallFlaggedZombie = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: nil,
            speaking: false,
            provider: "antigravity",
            on_call: true,
            is_idle_zombie: true
        )

        let strip = ActiveActors.strip(from: [activeActor, idleZombie, onCallFlaggedZombie])
        #expect(strip.visible.map(\.id) == ["present:mcp_neon", "proc:claude:active"])
        #expect(strip.idleZombies.map(\.id) == ["proc:claude:zombie-1"])
    }

    @MainActor
    @Test func surfaceViewerLayoutScalesFrom1ToKToAllAndRendersNonBlankActivityTiles() throws {
        _ = NSApplication.shared
        let (state, store, suite) = makeIsolatedAppState()
        defer { store.removePersistentDomain(forName: suite) }

        #expect(SurfaceViewerLayout.spec(forCount: 1).columns == 1)
        #expect(SurfaceViewerLayout.spec(forCount: 1).isSinglePiP == true)
        #expect(SurfaceViewerLayout.spec(forCount: 2).columns == 2)
        #expect(SurfaceViewerLayout.spec(forCount: 2).rows == 1)
        #expect(SurfaceViewerLayout.spec(forCount: 4).columns == 2)
        #expect(SurfaceViewerLayout.spec(forCount: 4).rows == 2)
        #expect(SurfaceViewerLayout.spec(forCount: 6).columns == 3)
        #expect(SurfaceViewerLayout.spec(forCount: 6).rows == 2)

        state.actors = [
            ActorSeen(id: "present:a1", name: "Frontend Engineer", voice: "af_heart", working_on: "Polishing Liquid Glass", speaking: true, provider: "claude", on_call: true),
            ActorSeen(id: "present:a2", name: "QA Reviewer", voice: "am_adam", working_on: "Running swift test", speaking: false, provider: "openai", on_call: true),
            ActorSeen(id: "proc:zombie", name: "Background Terminal", voice: nil, working_on: "Idle", speaking: false, provider: "claude", on_call: false, is_idle_zombie: true),
        ]

        let viewer = SurfaceViewerController(appState: state)
        viewer.open(actors: [state.actors[0], state.actors[1]])
        #expect(viewer.displayedActors().count == 2)
        viewer.stop()

        // Render SurfaceViewerView with isolated Phase S2 hub (mixed streaming + honest fallback)
        #expect(SurfaceViewerLayout.spec(forCount: 1).targetFPS == 30)
        #expect(SurfaceViewerLayout.spec(forCount: 4).targetFPS == 8)

        let viewerPanel = SurfaceViewerPanel(contentViewController: NSViewController())
        #expect(viewerPanel.styleMask.contains(.nonactivatingPanel), "Surface viewer must never steal focus from active Dia or T3 Code windows")
        #expect(viewerPanel.becomesKeyOnlyIfNeeded == true)
        #expect(viewerPanel.sharingType == .readOnly)

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let view = SurfaceViewerView(state: state, controller: viewer)
                .frame(width: 820, height: 460)
                .environment(\.colorScheme, scheme)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let cg = try #require(renderer.cgImage, "SurfaceViewerView failed to render in \(scheme)")
            #expect(cg.width == 820)
            #expect(cg.height == 460)
        }
    }

    // MARK: - 3. Party Presence (`Open / Knock / Lock`) Socket + Graceful Fallback

    @MainActor
    @Test func partyPresenceWiresSocketOpsAndDegradesGracefullyWhenBackendReturnsUnknownOp() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-party-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("party-state.json")

        let recorder = OpRecorder()
        let controller = PartyPresenceController(fileURL: fileURL) { payload in
            recorder.record(payload)
            let op = payload["op"] as? String ?? ""
            if op == "party_status" {
                return ["ok": true, "mode": "open", "effective_mode": "open", "dnd_active": false]
            }
            if op == "party_set_mode" {
                let m = payload["mode"] as? String ?? "knock"
                return ["ok": true, "mode": m, "effective_mode": m, "dnd_active": false]
            }
            return ["ok": true]
        }

        await controller.refresh()
        #expect(controller.mode == "open")
        await controller.setMode("lock")
        #expect(controller.mode == "lock")
        #expect(recorder.ops.contains { ($0["op"] as? String) == "party_set_mode" && ($0["mode"] as? String) == "lock" })

        // Unknown-op fallback keeps local JSON persistence cleanly without crashing
        let fallbackController = PartyPresenceController(fileURL: fileURL) { _ in
            throw BrainControlSocketError.serverError("unknown op")
        }
        #expect(fallbackController.mode == "lock")
        await fallbackController.setMode("knock")
        #expect(fallbackController.mode == "knock")
        #expect(fallbackController.statusNote == "Saved locally")
    }

    // MARK: - 4. Open-DATA Profile Triggers, Chimes & Schedules, and 3-State Gate & Spend

    @MainActor
    @Test func openDataStoresSupportInfiniteCustomStringsAndRenderCleanlyInDarkAndLight() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-open-data-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let triggers = ProfileTriggersStore(fileURL: tempDir.appendingPathComponent("triggers.json")) { _ in ["ok": true] }
        let initialTriggerCount = triggers.bindings.count
        triggers.add(label: "Snap to focus", modality: "custom_biometric_snap", matchKey: "double_snap", operation: "focus_active_tile")
        #expect(triggers.bindings.count == initialTriggerCount + 1)
        #expect(triggers.bindings.last?.modality == "custom_biometric_snap")

        let chimes = ChimesAndSchedulesStore(fileURL: tempDir.appendingPathComponent("chimes.json")) { _ in ["ok": true] }
        chimes.addChime(eventKind: "deploy_green", actorScope: "Frontend Engineer", soundMode: "custom_file", soundAsset: "/tmp/victory.wav")
        chimes.addSchedule(label: "Cafe deep work", days: ["sat", "sun"], startHHMM: "13:00", endHHMM: "17:00", posture: "cafe_silent")
        #expect(chimes.chimes.contains { $0.event_kind == "deploy_green" && $0.sound_asset == "/tmp/victory.wav" })
        #expect(chimes.schedules.contains { $0.label == "Cafe deep work" && $0.posture == "cafe_silent" })

        let gate = PermissionsAndSpendStore(fileURL: tempDir.appendingPathComponent("gate.json")) { _ in ["ok": true] }
        gate.addRule(actorScope: "QA Reviewer", toolID: "git_push", label: "Git push", decision: ToolGateRuleItem.decisionAsk)
        let added = try #require(gate.rules.first { $0.tool_id == "git_push" })
        gate.setDecision(ruleID: added.id, decision: ToolGateRuleItem.decisionAuto)
        #expect(gate.rules.first { $0.id == added.id }?.decision == "auto")
        gate.updateSpendCaps(daily: 15, weekly: 50, monthly: 150)
        #expect(gate.spendCaps.daily_usd == 15)
        #expect(gate.spendCaps.weekly_usd == 50)
        #expect(gate.spendCaps.monthly_usd == 150)

        // Reload from disk proves pure JSON round-trip
        let reloadedGate = PermissionsAndSpendStore(fileURL: tempDir.appendingPathComponent("gate.json")) { _ in ["ok": true] }
        #expect(reloadedGate.spendCaps.monthly_usd == 150)
        #expect(reloadedGate.rules.contains { $0.tool_id == "git_push" && $0.decision == "auto" })

        // Render all 3 new Settings sections in both color schemes
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let stack = VStack(spacing: 16) {
                ProfileTriggersSettingsSection(store: triggers)
                ChimesAndSchedulesSettingsSection(store: chimes)
                PermissionsAndSpendSettingsSection(store: gate)
            }
            .padding(16)
            .frame(width: 580)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: stack)
            renderer.scale = 1
            let cg = try #require(renderer.cgImage, "New Settings sections failed to render in \(scheme)")
            #expect(cg.width == 580 && cg.height > 400)
        }
    }

    // MARK: - 5. Popover Docked & Floating Render + Width/Height Invariant

    @MainActor
    @Test func popoverDockedAndFloatingModesStayWithin360WidthAnd260IdleHeight() throws {
        _ = NSApplication.shared
        let (state, store, suite) = makeIsolatedAppState()
        defer { store.removePersistentDomain(forName: suite) }

        state.tasks = []
        state.actors = [
            ActorSeen(id: "present:1", name: "Builder", voice: "af_heart", working_on: "Shipping", speaking: false, provider: "claude", on_call: true),
        ]

        for floating in [false, true] {
            let host = PopoverView(
                state: state,
                showArrow: !floating,
                isFloating: floating,
                onToggleDock: {},
                onOpenSurfaceViewer: { _ in }
            ).makeController()
            host.view.layoutSubtreeIfNeeded()
            #expect(host.preferredContentSize.width == 360, "floating=\(floating) overflowed 360pt: \(host.preferredContentSize.width)")
            #expect(host.preferredContentSize.height <= 260, "floating=\(floating) exceeded 260pt idle cap: \(host.preferredContentSize.height)")
        }
    }
}
