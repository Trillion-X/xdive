import CoreGraphics
import Testing
@testable import XdiveClient

@Suite struct WindowDragTests {
    private let mail = PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "Inbox", frame: CGRect(x: 100, y: 300, width: 900, height: 600))
    private let bar = CGPoint(x: 400, y: 310)

    private func drag(to frame: CGRect, by: CGPoint = CGPoint(x: 0, y: -60)) -> Bool {
        var drag = WindowDrag(at: bar, windows: [mail])
        return drag?.follows(CGPoint(x: bar.x + by.x, y: bar.y + by.y)) { frame } ?? false
    }

    @Test func aWindowThatGoesWithThePointerIsCarried() {
        #expect(drag(to: mail.frame.offsetBy(dx: 0, dy: -60)))
        #expect(drag(to: mail.frame.offsetBy(dx: 80, dy: 0), by: CGPoint(x: 80, y: 0)))
        #expect(drag(to: CGRect(x: 180, y: 250, width: 700, height: 400)), "a tiled window takes its old size back as it is picked up")
    }

    @Test func selectingTextDrawingAndResizingAreNotCarrying() {
        #expect(!drag(to: mail.frame), "the window stood still")
        #expect(!drag(to: CGRect(x: 40, y: 300, width: 960, height: 600)), "left edge")
        #expect(!drag(to: CGRect(x: 100, y: 240, width: 900, height: 660)), "top edge")
        #expect(!drag(to: CGRect(x: 40, y: 240, width: 960, height: 660)), "top left corner")
        #expect(!drag(to: CGRect(x: 100, y: 300, width: 900, height: 700)), "bottom edge")
        #expect(WindowDrag(at: CGPoint(x: 5, y: 5), windows: [mail]) == nil)
    }

    @Test func aLongDragInsideAWindowCostsOnlyAFewLooks() {
        var drag = WindowDrag(at: bar, windows: [mail])!, looks = 0
        for step in 0..<2000 {
            _ = drag.follows(CGPoint(x: bar.x + CGFloat(step), y: bar.y)) { looks += 1; return mail.frame }
        }
        #expect(looks <= 7)
        #expect(!drag.isCarried)
    }

    @Test func theFrontWindowIsTheOneThatIsHeld() {
        let front = PlacedWindow(windowID: 9, pid: 300, appName: "Notes", title: "", frame: CGRect(x: 380, y: 290, width: 200, height: 200))
        #expect(WindowDrag(at: bar, windows: [front, mail])?.window.windowID == 9)
    }
}
