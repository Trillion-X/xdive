import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveClient

@Suite("Phase 2.5 L101 Unified On-Brand Persistent Interactive Multiplayer Cursors")
struct PersistentMultiplayerCursorTests {
    private static func makeStore() throws -> (UserDefaults, String) {
        let suite = "ai.xdive.test.persistent-cursors.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("Zero legacy red dot trail or water-droplet ripple; smooth glide + crisp pointer press bounce + persistent parking", arguments: [false, true])
    func smoothGlideCrispPressBounceAndPersistentParking(reduceMotion: Bool) throws {
        try Theme.Motion.$reduceInTest.withValue(reduceMotion) { try glideAndPark(reduceMotion: reduceMotion) }
    }

    private func glideAndPark(reduceMotion: Bool) throws {
        let (defaults, suite) = try Self.makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Crisp pointer press scale dips smoothly to ~0.86 and springs back to 1.0 (zero ripple ring).
        let atStart = Flight.clickPressScale(elapsed: 0.0, reduceMotion: false)
        let atPeak = Flight.clickPressScale(elapsed: Flight.clickPressDuration * 0.30, reduceMotion: false)
        let atEnd = Flight.clickPressScale(elapsed: Flight.clickPressDuration, reduceMotion: false)
        let reduced = Flight.clickPressScale(elapsed: Flight.clickPressDuration * 0.30, reduceMotion: true)
        #expect(abs(atStart - 1.0) < 0.001)
        #expect(atPeak <= 0.87 && atPeak >= 0.85)
        #expect(atEnd == 1.0)
        #expect(reduced == 1.0)

        // 2. Active connected agent cursor glides smoothly to click target and STAYS visibly parked on screen.
        let model = BuddyModel(defaults: defaults)
        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Inspecting pricing hero",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        model.activeActors = [neon]
        model.connectedActorNames = ["Neon"]
        model.actorCursorAnchors = [neon.id: CGPoint(x: 200, y: 200)]

        let t0 = 100.0
        model.advance(pointer: .zero, now: t0)
        #expect(model.renderedActorCursors[neon.id]?.point == CGPoint(x: 200, y: 200))

        // Glide to click target (820, 460) with crisp arrival press bounce.
        let clickTarget = CGPoint(x: 820, y: 460)
        model.glideActorCursor(actorID: neon.id, to: clickTarget, at: t0, triggerPressOnArrival: true)

        // Mid-flight: smoothly interpolated between start and target. With Reduce Motion on it is there at once.
        model.advance(pointer: .zero, now: t0 + 0.30)
        let mid = try #require(model.renderedActorCursors[neon.id])
        if reduceMotion {
            #expect(mid.point == clickTarget)
        } else {
            #expect(mid.point.x > 210 && mid.point.x < 810)
        }

        // Arrival + press bounce window: pointer lands at clickTarget and executes subtle press scale dip.
        model.advance(pointer: .zero, now: t0 + 1.40)
        let arrived = try #require(model.renderedActorCursors[neon.id])
        #expect(abs(arrived.point.x - clickTarget.x) < 1.0)
        #expect(abs(arrived.point.y - clickTarget.y) < 1.0)

        // Well after clicking (+10s): cursor STAYS visibly parked at clickTarget instead of disappearing!
        for later in [11.40, 11.45, 13.0] { model.advance(pointer: .zero, now: t0 + later) }
        let parked = try #require(model.renderedActorCursors[neon.id])
        #expect(abs(parked.point.x - clickTarget.x) < 0.5)
        #expect(abs(parked.point.y - clickTarget.y) < 0.5)
        #expect(parked.pressScale == 1.0)
        #expect(model.parkedActorCursorAnchors[neon.id] == clickTarget)

        // Verify source files contain ZERO legacy trail Canvas / red water-droplet ripple rendering.
        let thisFile = URL(fileURLWithPath: #filePath)
        let uiDir = thisFile
            .deletingLastPathComponent() // XdiveClientTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .appendingPathComponent("Sources/XdiveClient/UI")
        let overlaySource = try String(contentsOf: uiDir.appendingPathComponent("Overlay.swift"), encoding: .utf8)
        let flightSource = try String(contentsOf: uiDir.appendingPathComponent("Flight.swift"), encoding: .utf8)
        #expect(!overlaySource.contains("pose.trail"))
        #expect(!overlaySource.contains("model.ripple"))
        #expect(!flightSource.contains("func trail(at"))
    }

    @Test("Global Show All / Hide All and per-agent cursor visibility toggles persist in UserDefaults")
    func globalAndPerAgentCursorVisibilityPersistence() throws {
        let (defaults, suite) = try Self.makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let neon = ActorSeen(id: "present:mcp_neon", name: "Neon", voice: nil, working_on: "Auditing hero", speaking: false, provider: "antigravity", on_call: true)
        let ada = ActorSeen(id: "present:mcp_ada", name: "Ada", voice: nil, working_on: "Running tests", speaking: false, provider: "claude", on_call: true)

        let store = AgentCursorVisibilityStore(defaults: defaults)
        #expect(store.showAllCursors == true)
        #expect(store.isCursorVisible(for: neon.id) == true)
        #expect(store.isCursorVisible(for: ada.id) == true)

        // Hide individual agent (Neon) while keeping Ada visible.
        store.toggleCursorVisibility(for: neon.id)
        #expect(store.isActorHidden(neon.id) == true)
        #expect(store.isCursorVisible(for: neon.id) == false)
        #expect(store.isCursorVisible(for: ada.id) == true)
        #expect(store.visibleActors(from: [neon, ada]).map(\.id) == [ada.id])

        // Verify persistence across relaunch (new store + new BuddyModel on same UserDefaults).
        let reloaded = AgentCursorVisibilityStore(defaults: defaults)
        #expect(reloaded.showAllCursors == true)
        #expect(reloaded.isCursorVisible(for: neon.id) == false)
        #expect(reloaded.isCursorVisible(for: ada.id) == true)

        let model = BuddyModel(defaults: defaults, cursorVisibility: reloaded)
        model.activeActors = [neon, ada]
        model.connectedActorNames = ["Neon", "Ada"]
        #expect(model.visibleCursorActors.map(\.id) == [ada.id])

        // Global Hide All hides every agent cursor and persists across relaunch.
        reloaded.setShowAllCursors(false)
        #expect(reloaded.isCursorVisible(for: ada.id) == false)
        #expect(model.visibleCursorActors.isEmpty)

        let reloadedAfterHideAll = AgentCursorVisibilityStore(defaults: defaults)
        #expect(reloadedAfterHideAll.showAllCursors == false)
        #expect(reloadedAfterHideAll.isCursorVisible(for: ada.id) == false)

        // Showing all again restores Ada while preserving Neon's individual hidden state.
        reloadedAfterHideAll.setShowAllCursors(true)
        #expect(reloadedAfterHideAll.isCursorVisible(for: ada.id) == true)
        #expect(reloadedAfterHideAll.isCursorVisible(for: neon.id) == false)

        // Plain human tooltip copy for per-agent eye toggle.
        #expect(ActorCursorVisibilityCopy.eyeTooltip(shortName: "Neon", isActorHidden: false, showAllCursors: true) == "Hide Neon's cursor on screen")
        #expect(ActorCursorVisibilityCopy.eyeTooltip(shortName: "Neon", isActorHidden: true, showAllCursors: true) == "Show Neon's cursor on screen")
        #expect(ActorCursorVisibilityCopy.eyeTooltip(shortName: "Neon", isActorHidden: false, showAllCursors: false).contains("All agent cursors hidden"))
    }

    @MainActor
    @Test("On-screen cursor hit-testing stays click-through elsewhere and routes hover & click straight to ActorHoverGlanceController")
    func onScreenCursorHitTestingRoutesStraightToActorHoverGlanceController() async throws {
        let (defaults, suite) = try Self.makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = BuddyModel(defaults: defaults)
        let overlay = OverlayController(model: model)
        overlay.actorHoverGlance.hoverDelayMs = 20
        overlay.actorHoverGlance.dismissGraceMs = 40
        overlay.actorHoverGlance.captureSnapshot = { _, _ in nil }

        var sentMessages: [(String, String)] = []
        overlay.actorActions = FloatingActorActionHandlers(
            onSendMessage: { actor, text in
                sentMessages.append((actor.id, text))
                return true
            }
        )

        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Refactoring overlay cursors",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )
        model.visible = true
        model.activeActors = [neon]
        model.connectedActorNames = ["Neon"]

        let cursorPillRect = CGRect(x: 440, y: 280, width: 176, height: 34)
        model.setActorBadgeRects([neon.id: cursorPillRect], for: 1)

        // 1. Empty desktop stays 100% click-through (hit ID == nil, shouldCaptureMouseEvents == false).
        let emptyPt = CGPoint(x: 120, y: 120)
        #expect(OverlayController.actorBadgeHitID(at: emptyPt, visible: true, actorBadgeRects: model.actorBadgeRects) == nil)
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: emptyPt,
            visible: true,
            pillRect: nil,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: false
        ) == false)

        // 2. Pointer over the active agent cursor pill captures mouse events and triggers ActorHoverGlanceController!
        let insidePillPt = CGPoint(x: cursorPillRect.midX, y: cursorPillRect.midY)
        #expect(OverlayController.actorBadgeHitID(at: insidePillPt, visible: true, actorBadgeRects: model.actorBadgeRects) == neon.id)
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: insidePillPt,
            visible: true,
            pillRect: nil,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: false
        ) == true)

        overlay.handlePointerMoveForActorCursors(pointer: insidePillPt, openPanelWindow: false)
        for _ in 0..<20 where !overlay.actorHoverGlance.isPresented {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(overlay.actorHoverGlance.isPresented == true)
        #expect(overlay.actorHoverGlance.state.actor?.id == neon.id)
        #expect(overlay.actorHoverGlance.state.messageExpanded == false)

        // 3. Clicking / right-clicking the cursor pill opens the EXACT SAME ActorHoverGlanceController
        //    with inline message composer ready to type straight to that agent!
        overlay.presentActorHoverGlance(
            for: neon,
            anchorRect: cursorPillRect,
            expandMessage: true,
            openPanelWindow: false
        )
        #expect(overlay.actorHoverGlance.isPresented == true)
        #expect(overlay.actorHoverGlance.state.actor?.id == neon.id)
        #expect(overlay.actorHoverGlance.state.messageExpanded == true)

        let sendHandler = try #require(overlay.actorHoverGlance.onSendMessage)
        let ok = await sendHandler(neon, "Pause here and check the button alignment")
        #expect(ok == true)
        #expect(sentMessages.count == 1)
        #expect(sentMessages.first?.0 == neon.id)
        #expect(sentMessages.first?.1 == "Pause here and check the button alignment")

        overlay.dismissActorHoverGlance()
        #expect(overlay.actorHoverGlance.isPresented == false)
    }

    @MainActor
    @Test("Sculpted XdivePointerView, PersistentMultiplayerCursorView, and ActorHoverGlanceCard with eye toggle render cleanly")
    func onBrandCursorAndHoverCardEyeToggleRenderCleanly() throws {
        let (defaults, suite) = try Self.makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AgentCursorVisibilityStore(defaults: defaults)
        let neon = ActorSeen(
            id: "present:mcp_neon",
            name: "Neon",
            voice: "am_michael",
            working_on: "Updating hero spacing",
            speaking: false,
            provider: "antigravity",
            on_call: true
        )

        // 1. Canonical sculpted XdivePointerView renders crisp non-empty geometry.
        let pointerImg = try #require(ImageRenderer(
            content: XdivePointerView(color: Theme.Palette.prismCobalt, size: 28, pressScale: 0.90)
                .padding(8)
        ).cgImage)
        #expect(pointerImg.width >= 36 && pointerImg.height >= 36)

        // 2. PersistentMultiplayerCursorView (XdivePointer + obsidian glass pill + Avatar + AI icon + Name + working_on).
        for badgeOnLeft in [false, true] {
            let cursorView = PersistentMultiplayerCursorView(
                actor: neon,
                connectedNames: ["Neon"],
                speechLevel: 0,
                pressScale: 1.0,
                selected: false,
                badgeOnLeft: badgeOnLeft,
                onInteract: { _ in }
            )
            .padding(16)
            .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: cursorView)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width >= 260 && img.height >= 80)
        }

        // 3. ActorHoverGlanceCard with eye / eye.slash toggle renders cleanly in light and dark modes.
        for hidden in [false, true] {
            store.setCursorVisible(!hidden, for: neon.id)
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let card = ActorHoverGlanceCard(
                    actor: neon,
                    connectedNames: ["Neon"],
                    cursorVisibilityStore: store,
                    onSendMessage: { _, _ in true },
                    onToggleMute: { _ in },
                    onLeave: { _ in }
                )
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)

                let renderer = ImageRenderer(content: card)
                renderer.scale = 2.0
                let img = try #require(renderer.cgImage)
                #expect(img.width >= Int(ActorHoverGlanceCard.minWidth * 2))
                #expect(img.height >= 180)
            }
        }
    }
}
