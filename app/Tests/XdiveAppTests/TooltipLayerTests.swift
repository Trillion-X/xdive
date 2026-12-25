import AppKit
@testable import ScreenLookMacChrome
import Testing

/// A card opened at a cursor floats far above every menu, and most of its buttons are only a sign: what they do stands in their
/// tooltip, so that one has to be above the card.
@MainActor @Suite struct TooltipLayerTests {
    @Test(arguments: [nil, NSWindow.Level.normal.rawValue, NSWindow.Level.screenSaver.rawValue + 1])
    func aTooltipStandsAboveTheWindowItsButtonIsIn(_ layer: Int?) throws {
        _ = NSApplication.shared
        let surface = TooltipPanelSurface(state: TooltipState(), rows: MacLook.current.rows(TooltipLook.self)) { _ in }
        // Far outside every screen.
        let place = CGRect(x: -9000, y: -9000, width: 80, height: 24)
        surface.show(panelFrame: place, sharing: nil, over: layer)
        defer { surface.hide() }
        let panel = try #require(NSApp.windows.compactMap { $0 as? TooltipPanel }.first { $0.isVisible && $0.frame.minX < -8000 })
        #expect(panel.level.rawValue > layer ?? 0 && panel.level.rawValue > NSWindow.Level.popUpMenu.rawValue, "above menus and above its own window")
        // The same tooltip goes on to a button of another window.
        surface.show(panelFrame: place, sharing: nil, over: NSWindow.Level.screenSaver.rawValue + 1)
        #expect(panel.level.rawValue > NSWindow.Level.screenSaver.rawValue + 1)
    }
}
