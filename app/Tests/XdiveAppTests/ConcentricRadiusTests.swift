import AppKit
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite(.serialized) struct ConcentricRadiusTests {
    @Test func concentricMathHelpersEnforceFormulaAndEqualCornerInset() {
        #expect(Theme.Radius.concentricInner(outer: 26, inset: 8) == 18)
        #expect(Theme.Radius.concentricInner(outer: 10, inset: 4) == 6)
        #expect(Theme.Radius.concentricInner(outer: 8, inset: 12) == 0)
        #expect(Theme.Radius.concentricInner(outer: 8, inset: 12, minimum: 4) == 4)
        #expect(Theme.Radius.concentricOuter(inner: 6, inset: 4) == 10)
        #expect(Theme.Radius.concentricOuter(inner: 18, inset: 8) == 26)
        #expect(Theme.Radius.nested(in: 24, gap: 12) == 12)

        // Exact concentric match (equal corner inset px == py and R_inner == R_outer - p).
        #expect(Theme.Radius.isConcentric(outer: 26, inner: 18, insetX: 8, insetY: 8))
        #expect(Theme.Radius.isConcentric(outer: 10, inner: 6, insetX: 4, insetY: 4))

        // Screenshot 2 known-bad regression: asymmetric 8pt horizontal vs 5pt vertical inset fails!
        #expect(!Theme.Radius.isConcentric(outer: 10, inner: 6, insetX: 8, insetY: 5))
        // Mismatched radius with symmetric inset also fails!
        #expect(!Theme.Radius.isConcentric(outer: 14, inner: 12, insetX: 10, insetY: 10))
    }

    @Test func settingsSidebarAndTahoeWindowFormTripleConcentricLadder() {
        // Level 1: macOS 26 Tahoe unified window (26pt) -> 8pt symmetric inset -> floating sidebar (18pt).
        #expect(Theme.Radius.tahoeWindow == 26)
        #expect(Theme.Radius.tahoeSidebarInset == 8)
        #expect(Theme.Radius.tahoeSidebar == 18)
        #expect(
            Theme.Radius.isConcentric(
                outer: Theme.Radius.tahoeWindow,
                inner: Theme.Radius.tahoeSidebar,
                insetX: Theme.Radius.tahoeSidebarInset,
                insetY: Theme.Radius.tahoeSidebarInset
            )
        )

        // Level 2: Floating sidebar (18pt) -> 8pt horizontal inset -> sidebar row (10pt).
        #expect(SettingsMetrics.sidebarRowCornerRadius == 10)
        #expect(
            Theme.Radius.isConcentric(
                outer: Theme.Radius.tahoeSidebar,
                inner: SettingsMetrics.sidebarRowCornerRadius,
                insetX: Theme.Radius.tahoeSidebarInset,
                insetY: Theme.Radius.tahoeSidebarInset
            )
        )

        // Level 3: Sidebar row (10pt) -> equal 4pt leading/vertical inset -> icon tile (6pt).
        #expect(SettingsMetrics.sidebarIconSize == 22)
        #expect(SettingsMetrics.sidebarIconCornerRadius == 6)
        #expect(SettingsMetrics.sidebarRowCornerInset == 4)
        #expect(
            Theme.Radius.isConcentric(
                outer: SettingsMetrics.sidebarRowCornerRadius,
                inner: SettingsMetrics.sidebarIconCornerRadius,
                insetX: SettingsMetrics.sidebarRowCornerInset,
                insetY: SettingsMetrics.sidebarRowCornerInset
            )
        )
    }

    @Test func sharedControlsSatisfyConcentricInvariants() {
        // CanopySwitch: 7pt track - 2pt inset == 5pt thumb.
        #expect(
            Theme.Radius.isConcentric(
                outer: CanopySwitch.trackCornerRadius,
                inner: CanopySwitch.thumbCornerRadius,
                insetX: CanopySwitch.trackInset,
                insetY: CanopySwitch.trackInset
            )
        )

        // ScreenLookTactileSlider: 4pt track - 1pt inset == 3pt active fill (normal), 3pt - 1pt == 2pt (compact).
        #expect(
            Theme.Radius.isConcentric(
                outer: ScreenLookTactileSliderMetrics.trackCornerRadius,
                inner: ScreenLookTactileSliderMetrics.fillCornerRadius,
                insetX: ScreenLookTactileSliderMetrics.trackFillInset,
                insetY: ScreenLookTactileSliderMetrics.trackFillInset
            )
        )
        #expect(
            Theme.Radius.isConcentric(
                outer: ScreenLookTactileSliderMetrics.compactTrackCornerRadius,
                inner: ScreenLookTactileSliderMetrics.compactFillCornerRadius,
                insetX: ScreenLookTactileSliderMetrics.compactTrackFillInset,
                insetY: ScreenLookTactileSliderMetrics.compactTrackFillInset
            )
        )

        // ScreenLookMetrics: 10pt control - 2pt inset == 8pt nested control.
        #expect(
            Theme.Radius.isConcentric(
                outer: ScreenLookMetrics.cornerRadius,
                inner: ScreenLookMetrics.nestedCornerRadius,
                insetX: 2,
                insetY: 2
            )
        )

        // Onboarding / Settings segmented tracks: field (12) - 3 == segment (9), button (8) - 2 == 6.
        #expect(Theme.Radius.isConcentric(outer: Theme.Radius.field, inner: Theme.Radius.segment, insetX: 3, insetY: 3))
        #expect(
            Theme.Radius.isConcentric(
                outer: Theme.Radius.button,
                inner: Theme.Radius.concentricInner(outer: Theme.Radius.button, inset: 2),
                insetX: 2,
                insetY: 2
            )
        )

        // UnifiedActionCard (12pt) -> 4pt inset -> UnifiedActionRow (8pt).
        #expect(
            Theme.Radius.isConcentric(
                outer: Theme.Radius.card,
                inner: Theme.Radius.concentricInner(outer: Theme.Radius.card, inset: UnifiedActionCard<EmptyView>.contentInset),
                insetX: UnifiedActionCard<EmptyView>.contentInset,
                insetY: UnifiedActionCard<EmptyView>.contentInset
            )
        )

        // Popover Coordinator Card concentric ladder (crisp 12pt Theme.Radius.card, NEVER a 16pt pill on a 34pt row):
        // Level 1: Coordinator card (12pt) -> 3pt symmetric chatBodyInset -> Composer tray (9pt)
        #expect(PopoverCoordinatorMetrics.cardRadius == Theme.Radius.card)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.cardRadius,
                inner: PopoverCoordinatorMetrics.composerTrayRadius,
                insetX: PopoverCoordinatorMetrics.chatBodyInset,
                insetY: PopoverCoordinatorMetrics.chatBodyInset
            )
        )
        // Level 2: Composer tray (9pt) -> 3pt symmetric railInset -> Action buttons (6pt)
        #expect(PopoverCoordinatorMetrics.composerButtonRadius == Theme.Radius.chip)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.composerTrayRadius,
                inner: PopoverCoordinatorMetrics.composerButtonRadius,
                insetX: PopoverCoordinatorMetrics.composerRailInset,
                insetY: PopoverCoordinatorMetrics.composerRailInset
            )
        )
        // Collapsed Coordinator row (12pt card, 34pt tall) -> 6pt inset -> 22pt working badge (6pt)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.cardRadius,
                inner: PopoverCoordinatorMetrics.headerBadgeRadius,
                insetX: PopoverCoordinatorMetrics.headerBadgeInset,
                insetY: PopoverCoordinatorMetrics.headerBadgeInset
            )
        )
        // Mention dropdown (12pt) -> 4pt symmetric inset -> row (8pt)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.mentionOuterRadius,
                inner: PopoverCoordinatorMetrics.mentionRowRadius,
                insetX: PopoverCoordinatorMetrics.mentionInset,
                insetY: PopoverCoordinatorMetrics.mentionInset
            )
        )
        // Working shimmer pill (10pt) -> 4pt symmetric inset -> tactile red Stop button (6pt)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.workingPillRadius,
                inner: PopoverCoordinatorMetrics.workingPillStopRadius,
                insetX: PopoverCoordinatorMetrics.workingPillInset,
                insetY: PopoverCoordinatorMetrics.workingPillInset
            )
        )
        // Coordinator card (12pt) -> 4pt symmetric decision inset -> decision buttons (8pt == Live button)
        #expect(PopoverCoordinatorMetrics.decisionButtonRadius == Theme.Radius.button)
        #expect(
            Theme.Radius.isConcentric(
                outer: PopoverCoordinatorMetrics.cardRadius,
                inner: PopoverCoordinatorMetrics.decisionButtonRadius,
                insetX: PopoverCoordinatorMetrics.decisionInset,
                insetY: PopoverCoordinatorMetrics.decisionInset
            )
        )

        // Express Onboarding card (12pt) -> 4pt inset -> pointer/harness row (8pt); 12pt -> 6pt inset -> badge (6pt)
        #expect(ExpressOnboardingMetrics.cardRadius == Theme.Radius.card)
        #expect(
            Theme.Radius.isConcentric(
                outer: ExpressOnboardingMetrics.cardRadius,
                inner: ExpressOnboardingMetrics.rowRadius,
                insetX: ExpressOnboardingMetrics.cardInset,
                insetY: ExpressOnboardingMetrics.cardInset
            )
        )
        #expect(
            Theme.Radius.isConcentric(
                outer: ExpressOnboardingMetrics.cardRadius,
                inner: ExpressOnboardingMetrics.badgeRadius,
                insetX: ExpressOnboardingMetrics.badgeInset,
                insetY: ExpressOnboardingMetrics.badgeInset
            )
        )
    }

    @Test func chatStreamScrollFadeMetricsDissolveEdgesWithoutSolidWall() {
        // Short thread fits viewport -> zero dimming at both edges
        let fits = ChatStreamScrollFadeMetrics.edgeProgress(
            contentOffsetY: 0,
            topInset: 0,
            contentHeight: 90,
            viewportHeight: 156
        )
        #expect(fits.top == 0.0)
        #expect(fits.bottom == 0.0)

        // Anchored at bottom of tall thread -> full progressive top fade, crisp bottom
        let atBottom = ChatStreamScrollFadeMetrics.edgeProgress(
            contentOffsetY: 180,
            topInset: 0,
            contentHeight: 336,
            viewportHeight: 156
        )
        #expect(atBottom.top == 1.0)
        #expect(atBottom.bottom == 0.0)

        // Scrolled into middle of thread -> both top and bottom dissolve smoothly
        let middle = ChatStreamScrollFadeMetrics.edgeProgress(
            contentOffsetY: 80,
            topInset: 0,
            contentHeight: 336,
            viewportHeight: 156
        )
        #expect(middle.top == 1.0)
        #expect(middle.bottom == 1.0)

        // Airy blur veil never turns into a 100% opaque solid wall
        #expect(ChatStreamScrollFadeMetrics.topBlurMaxOpacity < 0.85)
        #expect(ChatStreamScrollFadeMetrics.bottomBlurMaxOpacity < 0.85)
        #expect(ChatStreamScrollFadeMetrics.edgeBlurMaskStops.last?.opacity == 0.0)
    }

    @MainActor
    @Test func liveSettingsWindowSidebarHasSymmetricConcentricInsetsOnTahoe() async {
        let suite = "ai.xdive.tests.concentric-settings-window.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let w = AppWindows.make("settings", state: state)
        w.isReleasedWhenClosed = false
        defer { w.orderOut(nil) }

        #expect(w.styleMask.contains(.fullSizeContentView))
        #expect(w.toolbarStyle == .unified)
        #expect(w.titlebarSeparatorStyle == .none)

        w.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        w.layoutIfNeeded()

        guard let root = w.contentView?.superview else {
            Issue.record("Expected NSThemeFrame superview on Settings NSWindow")
            return
        }

        func findView(named fragment: String, in view: NSView) -> NSView? {
            if String(describing: type(of: view)).contains(fragment) { return view }
            for sub in view.subviews {
                if let match = findView(named: fragment, in: sub) { return match }
            }
            return nil
        }

        if #available(macOS 26.0, *),
           let glassSidebar = findView(named: "NSContainerConcentricGlassEffectView", in: root) {
            let rect = glassSidebar.convert(glassSidebar.bounds, to: nil)
            let winH = w.frame.height
            let leftInset = rect.minX
            let bottomInset = rect.minY
            let topInset = winH - rect.maxY

            // Regression guard for Screenshot 1: previously bottomInset was -2pt due to -10pt vertical shift.
            #expect(leftInset > 0)
            #expect(abs(leftInset - topInset) <= 1.0, "Top-left corner inset must be symmetric: L=\(leftInset) T=\(topInset)")
            #expect(abs(leftInset - bottomInset) <= 1.0, "Bottom-left corner inset must be symmetric: L=\(leftInset) B=\(bottomInset)")
        }
    }
}
