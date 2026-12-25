import ScreenLookMacChrome
import Testing
@testable import XdiveClient

/// What the tooltip does (delay, warm window, place, repeated words) is tested with the shared part. This is what xDive gives it.
@Suite struct XdiveTooltipTests {
    @MainActor
    @Test func xDivesTooltipKeepsItsNumbers() {
        let rows = MacLook.current.rows(TooltipLook.self)
        #expect(rows.initialDelayMs == 450)
        #expect(rows.warmWindowMs == 400)
        #expect(rows.placement.offset == 6 && rows.placement.collisionPadding == 8)
        #expect(rows.maxWidth == 320 && rows.horizontalPadding == 10 && rows.verticalPadding == 6 && rows.cornerRadius == 8)
        #expect(rows.startScale == 0.98)
        #expect(!rows.followsWindowSharing, "the card can be read by a capture, like every other panel of xDive")
    }
}
