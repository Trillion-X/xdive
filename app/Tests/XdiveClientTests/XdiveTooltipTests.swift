import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import XdiveClient

@Suite struct XdiveTooltipTests {
    @Test func titleRepeatsLabelSuppressesRedundantTitlesUnlessShortcutAddsInfo() {
        // Exact & case/whitespace-insensitive repeats are suppressed.
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "Library", tooltipLabel: "Library") == true)
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "  Open   Library ", tooltipLabel: "open library") == true)
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "Open Library", tooltipLabel: "Library") == true)

        // Empty or blank tooltips are always suppressed.
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: nil, tooltipLabel: "   ") == true)
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "Settings", tooltipLabel: nil) == true)

        // Adding a keyboard shortcut ALWAYS allows the tooltip even when text matches.
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "Stop", tooltipLabel: "Stop", shortcut: "Esc ×2") == false)
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: "Settings", tooltipLabel: "Settings", shortcut: "⌘,") == false)

        // Icon-only triggers (nil visible label) and genuinely additive descriptions are allowed.
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(visibleTriggerLabel: nil, tooltipLabel: "Dismiss") == false)
        #expect(XdiveTooltipPolicy.titleRepeatsLabel(
            visibleTriggerLabel: "Invite",
            tooltipLabel: "Copy 1-line invite to drop into any chat and attach installed harnesses"
        ) == false)
    }

    @Test func tooltipPlacementOpensAboveByDefaultFlipsBelowAtTopEdgeAndShiftsHorizontally() {
        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let cardSize = CGSize(width: 180, height: 32)

        // 1. Default: opens ABOVE trigger with exact 6pt offset, never overlapping anchor.
        let midAnchor = CGRect(x: 680, y: 400, width: 80, height: 28)
        let above = XdiveTooltipPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: midAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(above.placedAbove == true)
        #expect(above.cardFrameQuartz.maxY == midAnchor.minY - XdiveTooltipPolicy.preferredOffset)
        #expect(!above.cardFrameQuartz.intersects(midAnchor))

        // 2. Top edge collision: flips BELOW trigger with exact 6pt offset.
        let topAnchor = CGRect(x: 680, y: 34, width: 80, height: 28)
        let flipped = XdiveTooltipPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: topAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(flipped.placedAbove == false)
        #expect(flipped.cardFrameQuartz.minY == topAnchor.maxY + XdiveTooltipPolicy.preferredOffset)
        #expect(!flipped.cardFrameQuartz.intersects(topAnchor))

        // 3. Left & right edge collisions: shifts sideways to stay inside 8pt collisionPadding.
        let leftAnchor = CGRect(x: 4, y: 400, width: 28, height: 28)
        let leftShifted = XdiveTooltipPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: leftAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(leftShifted.cardFrameQuartz.minX >= visible.minX + XdiveTooltipPolicy.collisionPadding)

        let rightAnchor = CGRect(x: 1410, y: 400, width: 28, height: 28)
        let rightShifted = XdiveTooltipPlacement.compute(
            cardSize: cardSize,
            anchorQuartzRect: rightAnchor,
            visibleFrameQuartz: visible,
            mainDisplayHeight: 900
        )
        #expect(rightShifted.cardFrameQuartz.maxX <= visible.maxX - XdiveTooltipPolicy.collisionPadding)
    }

    @MainActor
    @Test func tooltipControllerRespectsInitialDelayWarmWindowAndRepeatsSuppression() async throws {
        var fakeClockMs: Int64 = 10_000
        let controller = XdiveTooltipController(
            initialDelayMs: 90,
            warmWindowMs: 400,
            nowMs: { fakeClockMs }
        )

        #expect(XdiveTooltipPolicy.defaultInitialDelayMs == 450)
        #expect(XdiveTooltipPolicy.defaultWarmWindowMs == 400)

        let anchorA = CGRect(x: 500, y: 300, width: 32, height: 28)
        let anchorB = CGRect(x: 540, y: 300, width: 32, height: 28)

        // 1. Repeating label with no shortcut never opens.
        controller.beginHover(
            ownerID: "dup",
            label: "Invite",
            shortcut: nil,
            visibleTriggerLabel: "Invite",
            anchorRect: anchorA,
            openPanelWindow: false
        )
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.isPresented == false)

        // 2. Quick pass-through (< initialDelayMs) never flashes open.
        controller.beginHover(
            ownerID: "btn-a",
            label: "Settings",
            shortcut: "⌘,",
            anchorRect: anchorA,
            openPanelWindow: false
        )
        try await Task.sleep(for: .milliseconds(25))
        #expect(controller.isPresented == false)
        controller.endHover(ownerID: "btn-a")
        try await Task.sleep(for: .milliseconds(110))
        #expect(controller.isPresented == false)

        // 3. Sustained hover opens tooltip with label + shortcut.
        controller.beginHover(
            ownerID: "btn-a",
            label: "Settings",
            shortcut: "⌘,",
            anchorRect: anchorA,
            openPanelWindow: false
        )
        for _ in 0..<25 where !controller.isPresented {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.isPresented == true)
        #expect(controller.state.label == "Settings")
        #expect(controller.state.shortcut == "⌘,")
        #expect(controller.state.isWarmSwitch == false, "cold open must animate in with 150ms easeOut")
        #expect(XdiveTooltipPolicy.preScale == 0.98, "tooltip pre-scale must match --scale-small (0.98)")

        // 4. Leaving btn-a starts the 400ms warm window; hovering btn-b at +150ms opens INSTANTLY (0ms).
        controller.endHover(ownerID: "btn-a")
        #expect(controller.isPresented == false)
        fakeClockMs += 150
        #expect(controller.isWarm == true)

        controller.beginHover(
            ownerID: "btn-b",
            label: "Quit xdive",
            shortcut: "⌘Q",
            anchorRect: anchorB,
            openPanelWindow: false
        )
        #expect(controller.isPresented == true, "adjacent control inside 400ms warm window must open immediately")
        #expect(controller.state.isWarmSwitch == true, "warm-window handoff must skip enter animation (0ms)")
        #expect(controller.state.visualVisible == true, "warm-window handoff must become visually visible synchronously")
        #expect(controller.state.label == "Quit xdive")
        #expect(controller.state.shortcut == "⌘Q")

        // 5. After > 400ms cool-down, warm window expires and initial delay applies again.
        controller.endHover(ownerID: "btn-b")
        fakeClockMs += 500
        #expect(controller.isWarm == false)

        controller.beginHover(
            ownerID: "btn-c",
            label: "Dismiss",
            anchorRect: anchorA,
            openPanelWindow: false
        )
        #expect(controller.isPresented == false, "expired warm window must wait for initial hover delay")
        controller.dismiss()
    }

    @MainActor
    @Test func tooltipViewRendersCleanlyWithShortcutAndMaxWidthInLightAndDarkModes() throws {
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let shortView = XdiveTooltip("Settings", shortcut: "⌘,")
                .padding(8)
                .environment(\.colorScheme, scheme)
            let shortRenderer = ImageRenderer(content: shortView)
            shortRenderer.scale = 2.0
            let shortImg = try #require(shortRenderer.cgImage)
            #expect(shortImg.width > 80 && shortImg.height > 40)

            let longView = XdiveTooltip(
                "Copy 1-line invite to drop into any chat and attach installed harnesses across your Mac",
                shortcut: "⌘I"
            )
            .environment(\.colorScheme, scheme)
            let longRenderer = ImageRenderer(content: longView)
            longRenderer.scale = 2.0
            let longImg = try #require(longRenderer.cgImage)
            #expect(longImg.width <= Int(XdiveTooltipPolicy.maxWidth * 2) + 4, "tooltip width must respect 320pt maxWidth")
            #expect(longImg.height > 60)
        }
    }

    @MainActor
    @Test func tooltipUsesCleanMacOSPaddingAndCornerRadiusWithoutCrampingLongText() throws {
        #expect(XdiveTooltip.horizontalPadding == 10)
        #expect(XdiveTooltip.verticalPadding == 6)
        #expect(XdiveTooltip.cornerRadius == 8)

        let surfaceTooltip = XdiveTooltip("Choose isolated virtual display or background window for Alec")
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: surfaceTooltip)
        renderer.scale = 2.0
        let img = try #require(renderer.cgImage)
        #expect(img.width <= Int(XdiveTooltipPolicy.maxWidth * 2) + 4)
        // Two wrapped lines (~14pt * 2 + 2pt lineSpacing = 30pt) + 12pt vertical padding -> >= 42pt (84px @2x).
        #expect(img.height >= 76, "multi-line tooltip must retain clean vertical inner padding, got \(img.height)px @2x")
    }
}
