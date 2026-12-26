import AppKit
import Testing
@testable import XdiveClient

/// Around a film in HDR macOS says nine times a second that the screens have changed. Only one that really moved is news.
@MainActor struct ScreensMoveTests {
    private func macOSSaysSo() { NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }

    @Test func onlyAScreenThatMovedIsNews() {
        final class Desk { var screens: [Displays.Place] = [], news = 0 }
        let desk = Desk(), whole = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        desk.screens = [.init(id: 1, frame: whole, free: whole, scale: 2)]
        let watch = Displays.onMove(of: { desk.screens }) { desk.news += 1 }
        for _ in 0..<9 { macOSSaysSo() }
        #expect(desk.news == 0, "only its brightest white has changed")
        desk.screens[0].free.size.height -= 70
        for _ in 0..<2 { macOSSaysSo() }
        #expect(desk.news == 1, "the Dock came")
        desk.screens.append(.init(id: 2, frame: whole.offsetBy(dx: 1728, dy: 0), free: whole, scale: 1))
        macOSSaysSo()
        #expect(desk.news == 2, "a second screen")
        watch.cancel()
        desk.screens = []
        macOSSaysSo()
        #expect(desk.news == 2)
    }

    /// Made anew, they keep xdive busy just when somebody holds its keys.
    @Test func theCursorsWindowsStayWhenOnlyTheBrightnessChanges() {
        let overlay = OverlayController()
        (overlay.opensWindows, overlay.screenLayer.opensWindows) = (false, false)
        overlay.show()
        defer { overlay.hide() }
        let before = overlay.panels
        for _ in 0..<3 { macOSSaysSo() }
        #expect(overlay.panels.count == before.count && zip(overlay.panels, before).allSatisfy { $0 === $1 })
    }
}
