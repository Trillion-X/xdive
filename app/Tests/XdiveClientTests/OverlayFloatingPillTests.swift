import AppKit
import ScreenLookMacChrome
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveCore

@testable import XdiveClient

@Suite struct OverlayFloatingPillTests {
    @Test func clampingKeepsFloatingPillStrictlyInsideVisibleFrame() {
        let visibleFrame = CGRect(x: 0, y: 25, width: 1440, height: 815)
        let pillSize = CGSize(width: 124, height: 30)
        let margin = BuddyModel.floatingPillEdgeMargin
        let anchor = BuddyModel.defaultFloatingPillAnchor(in: visibleFrame)

        #expect(anchor.x == visibleFrame.midX)
        #expect(anchor.y == visibleFrame.maxY - BuddyModel.floatingPillDefaultBottomInset)

        // Drag far past every screen edge -> pill must stay fully inside visibleFrame with edge margin.
        let extremes: [CGSize] = [
            CGSize(width: -5000, height: -5000),
            CGSize(width: 5000, height: -5000),
            CGSize(width: -5000, height: 5000),
            CGSize(width: 5000, height: 5000),
        ]
        for offset in extremes {
            let result = BuddyModel.clampedFloatingPillPosition(
                anchor: anchor,
                offset: offset,
                pillSize: pillSize,
                in: visibleFrame,
                margin: margin
            )
            let pillFrame = CGRect(
                x: result.center.x - pillSize.width * 0.5,
                y: result.center.y - pillSize.height * 0.5,
                width: pillSize.width,
                height: pillSize.height
            )
            #expect(pillFrame.minX >= visibleFrame.minX + margin - 1e-6)
            #expect(pillFrame.maxX <= visibleFrame.maxX - margin + 1e-6)
            #expect(pillFrame.minY >= visibleFrame.minY + margin - 1e-6)
            #expect(pillFrame.maxY <= visibleFrame.maxY - margin + 1e-6)
        }

        // In-bounds custom offset is preserved verbatim.
        let gentle = CGSize(width: 180, height: -220)
        let placed = BuddyModel.clampedFloatingPillPosition(
            anchor: anchor,
            offset: gentle,
            pillSize: pillSize,
            in: visibleFrame
        )
        #expect(abs(placed.offset.width - gentle.width) < 1e-6)
        #expect(abs(placed.offset.height - gentle.height) < 1e-6)
    }

    @Test func customFloatingPillOffsetPersistsRestoresAndResets() throws {
        let suite = "ai.xdive.floating-pill-offset-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let model = BuddyModel(defaults: store)
        #expect(model.floatingPillOffset == .zero)
        #expect(model.hasCustomFloatingPillOffset == false)

        // Persist user-dragged offset.
        let custom = CGSize(width: 245, height: -310)
        model.setFloatingPillOffset(custom, persist: true)
        #expect(model.floatingPillOffset == custom)
        #expect(model.hasCustomFloatingPillOffset == true)
        #expect(store.dictionary(forKey: BuddyModel.floatingPillOffsetKey) != nil)

        // Fresh launch restores the exact persisted offset.
        let relaunched = BuddyModel(defaults: store)
        #expect(abs(relaunched.floatingPillOffset.width - custom.width) < 1e-6)
        #expect(abs(relaunched.floatingPillOffset.height - custom.height) < 1e-6)
        #expect(relaunched.hasCustomFloatingPillOffset == true)

        // Double-click / Settings reset returns to default and removes the stored key.
        relaunched.resetFloatingPillPosition()
        #expect(relaunched.floatingPillOffset == .zero)
        #expect(relaunched.hasCustomFloatingPillOffset == false)
        #expect(store.dictionary(forKey: BuddyModel.floatingPillOffsetKey) == nil)
    }

    @Test func hitTestRectIncludesFloatingListeningPillWhenVisibleAndRemainsClickThroughElsewhere() {
        let model = BuddyModel()
        model.visible = true
        model.set(state: .listening)
        #expect(model.confirm == nil)
        #expect(OverlayRootView.showsBuddyOrb(state: model.state, hasConfirm: false) == false)

        // Floating listening pill reports its screen rect on display 1; display 2 reports nil (must not clobber).
        let listeningPillRect = CGRect(x: 658, y: 781, width: 124, height: 30)
        model.setPillRect(listeningPillRect, for: 1)
        model.setPillRect(nil, for: 2)
        #expect(model.pillRect == listeningPillRect)

        let hitRect = OverlayController.interactivePillHitRect(visible: model.visible, pillRect: model.pillRect)
        #expect(hitRect != nil)
        #expect(hitRect?.contains(CGPoint(x: 720, y: 796)) == true)

        // Hovering over the floating listening pill captures mouse events; every other pixel stays click-through.
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 720, y: 796),
            visible: model.visible,
            pillRect: model.pillRect,
            isDraggingPill: false
        ) == true)
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 120, y: 120),
            visible: model.visible,
            pillRect: model.pillRect,
            isDraggingPill: false
        ) == false)

        // While actively dragging, fast cursor motion temporarily outside the pill rect must NOT drop mouse capture.
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 120, y: 120),
            visible: model.visible,
            pillRect: model.pillRect,
            isDraggingPill: true
        ) == true)

        // When hidden, nothing captures clicks.
        #expect(OverlayController.interactivePillHitRect(visible: false, pillRect: model.pillRect) == nil)
        #expect(OverlayController.shouldCaptureMouseEvents(
            pointer: CGPoint(x: 720, y: 796),
            visible: false,
            pillRect: model.pillRect,
            isDraggingPill: false
        ) == false)
    }

    @Test func smoothDragComputesLiveDeltaWithoutMutatingModelAndCommitsOnceOnEnd() throws {
        let suite = "ai.xdive.floating-pill-smooth-drag-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let model = BuddyModel(defaults: store)
        var offsetChangeEvents = 0
        model.onFloatingPillOffsetChanged = { _ in offsetChangeEvents += 1 }

        let visibleFrame = CGRect(x: 0, y: 25, width: 1440, height: 815)
        let pillSize = CGSize(width: 124, height: 30)
        let anchor = BuddyModel.defaultFloatingPillAnchor(in: visibleFrame)
        let startOffset = model.floatingPillOffset

        // Simulate 120fps drag frames without touching BuddyModel or UserDefaults.
        var lastUpdate = OverlayRootView.clampedDragUpdate(
            startOffset: startOffset,
            translation: .zero,
            anchor: anchor,
            pillSize: pillSize,
            in: visibleFrame
        )
        for step in 1...60 {
            let tx = CGSize(width: CGFloat(step) * 3.0, height: -CGFloat(step) * 4.0)
            lastUpdate = OverlayRootView.clampedDragUpdate(
                startOffset: startOffset,
                translation: tx,
                anchor: anchor,
                pillSize: pillSize,
                in: visibleFrame
            )
            #expect(abs(lastUpdate.liveDelta.width - tx.width) < 1e-6)
            #expect(abs(lastUpdate.liveDelta.height - tx.height) < 1e-6)
        }
        // Zero @Published mutations and zero UserDefaults writes during drag.
        #expect(model.floatingPillOffset == .zero)
        #expect(offsetChangeEvents == 0)
        #expect(store.dictionary(forKey: BuddyModel.floatingPillOffsetKey) == nil)

        // Clamping beyond the screen edge bounds liveDelta cleanly inside visibleFrame.
        let extreme = OverlayRootView.clampedDragUpdate(
            startOffset: startOffset,
            translation: CGSize(width: 9000, height: -9000),
            anchor: anchor,
            pillSize: pillSize,
            in: visibleFrame
        )
        #expect(extreme.committedCenter.x + pillSize.width * 0.5 <= visibleFrame.maxX - BuddyModel.floatingPillEdgeMargin + 1e-6)
        #expect(extreme.committedCenter.y - pillSize.height * 0.5 >= visibleFrame.minY + BuddyModel.floatingPillEdgeMargin - 1e-6)

        // Single commit on drag end persists once and matches final delta.
        model.setFloatingPillOffset(lastUpdate.committedOffset, persist: true)
        #expect(offsetChangeEvents == 1)
        #expect(abs(model.floatingPillOffset.width - 180) < 1e-6)
        #expect(abs(model.floatingPillOffset.height + 240) < 1e-6)
        #expect(store.dictionary(forKey: BuddyModel.floatingPillOffsetKey) != nil)
    }

    @MainActor
    @Test func speechBubbleUsesEditorialGeometryAndHugsShortTextWhileWrappingLongText() throws {
        _ = NSApplication.shared
        #expect(SpeechBubble.maxBubbleWidth == 296)
        #expect(SpeechBubble.cornerRadius == 16)

        let shortSay = BuddyModel.Bubble(text: "Opened Slack.", style: .say, start: 0)
        let longTranscript = BuddyModel.Bubble(
            text: "Check that the floating text bubble next to the cursor reads cleanly across light and dark surfaces",
            style: .transcript,
            start: 0
        )

        let shortHost = NSHostingController(rootView: SpeechBubble(bubble: shortSay, time: 2.0, tailOnLeft: true))
        let shortSize = shortHost.sizeThatFits(in: CGSize(width: 400, height: 200))
        #expect(shortSize.width > 80 && shortSize.width < 220, "short bubble should hug text instead of stretching to 296pt, got \(shortSize.width)")

        let longHost = NSHostingController(rootView: SpeechBubble(bubble: longTranscript, time: 0.0, tailOnLeft: true))
        let longSize = longHost.sizeThatFits(in: CGSize(width: 400, height: 200))
        #expect(longSize.width <= SpeechBubble.maxBubbleWidth + 0.5, "long bubble width \(longSize.width) exceeded 296pt")
        #expect(longSize.height > shortSize.height, "multi-line transcript should wrap vertically")

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            for (bubble, t) in [(shortSay, 2.0), (longTranscript, 0.0)] {
                let view = SpeechBubble(bubble: bubble, time: t, tailOnLeft: true)
                    .padding(16)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage)
                #expect(cg.width > 100 && cg.height > 40)
            }
        }
    }

    @MainActor
    @Test func floatingListeningPillStaysCompact() throws {
        _ = NSApplication.shared
        let model = BuddyModel()
        model.visible = true
        model.set(state: .listening)

        // Only the compact pill (with the word Stop), never a row of AIs beside it.
        let host = NSHostingController(rootView: PillContent(model: model, time: 0))
        let pillSize = host.sizeThatFits(in: CGSize(width: 800, height: 80))
        #expect(pillSize.width > 90 && pillSize.width < 210,
                "the listening pill must stay compact, got width \(pillSize.width)")
        #expect(pillSize.height <= 36)
    }

    @MainActor
    @Test func thePillSaysWhoHearsYouInOneLine() throws {
        _ = NSApplication.shared
        let model = BuddyModel()
        model.set(state: .listening)
        #expect(!model.showsPill || model.visible)
        model.visible = false
        #expect(!model.showsPill)
        // Without the pen, non-problem states do not make a bar.
        for quiet in [BuddyModel.Hears(who: ["ada"], words: "Ada hears you"), .init(who: ["ada", "kai", "juno"], words: "3 AIs hear you"),
                      .init(words: "Say a name"), .init(words: "xDive hears you"), .init(words: "One moment…"), .init(words: "The room hears you")] {
            model.hears = quiet
            #expect(!model.showsPill, "\(quiet.words) must not show a bar")
        }
        // Problems stay at the pill's place, and drawing keeps the bar for every state.
        for hears in [BuddyModel.Hears(words: "Nobody hears you", isOpen: false), .init(words: "Not answering", reach: .noAnswer)] {
            model.hears = hears
            #expect(model.showsPill, "also while everything else is hidden")
            let size = NSHostingController(rootView: PillContent(model: model, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 80))
            #expect(size.height == 36 && size.width > 150 && size.width < 360, "\(hears.words) takes \(size)")
        }
        model.isPenOut = true
        for hears in [BuddyModel.Hears(who: ["ada"], words: "Ada hears you"), .init(who: ["ada", "kai", "juno"], words: "3 AIs hear you"),
                      .init(words: "Say a name"), .init(words: "Nobody hears you", isOpen: false)] {
            model.hears = hears
            #expect(model.showsPill, "drawing keeps the bar")
            let size = NSHostingController(rootView: PillContent(model: model, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 80))
            #expect(size.height == 36 && size.width > 150 && size.width < 360, "\(hears.words) takes \(size)")
        }
        // Whatever else there is to say, it stays while the bar is up.
        model.showError("The speaker is gone")
        #expect(NSHostingController(rootView: PillContent(model: model, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 80)).height == 36)
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20)
        #expect(NSHostingController(rootView: PillContent(model: model, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 80)).height == 36)
    }

    @MainActor
    @Test func pausedFloatingPillHidesRedundantOrbStaysDraggableAndUsesTalkWaveformIcon() throws {
        _ = NSApplication.shared

        // Paused hides the redundant circular `||` orb above the pill (zero double pause).
        #expect(OverlayRootView.showsBuddyOrb(state: .paused, hasConfirm: false) == false)
        #expect(OverlayRootView.showsBuddyOrb(state: .listening, hasConfirm: false) == false)

        // Pill stays draggable in EVERY visible pill state including Paused.
        for state in [BuddyState.paused, .listening, .working, .thinking, .waiting, .done, .error] {
            #expect(OverlayRootView.isPillDraggable(state: state, hasConfirm: false) == true)
        }
        #expect(OverlayRootView.isPillDraggable(state: .idle, hasConfirm: true) == true)

        // Paused action button uses the exact same Talk waveform symbol as the main menu bar popover.
        #expect(LabelPill.pausedResumeSymbol == "waveform")

        // Dragging while Paused still computes live delta and commits cleanly.
        let visibleFrame = CGRect(x: 0, y: 25, width: 1440, height: 815)
        let anchor = BuddyModel.defaultFloatingPillAnchor(in: visibleFrame)
        let drag = OverlayRootView.clampedDragUpdate(
            startOffset: .zero,
            translation: CGSize(width: -160, height: -200),
            anchor: anchor,
            pillSize: CGSize(width: 112, height: 28),
            in: visibleFrame
        )
        #expect(abs(drag.committedOffset.width + 160) < 1e-6)
        #expect(abs(drag.committedOffset.height + 200) < 1e-6)

        // Compact Paused pill renders crisply in both light and dark modes.
        let model = BuddyModel()
        model.visible = true
        model.set(state: .paused, text: "Paused")
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let pillView = PillContent(model: model, time: 0)
                .padding(8)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: pillView)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage)
            #expect(cg.width > 120 && cg.height > 40)
        }
    }

    @MainActor
    @Test func openInPopoverUsesSeamlessRoundedTriangleNubWithZeroColorSeam() throws {
        _ = NSApplication.shared

        // The triangle and the body are one fill in BOTH dark and light modes, with no grey triangle of the system's.
        let sampleHarnesses = [
            InstalledHarnessItem(id: "antigravity", name: "Antigravity", provider: "antigravity", category: "ide", launch_kind: "app", is_host: true),
            InstalledHarnessItem(id: "claude-code", name: "Claude Code", provider: "claude", category: "cli", launch_kind: "terminal", is_host: false),
            InstalledHarnessItem(id: "terminal", name: "Terminal", provider: "local", category: "terminal", launch_kind: "terminal", is_host: false),
        ]

        let configs: [(scheme: ColorScheme, appearance: NSAppearance.Name)] = [
            (.dark, .darkAqua),
            (.light, .aqua),
        ]
        for cfg in configs {
            let pop = AgentOpenInPopover(
                actorName: "Antigravity",
                harnesses: sampleHarnesses,
                loading: false,
                staticRender: true,
                onSelect: { _ in }
            )
            // As the hover popover pads it: room for the triangle above, 8 on the other sides.
            .padding(EdgeInsets(top: 14, leading: 8, bottom: 8, trailing: 8))
            .popoverBubble(PopoverBubbleShape(arrowOffsetX: 110), blurs: false)
            .environment(\.colorScheme, cfg.scheme)

            let renderer = ImageRenderer(content: pop)
            renderer.scale = 2
            let appearance = try #require(NSAppearance(named: cfg.appearance))
            var cgImage: CGImage?
            appearance.performAsCurrentDrawingAppearance {
                cgImage = renderer.cgImage
            }
            let cg = try #require(cgImage)
            let rep = NSBitmapImageRep(cgImage: cg)

            // Sample pixel inside the triangle nub (center x=220px, y=10px at 2x) vs solid popover body margin (x=14px, y=44px).
            let nubColor = try #require(rep.colorAt(x: cg.width / 2, y: 10)?.usingColorSpace(.sRGB))
            let bodyColor = try #require(rep.colorAt(x: 14, y: 44)?.usingColorSpace(.sRGB))
            #expect(nubColor.alphaComponent > 0.90, "triangle nub should be filled with the popover surface")
            #expect(abs(nubColor.redComponent - bodyColor.redComponent) < 0.03,
                    "triangle nub red \(nubColor.redComponent) must match body \(bodyColor.redComponent)")
            #expect(abs(nubColor.greenComponent - bodyColor.greenComponent) < 0.03,
                    "triangle nub green \(nubColor.greenComponent) must match body \(bodyColor.greenComponent)")
            #expect(abs(nubColor.blueComponent - bodyColor.blueComponent) < 0.03,
                    "triangle nub blue \(nubColor.blueComponent) must match body \(bodyColor.blueComponent)")
        }
    }

    @Test func tactilePressStyleFollowsDesignSystemMotionContract() {
        let press = MacLook.current.rows(PressLook.self)
        #expect(press.pressScale.text == 0.97)
        #expect(press.pressScale.icon == 0.95)
        #expect(Theme.Duration.press == 0.08)
        #expect(Theme.Duration.release == 0.15)
        #expect(Theme.Duration.overlayEnter == 0.25)
        #expect(Theme.Duration.overlayExit == 0.15)
    }

    /// A row with a wrong name or a missing number is found here, not on somebody's screen.
    @MainActor @Test func everySharedPartFindsItsLook() throws {
        try MacLook.current.check(MotionRows.self, ButtonFaceLook.self, PressLook.self, SwitchLook.self, SurfaceLook.self, SmallLook.self, CursorLook.self)
    }
}
