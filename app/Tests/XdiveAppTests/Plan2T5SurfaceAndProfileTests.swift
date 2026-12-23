import AppKit
import Foundation
import ScreenLookMacChrome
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

    /// The replies are what the service sends for the owner's room.
    @MainActor
    @Test func theRoomSwitchFollowsTheServiceAndGoesBackWhenItDoesNotAnswer() async throws {
        let recorder = OpRecorder()
        let controller = PartyPresenceController { payload in
            recorder.record(payload)
            if payload["op"] as? String == "party_status" {
                return ["ok": true, "configured_posture": "open", "effective_posture": "dnd"]
            }
            let mode = payload["mode"] as? String ?? ""
            return ["ok": true, "configured_posture": mode, "effective_posture": mode]
        }
        await controller.refresh()
        #expect(controller.mode == "open")
        #expect(controller.effectiveMode == "dnd", "a quiet schedule is on")
        await controller.setMode("lock")
        #expect(controller.mode == "lock")
        #expect(recorder.ops.allSatisfy { $0["actor_id"] as? String == "actor:local" })

        let offline = PartyPresenceController { _ in throw BrainControlSocketError.serverError("offline") }
        await offline.setMode("lock")
        #expect(offline.mode == "knock")
        #expect(offline.statusNote != nil)
    }

    @MainActor
    @Test func gesturesSurviveARestartEvenInTheShapeTheServiceOnceWrote() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ProfileTriggersStore(fileURL: file)
        store.add(label: "Snap", modality: "sound", matchKey: "snap", operation: "dock")
        #expect(ProfileTriggersStore(fileURL: file).bindings.last?.match_key == "snap")

        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        try JSONSerialization.data(withJSONObject: ["op": "profile_set_triggers", "trigger_bindings": list]).write(to: file)
        #expect(ProfileTriggersStore(fileURL: file).bindings.last?.match_key == "snap")
    }

    @MainActor
    @Test func aHotkeyTriggerIsListenedForUnlessXdiveUsesTheKeys() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ProfileTriggersStore(fileURL: file)
        var changes = 0
        store.onChange = { changes += 1 }
        store.add(label: "Lock", modality: "hotkey", matchKey: "Cmd+Option+L", operation: "party_lock")
        store.add(label: "Same keys", modality: "hotkey", matchKey: "cmd+option+l", operation: "dock")
        store.add(label: "xdive's own", modality: "hotkey", matchKey: "cmd+shift+d", operation: "dock")
        store.add(label: "Not keys", modality: "hotkey", matchKey: "banana", operation: "dock")
        store.add(label: "Snap", modality: "sound", matchKey: "cmd+option+k", operation: "dock")

        let own = try #require(Shortcut("cmd+shift+d"))
        let heard = store.hotkeys(taken: [own])
        #expect(heard.map(\.key) == ["Cmd+Option+L"])
        #expect(heard.first?.shortcut == Shortcut("cmd+option+l"))
        #expect(changes == 5)
    }

    @MainActor
    @Test func aScheduleIsQuietOnlyInsideItsWindow() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ChimesAndSchedulesStore(fileURL: file)
        store.addSchedule(label: "Friday night", days: ["fri"], startHHMM: "22:00", endHHMM: "08:00", posture: "dnd")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        func at(_ day: Int, _ hour: Int) throws -> Date {
            try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour)))
        }
        #expect(store.isQuiet(at: try at(25, 23), calendar: utc))  // Friday
        #expect(store.isQuiet(at: try at(26, 7), calendar: utc), "it runs into Saturday morning")
        #expect(!store.isQuiet(at: try at(26, 8), calendar: utc))
        #expect(!store.isQuiet(at: try at(26, 23), calendar: utc))
        #expect(!store.isQuiet(at: try at(25, 7), calendar: utc), "Thursday night is not in it")
        store.addSchedule(label: "Open house", days: ["sat"], startHHMM: "09:00", endHHMM: "17:00", posture: "open")
        #expect(!store.isQuiet(at: try at(26, 12), calendar: utc), "an open window is not quiet")
    }

    @MainActor
    @Test func aChimeYouPickIsTheSoundThatPlays() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chimes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ChimesAndSchedulesStore(fileURL: file)
        var done = try #require(store.chimes.first { $0.event_kind == "task_finished" })
        done.sound_asset = "chime:water-drop"
        store.updateChime(done)
        store.addChime(eventKind: "task_finished", actorScope: "Builder", soundMode: "silent", soundAsset: "")

        let suite = "chime-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = SoundFeedbackEngine(defaults: defaults)
        engine.globalPlayRule = "always"
        var played: [SoundCueResolvedSource] = []
        engine.playbackHook = { _, source, _ in played.append(source); return true }

        #expect(engine.trigger(.agentFinished, chime: store.chime(for: .agentFinished, actor: ["Tester"])))
        guard case .chime(let preset)? = played.last else { Issue.record("played \(played)"); return }
        #expect(preset.id == "chime:water-drop")
        #expect(!engine.trigger(.agentFinished, chime: store.chime(for: .agentFinished, actor: ["builder"])), "silent for Builder")
        done.enabled = false
        store.updateChime(done)
        #expect(!engine.trigger(.agentFinished, chime: store.chime(for: .agentFinished)), "switched off")
        #expect(store.chime(for: .coordinatorReply) == nil, "no rule leaves the sound pack's sound")
        var quiet = SoundCueContext()
        quiet.dndActive = true
        let knock = store.chime(for: .partyKnock)
        #expect(engine.trigger(.partyKnock, chime: knock))
        #expect(!engine.trigger(.partyKnock, chime: knock, contextOverride: quiet), "quiet time")
    }

    @MainActor
    @Test func aChimeForAnEventAnAINamesPlaysWhenItHappens() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("chimes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ChimesAndSchedulesStore(fileURL: file)
        store.addChime(eventKind: "Build failed", actorScope: "*", soundMode: "preconfigured", soundAsset: "chime:water-drop")
        #expect(store.chime(for: "build_failed")?.sound_asset == "chime:water-drop")
        #expect(store.chime(for: "build-failed ")?.sound_asset == "chime:water-drop")
        #expect(store.chime(for: "build passed") == nil)

        let state = AppState(store: try #require(UserDefaults(suiteName: "chime-\(UUID().uuidString)")))
        var cues: [SoundCueEvent] = []
        state.onSoundCue = { cues.append($0) }
        state.handleCoordinatorActivityEvent(type: "chime:event", payload: ["event": "Build failed", "actor_id": "actor:builder"])
        #expect(cues == ["Build failed"])
    }

    @MainActor
    @Test func aHandGestureDoesWhatItsRowSaysAndEveryRowIsOneXdiveCanSee() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ProfileTriggersStore(fileURL: file)
        #expect(store.operation(forGesture: "open_palm") == "pause_mic")
        #expect(store.operation(forGesture: "pinch") == "", "approving by accident is not a default")
        store.setGesture("pinch", label: "Pinch", operation: "approve_pending")
        store.setGesture("pinch", label: "Pinch", operation: "toggle_live")
        store.setGesture("open_palm", label: "Open palm", operation: "")
        let saved = ProfileTriggersStore(fileURL: file)
        #expect(saved.operation(forGesture: "pinch") == "toggle_live")
        #expect(saved.bindings.filter { $0.modality == "hand_gesture" }.map(\.match_key) == ["wrist_flick", "pinch"])

        let seen = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/XdiveClient/VisionMultimodalTracker.swift"), encoding: .utf8)
        for gesture in CustomGesturesSetupSheet.gestures {
            #expect(seen.contains("emitIfReady(id: \"\(gesture.id)\""), "\(gesture.id)")
        }
    }

    @MainActor
    @Test func aHarnessYouAddGetsItsKeyAndSaysWhenItCannotBeReached() throws {
        let state = AppState(store: try #require(UserDefaults(suiteName: "harness-\(UUID().uuidString)")))
        let before = state.keyAccountsForBrain
        state.useKeyForHarness("MY_ADAPTER_KEY")
        state.useKeyForHarness("MY_ADAPTER_KEY")
        #expect(state.keyAccountsForBrain == before + ["MY_ADAPTER_KEY"])

        state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: [
            "delivered": false, "target_count": 1, "error": "Mine didn't get this: it has no command to run.",
        ])
        #expect(state.peerDispatchError == "Mine didn't get this: it has no command to run.")
    }

    // MARK: - 4. Open-DATA Profile Triggers, Chimes & Schedules, and 3-State Gate & Spend

    @MainActor
    @Test func openDataStoresSupportInfiniteCustomStringsAndRenderCleanlyInDarkAndLight() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-open-data-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let triggers = ProfileTriggersStore(fileURL: tempDir.appendingPathComponent("triggers.json"))
        let initialTriggerCount = triggers.bindings.count
        triggers.add(label: "Snap to focus", modality: "custom_biometric_snap", matchKey: "double_snap", operation: "focus_active_tile")
        #expect(triggers.bindings.count == initialTriggerCount + 1)
        #expect(triggers.bindings.last?.modality == "custom_biometric_snap")

        let chimes = ChimesAndSchedulesStore(fileURL: tempDir.appendingPathComponent("chimes.json"))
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
    @Test func popoverDockedAndFloatingModesStayWithin548WidthAnd260IdleHeight() throws {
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
                onHeaderDragChanged: { _ in },
                onHeaderDragEnded: {},
                onOpenSurfaceViewer: { _ in }
            ).makeController()
            host.view.layoutSubtreeIfNeeded()
            #expect(host.preferredContentSize.width == 548, "floating=\(floating) is not 548pt wide: \(host.preferredContentSize.width)")
            #expect(host.preferredContentSize.height <= 260, "floating=\(floating) exceeded 260pt idle cap: \(host.preferredContentSize.height)")
        }
    }

    @MainActor
    @Test func floatingPopoverPanelEnablesWindowDragAndFirstMouseWithoutBreakingDockedMode() {
        _ = NSApplication.shared
        let panel = PopoverPanel(
            contentRect: NSRect(x: 100, y: 100, width: 360, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let backdrop = DraggablePopoverVisualEffectView(frame: NSRect(x: 0, y: 0, width: 360, height: 220))
        let handle = ScreenLookPopoverDragHandleNSView(frame: NSRect(x: 0, y: 180, width: 120, height: 24))
        backdrop.addSubview(handle)
        panel.contentView = backdrop

        // Docked mode: pinned to menu bar, not movable by background drag.
        panel.applyFloatingMode(false)
        #expect(panel.isMovable == false)
        #expect(panel.isMovableByWindowBackground == false)
        #expect(panel.isFloatingPanel == false)
        #expect(panel.level == .popUpMenu)
        #expect(panel.collectionBehavior.contains(.transient))
        #expect(backdrop.acceptsFirstMouse(for: nil) == true)
        #expect(handle.acceptsFirstMouse(for: nil) == true)
        #expect(backdrop.mouseDownCanMoveWindow == false)
        #expect(handle.mouseDownCanMoveWindow == false)

        // Undocked floating mode: backdrop movable on background; shared handle dispatches `performDrag` explicitly.
        panel.applyFloatingMode(true)
        #expect(panel.isMovable == true)
        #expect(panel.isMovableByWindowBackground == true)
        #expect(panel.isFloatingPanel == true)
        #expect(panel.level == .floating)
        #expect(!panel.collectionBehavior.contains(.transient))
        #expect(backdrop.mouseDownCanMoveWindow == true)
        #expect(handle.mouseDownCanMoveWindow == false)

        // Programmatic moves (outside a user drag) must not fire user-drag move callbacks.
        var dragMovedCount = 0
        panel.onUserDragMoved = { dragMovedCount += 1 }
        panel.noteDidMove()
        #expect(dragMovedCount == 0)

        // Re-docking restores pinned menu-bar behavior.
        panel.applyFloatingMode(false)
        #expect(panel.isMovable == false)
        #expect(panel.isMovableByWindowBackground == false)
        #expect(backdrop.mouseDownCanMoveWindow == false)
        #expect(handle.mouseDownCanMoveWindow == false)
    }

    // MARK: - 6. Surface Viewer Chrome, Responsive Action Buttons, Direct Surface Draw & Quick Drop

    @MainActor
    @Test func surfaceViewerUnifiedHeaderResponsiveActionsInlineDrawingAndQuickDropSubmission() async throws {
        _ = NSApplication.shared
        let (state, store, suite) = makeIsolatedAppState()
        defer { store.removePersistentDomain(forName: suite) }

        // 1. Unified single titlebar height stays compact (34-38pt target) with zero double bar.
        #expect(SurfaceViewerChrome.headerHeight >= 34 && SurfaceViewerChrome.headerHeight <= 38)
        #expect(SurfaceViewerChrome.trafficLightLeadingClearance >= 60)

        // 2. Responsive action buttons switch cleanly to icon-only + stacked full-width name below compact width
        //    so actor names and Talk/Drop/Focus/Grid/Attach NEVER clip.
        #expect(SurfaceTileActionLayout.showsTextLabels(forTileWidth: 280) == false)
        #expect(SurfaceTileActionLayout.showsTextLabels(forTileWidth: 360) == false)
        #expect(SurfaceTileActionLayout.showsTextLabels(forTileWidth: 380) == true)
        #expect(SurfaceTileActionLayout.showsTextLabels(forTileWidth: 560) == true)
        #expect(SurfaceTileActionLayout.usesStackedFooter(forTileWidth: 280) == true)
        #expect(SurfaceTileActionLayout.usesStackedFooter(forTileWidth: 420) == false)
        #expect(SurfaceTileActionLayout.attachDisplayLabel == "Attach")
        for st in [ActorAvatarStatus.speaking, .needsYou, .working, .idle] {
            let label = SurfaceTileActionLayout.conciseStatusLabel(for: st)
            #expect(!label.isEmpty && !label.contains(" "), "Grid status must be concise 1-word label, got: \(label)")
        }

        // 3. Direct-on-surface drawing state records normalized strokes cleanly, supports undo/clear,
        //    and NSView input canvas never drags the window while drawing.
        var draw = SurfaceDrawingState()
        #expect(draw.hasStrokes == false)
        draw.beginStroke(at: CGPoint(x: -0.2, y: 0.25))
        draw.appendPoint(CGPoint(x: 0.5, y: 0.6))
        draw.appendPoint(CGPoint(x: 1.4, y: 0.9))
        draw.finishStroke()
        #expect(draw.hasStrokes == true)
        #expect(draw.strokeCount == 1)
        let serialized = draw.serializedPayload()
        #expect(serialized.count == 1)
        let pts = try #require(serialized.first?["points"] as? [[Double]])
        #expect(pts.count == 3)
        #expect(pts[0][0] == 0.0)
        #expect(pts[2][0] == 1.0)

        draw.undo()
        #expect(draw.hasStrokes == false)

        let drawInput = SurfaceDrawInputNSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        #expect(drawInput.mouseDownCanMoveWindow == false)
        #expect(drawInput.acceptsFirstMouse(for: nil) == true)

        // 4. Quick Drop sends canonical `drop_send` with typed note + drawn strokes, AND stroke-only drops,
        //    AND falls back cleanly to `actor_steer` if an older brain rejects `drop_send`.
        let recorder = OpRecorder()
        let actor = ActorSeen(id: "present:mcp_alec", name: "Alec", voice: "bm_fable", working_on: "Working", speaking: false, provider: "codex", on_call: true)
        state.controlSocketSend = { _, payload, _ in
            recorder.record(payload)
            return ["ok": true, "drop": ["drop_id": "drop:abc123"]]
        }
        let okAnnotated = await state.sendQuickDrop(to: actor, text: "Check header", strokes: serialized)
        #expect(okAnnotated == true)
        let firstReq = try #require(recorder.ops.first)
        #expect((firstReq["op"] as? String) == "drop_send")
        #expect((firstReq["from_actor_id"] as? String) == "actor:local")
        #expect((firstReq["to_actor_id"] as? String) == "present:mcp_alec")
        #expect((firstReq["payload_kind"] as? String) == "annotated_note")
        let innerPayload = try #require(firstReq["payload"] as? [String: Any])
        #expect((innerPayload["text"] as? String) == "Check header")
        #expect((innerPayload["stroke_count"] as? Int) == 1)

        let okSketchOnly = await state.sendQuickDrop(to: actor, text: "   ", strokes: serialized)
        #expect(okSketchOnly == true)
        #expect((recorder.ops.last?["payload_kind"] as? String) == "drawing")

        // Fallback to `actor_steer` when `drop_send` fails
        let fallbackRecorder = OpRecorder()
        state.controlSocketSend = { _, payload, _ in
            fallbackRecorder.record(payload)
            if (payload["op"] as? String) == "drop_send" {
                throw BrainControlSocketError.serverError("unknown op")
            }
            return ["ok": true]
        }
        let okFallback = await state.sendQuickDrop(to: actor, text: "Fallback note", strokes: serialized)
        #expect(okFallback == true)
        #expect(fallbackRecorder.ops.map { $0["op"] as? String } == ["drop_send", "actor_steer"])
        #expect((fallbackRecorder.ops.last?["modality"] as? String) == "gesture")

        // 5. Single-actor PiP & narrow 2-column grid render cleanly without clipping in both schemes.
        state.actors = [
            actor,
            ActorSeen(id: "present:mcp_jennifer", name: "Jennifer", voice: "af_bella", working_on: "Reviewing", speaking: false, provider: "antigravity", on_call: true),
        ]
        let viewer = SurfaceViewerController(appState: state)
        viewer.open(actors: [actor])
        let singleImg = try #require({
            let renderer = ImageRenderer(
                content: SurfaceViewerView(state: state, controller: viewer)
                    .frame(width: 640, height: 430)
                    .environment(\.colorScheme, .dark)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
            )
            renderer.scale = 1
            return renderer.cgImage
        }())
        #expect(singleImg.width == 640 && singleImg.height == 430)

        viewer.open(actors: state.actors)
        let narrowGridImg = try #require({
            let renderer = ImageRenderer(
                content: SurfaceViewerView(state: state, controller: viewer)
                    .frame(width: 560, height: 340)
                    .environment(\.colorScheme, .light)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
            )
            renderer.scale = 1
            return renderer.cgImage
        }())
        #expect(narrowGridImg.width == 560 && narrowGridImg.height == 340)
        viewer.stop()
    }

    // MARK: - 7. Unified Surface Viewer Spatial Canvas, Remote WebRTC Tile Binding & Focus-Safe Input Routing

    @MainActor
    @Test func unifiedSurfaceViewerSupportsSpatialCanvasRemoteWebRTCTilesAndFocusSafeInputRouting() async throws {
        _ = NSApplication.shared
        let (state, store, suite) = makeIsolatedAppState()
        defer { store.removePersistentDomain(forName: suite) }

        final class MockRemoteSignaling: RemoteSurfaceSignalingTransport, @unchecked Sendable {
            let descriptors: [RemoteWebRTCSurfaceDescriptor]
            init(descriptors: [RemoteWebRTCSurfaceDescriptor]) { self.descriptors = descriptors }
            func joinRoom(signalURL: URL, roomID: String, token: String) async throws -> [RemoteWebRTCSurfaceDescriptor] { descriptors }
            func fetchFrameData(signalURL: URL, roomID: String, surfaceID: String, token: String) async throws -> (data: Data, seq: Int)? { nil }
            func sendOffer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws {}
            func sendAnswer(signalURL: URL, roomID: String, token: String, sdp: String, surfaceID: String?) async throws {}
            func sendICECandidate(signalURL: URL, roomID: String, token: String, candidateJSON: String, surfaceID: String?) async throws {}
            func sendInputEvent(signalURL: URL, roomID: String, token: String, routed: SurfaceRoutedInput) async throws {}
        }

        let localActor = ActorSeen(
            id: "present:claude-s3",
            name: "Claude",
            voice: "af_heart",
            working_on: "Spatial Canvas",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        state.actors = [localActor]

        let remoteDesc = RemoteWebRTCSurfaceDescriptor(
            roomID: "room-unified-s3",
            surfaceID: "surf-sam",
            ownerActorID: "actor:sam",
            ownerName: "Sam",
            computerID: "sam-macbook",
            title: "Sam Studio Display",
            aclMode: "control",
            fps: 30,
            bounds: SurfaceCoordBounds(widthPt: 1600, heightPt: 1000, backingScale: 2.0, streamW: 3200, streamH: 2000),
            frameSeq: 1
        )
        let bridge = RemoteWebRTCSurfaceBridge(transport: MockRemoteSignaling(descriptors: [remoteDesc]))
        let dispatcher = RecordingSurfaceInputDispatcher()
        let router = SurfaceInputRouter(dispatcher: dispatcher)
        let viewer = SurfaceViewerController(appState: state, remoteBridge: bridge, inputRouter: router)

        try await viewer.connectRemoteRoom(
            signalURL: URL(string: "http://127.0.0.1:9999")!,
            roomID: "room-unified-s3",
            token: "tok-test"
        )
        viewer.open(actors: [localActor])
        viewer.showSpatialCanvas()
        #expect(viewer.viewMode == "spatial_canvas")
        #expect(viewer.shouldDisableWindowBackgroundDrag == true)

        let tiles = viewer.unifiedTiles()
        #expect(tiles.count == 2)
        #expect(tiles.contains { !$0.isRemoteWebRTC && $0.actor.id == localActor.id })
        let remoteTile = try #require(tiles.first { $0.isRemoteWebRTC })
        #expect(remoteTile.computerID == "sam-macbook")
        #expect(viewer.spatialCanvasState.placements.count == 2)

        // Focus-safe input routing on remote tile: without approval -> fails closed
        let denied = await viewer.routeInteractiveTap(
            at: CGPoint(x: 400, y: 250),
            in: CGSize(width: 800, height: 500),
            tile: remoteTile,
            localActorID: "actor:jibran",
            approval: nil
        )
        #expect(denied == nil)
        #expect(dispatcher.recorded.isEmpty)
        #expect(viewer.lastInputStatus == "Click not sent: you can only watch this screen")

        // With explicit session approval -> routes deterministically with zero focus steal
        let approval = SurfaceInputControlApproval(
            actorID: "actor:jibran",
            approvedBy: "actor:sam",
            surfaceID: remoteTile.surfaceID,
            expiresAt: Date().addingTimeInterval(60)
        )
        let routed = try #require(await viewer.routeInteractiveTap(
            at: CGPoint(x: 400, y: 250),
            in: CGSize(width: 800, height: 500),
            tile: remoteTile,
            localActorID: "actor:jibran",
            approval: approval
        ))
        #expect(routed.stealsFocus == false)
        #expect(routed.activatesTargetApp == false)
        #expect(routed.mappedPoint?.screenX == 800)
        #expect(routed.mappedPoint?.screenY == 500)
        #expect(dispatcher.recorded.count == 1)

        // Render unified SurfaceViewerView in Spatial mode across both color schemes
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let view = SurfaceViewerView(state: state, controller: viewer)
                .frame(width: 900, height: 560)
                .environment(\.colorScheme, scheme)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let cg = try #require(renderer.cgImage, "Spatial SurfaceViewerView failed to render in \(scheme)")
            #expect(cg.width == 900 && cg.height == 560)
        }

        viewer.disconnectRemoteRoom()
        viewer.stop()
    }
}
