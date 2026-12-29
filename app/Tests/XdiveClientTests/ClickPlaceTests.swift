import CoreGraphics
import Testing
@testable import XdiveClient
import XdiveCore

/// A click for an app in the back goes to a window of it, on whatever desktop that is. With none at that place the AI hears it.
@Suite struct ClickPlaceTests {
    private func poster(_ bounds: CGRect?) -> CGEventPoster {
        let p = CGEventPoster()
        p.windowAt = { pid, _ in bounds.map { .init(pid: pid, wid: 7, bounds: $0) } }
        return p
    }

    @Test func aClickWithNoWindowAtItsPlaceIsNeverOk() {
        let click = OSEvent(.mouseDown, x: 50, y: 50)
        for p in [poster(nil), poster(CGRect(x: 100, y: 100, width: 80, height: 60))] {
            #expect(throws: PostError.nothingThere) { try p.post(click, to: .process(0)) }
        }
        #expect(PostError.nothingThere.description.hasPrefix("nothing was clicked"))
    }

    /// Never a button of a dialog, also when that names no window, and nothing that doesn't say what it is.
    @Test func onlyTheDockAndMenusAreOutsideWindows() {
        for way in [["AXDockItem", "AXList", "AXApplication"], ["AXMenuBarItem", "AXMenuBar", "AXApplication"],
                    ["AXMenuItem", "AXMenu", "AXMenuBarItem", "AXMenuBar", "AXApplication"]] { #expect(Executor.isOutsideWindows(way)) }
        for way in [["AXButton", "AXDialog", "AXApplication"], ["AXButton", "AXPopover", "AXApplication"], ["AXButton", "AXApplication"],
                    ["AXMenuItem", "AXMenu", "AXWindow", "AXApplication"], ["AXMenuItem", "", "AXApplication"], ["AXDockItem", "AXList"], []] {
            #expect(!Executor.isOutsideWindows(way))
        }
    }

    /// The first click closes the window it lands in: the second never goes to the one behind it.
    @Test func aDoubleClickStaysInTheWindowOfItsFirst() throws {
        let p = CGEventPoster()
        var asked = 0
        p.windowAt = { pid, _ in asked += 1; return .init(pid: pid, wid: CGWindowID(asked), bounds: CGRect(x: 0, y: 0, width: 90, height: 90)) }
        for (kind, count) in [(OSEvent.Kind.mouseDown, 1), (.mouseUp, 1), (.mouseDown, 2), (.mouseUp, 2)] {
            try p.post(OSEvent(kind, x: 50, y: 50, clickState: count), to: .process(getpid()))
        }
        #expect(asked == 1)
    }

    @Test func aBarePlaceInAPageThatRestsIsNeverOk() {
        let poster = RecordingPoster(), e = Executor(mode: .background, targetApp: "com.apple.finder", poster: poster)
        (e.outsideWindows, e.preferAX) = ({ _ in nil }, false)
        func click() -> ExecOutcome {
            e.background(.click(x: 5, y: 5, button: .left, count: 1), planned: [OSEvent(.mouseDown, x: 5, y: 5), OSEvent(.mouseUp, x: 5, y: 5)],
                         planHeld: HeldState(), cursor: CGPoint(x: 5, y: 5), selection: nil)
        }
        e.pageRests = { _, _, _ in true }
        #expect(click().error == Executor.pageRests && poster.log.isEmpty)
        e.pageRests = { _, _, _ in false }
        #expect(click().ok && poster.log.count == 2)
    }

    /// An icon in the Dock or a sign in the menu bar belongs to no window, so no app has to be chosen first.
    @Test func whatIsInNoWindowIsPressedWithoutChoosingAnApp() {
        func click(_ pid: pid_t, _ role: String, only target: String? = nil, _ button: MouseButton = .left) -> (ExecOutcome, [String]) {
            var done: [String] = []
            let e = Executor(mode: .background, poster: RecordingPoster(), clock: SessionClock())
            e.targetApp = target
            e.outsideWindows = { _ in .init(pid: pid, role: role) { done.append($0); return true } }
            e.keepInFront = { _, _ in }
            let out = e.background(.click(x: 5, y: 5, button: button, count: 1), planned: [], planHeld: HeldState(), cursor: CGPoint(x: 5, y: 5), selection: nil)
            return (out, done)
        }
        #expect(click(1, "AXDockItem").0.ok && click(1, "AXDockItem").1 == ["AXPress"])
        #expect(click(1, "AXDockItem", only: nil, .right).1 == ["AXShowMenu"])
        #expect(click(getpid(), "AXMenuBarItem").1 == ["AXPress"])  // xDive's own menu opens
        let inside = click(getpid(), "AXMenuItem")  // what is in it is the person's
        #expect(!inside.0.ok && inside.1.isEmpty)
        let other = click(1, "AXDockItem", only: "an app that isn't there")
        #expect(!other.0.ok && other.1.isEmpty)
    }

    /// The Dock's icons aren't on any list of buttons, but say that they can be pressed.
    @Test func whatIsPressedAndWhatGetsTheClickItself() {
        #expect(!Executor.placeMatters.contains("AXDockItem") && Executor.placeMatters.isDisjoint(with: AXNode.pressRoles))
        #expect(Executor.placeMatters.isSuperset(of: ["AXWindow", "AXWebArea", "AXImage"]))  // a map, a drawing
    }
}
