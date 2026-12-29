import AppKit
import Testing
@testable import XdiveClient
import XdiveCore

/// "Allow", "Keep" and every other button in xDive is the person's own yes. An AI opens its menu, and presses nothing in it.
@Suite struct OwnWindowsStayTheirsTests {
    private let screen = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))
    private let xdive: pid_t = 7, notes: pid_t = 8, dock: pid_t = 9
    private let all: [Command] = [.click(x: 100, y: 100, button: .left, count: 1), .double(x: 100, y: 100), .type(text: "yes"), .press(keys: ["return"]), .press(keys: ["space"])]

    private func hands(_ mode: InputMode) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), hands = Executor(mode: mode, poster: poster)
        (hands.isXdive, hands.isDock) = ({ [xdive] in $0 == xdive }, { [dock] in $0 == dock })
        (hands.outsideWindows, hands.preferAX, hands.appKeys) = ({ _ in nil }, false, AppKeys())
        return (hands, poster)
    }

    /// With the real pointer: xDive stands on the left half of the screen, the notes on the right.
    @Test func aRealClickAndKeysAreRefusedInWords() {
        let (hands, poster) = hands(.drive)
        hands.whoseWindow = { [xdive, notes] in $0.x < 500 ? xdive : notes }
        (hands.frontmostPID, hands.whoHasTheKeys, hands.pointerLocation) = ({ [xdive] in xdive }, { [xdive] in xdive }, { (100, 100) })
        for command in all + [.drag(x1: 800, y1: 100, x2: 100, y2: 100), .holdMouse(button: .left)] {
            #expect(hands.execute(command, mapping: screen).error == Executor.ownWindows, "\(command)")
        }
        #expect(poster.log.isEmpty && hands.held.isEmpty)
        #expect(hands.execute(.click(x: 800, y: 100, button: .left, count: 1), mapping: screen).ok, "the window beside it")
        hands.outsideWindows = { [xdive] _ in .init(pid: xdive, role: "AXMenuBarItem") { _ in true } }
        #expect(hands.execute(all[0], mapping: screen).ok, "its menu opens")
        hands.outsideWindows = { [xdive] _ in .init(pid: xdive, role: "AXMenuItem") { _ in true } }
        #expect(hands.execute(all[0], mapping: screen).error == Executor.ownWindows, "and what is in it is theirs")
    }

    @Test func whoChoseXdiveAsItsAppPressesNothingThereEither() {
        let (hands, poster) = hands(.background)
        (hands.targetApp, hands.copiesOf) = ("xDive", { [xdive] _ in [xdive] })
        for command in all { #expect(hands.execute(command, mapping: screen).error == Executor.ownWindows, "\(command)") }
        #expect(poster.log.isEmpty)
    }

    @Test func byNameItIsTheSame() {
        let me = getpid(), hands = Executor(mode: .background, poster: RecordingPoster())
        let button = ElementSnapshot(role: "AXButton", name: "Allow", frame: [0, 0, 10, 10], enabled: true, pid: me)
        for target in [nil, "xDive"] {
            (hands.targetApp, hands.copiesOf) = (target, { _ in [me] })
            for command in [Command.pressElement(n: 1), .focusElement(n: 1), .typeElement(n: 1, text: "yes")] {
                #expect(hands.executeElement(command, node: .application(pid: me), expected: button, mapping: nil).error == Executor.ownWindows, "\(command)")
            }
        }
        var menu = button
        menu.role = "AXMenuBarItem"
        #expect(hands.refusal(me, role: menu.role) == nil && hands.refusal(me, role: "AXMenuItem") == Executor.ownWindows)
    }

    /// The Dock draws the menu of an icon, so a line in xDive's belongs to the Dock.
    @Test(arguments: [InputMode.background, .drive]) func aLineInTheMenuOfItsDockIconIsTheirs(mode: InputMode) {
        for isInItsDockMenu in [true, false] {
            let (hands, poster) = hands(mode)
            var pressed = 0
            (hands.whoseWindow, hands.keepInFront) = ({ [dock] _ in dock }, { _, _ in })
            hands.outsideWindows = { [dock] _ in .init(pid: dock, role: "AXMenuItem", isInItsDockMenu: isInItsDockMenu) { _ in pressed += 1; return true } }
            let out = hands.execute(all[0], mapping: screen)
            #expect(out.ok != isInItsDockMenu && (out.error == Executor.ownWindows) == isInItsDockMenu)
            #expect((pressed + poster.log.count == 0) == isInItsDockMenu)
        }
    }

    /// By its name in the list it is the same line.
    @Test func aLineOfThatMenuIsNotPressedByNameEither() {
        let (hands, _) = hands(.background)
        hands.isInItsDockMenu = { _ in true }
        for pid in [dock, notes] {  // a helper of the Dock draws it, whatever that is called
            let line = ElementSnapshot(role: "AXMenuItem", name: "Quit", frame: [0, 0, 10, 10], enabled: true, pid: pid)
            #expect(hands.executeElement(.pressElement(n: 1), node: .application(pid: pid), expected: line, mapping: nil).error == Executor.ownWindows)
        }
    }

    /// A drag in three commands is a drag as well. And a press without a place goes down where it was checked.
    @Test func aHeldButtonIsNotLetGoOverXdive() {
        let (hands, poster) = hands(.drive)
        hands.whoseWindow = { [xdive, notes] in $0.x < 500 ? xdive : notes }
        var pointer = (x: 800.0, y: 100.0)
        hands.pointerLocation = { defer { pointer = (100, 100) }; return pointer }  // the person moves it right after the check
        #expect(hands.execute(.holdMouse(button: .left), mapping: screen).ok)
        #expect(poster.log.last?.0.kind == .mouseDown && poster.log.last?.0.x == 800)
        poster.clear()
        #expect(hands.execute(.move(x: 100, y: 100), mapping: screen).error == Executor.ownWindows && poster.log.isEmpty)
        #expect(hands.execute(.move(x: 700, y: 100), mapping: screen).ok)
        #expect(hands.execute(.releaseMouse, mapping: screen).ok && hands.held.isEmpty, "letting go always works")
    }

    /// Which window a real click lands in: xDive's see-through layers don't count, its panels do, however large.
    @Test func whatLiesClearIsNotInTheWay() {
        func row(_ pid: Int32, _ number: Int, layer: Int, _ frame: CGRect) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowNumber as String: NSNumber(value: number), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowBounds as String: ["X": frame.minX, "Y": frame.minY, "Width": frame.width, "Height": frame.height] as [String: CGFloat]]
        }
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800), pill = CGRect(x: 400, y: 700, width: 200, height: 60)
        let rows = [row(9, 3, layer: 20, display), row(xdive, 1, layer: 25, display), row(notes, 2, layer: 0, display)]
        func lands(_ x: Double, _ y: Double, through: Set<Int>, pointer: CGPoint = .zero) -> pid_t? {
            Executor.whoTakesAClick(at: CGPoint(x: x, y: y), rows, display: display, own: xdive, ownClickThrough: through, ownTakingClicks: [pill], pointer: pointer)
        }
        #expect(lands(100, 100, through: [1]) == notes && lands(500, 720, through: [1]) == xdive)
        #expect(lands(100, 100, through: []) == xdive, "a large panel somebody draws on")
        #expect(lands(100, 100, through: [], pointer: CGPoint(x: 500, y: 720)) == notes, "it takes clicks only while the pointer rests on the pill")
    }

    @Test func whatIsHeldGoesUpAlsoWhereNothingMayBePressed() {
        let (hands, poster) = hands(.background)
        (hands.targetApp, hands.copiesOf) = ("Notes", { [notes] _ in [notes] })
        #expect(hands.execute(.hold(key: "shift"), mapping: screen).ok)
        poster.clear()
        hands.isClosed = { _ in true }
        _ = hands.execute(.release(key: "shift"), mapping: screen)
        #expect(hands.held.isEmpty && poster.log.map(\.0.kind) == [.keyUp])
    }

    @Test func theDockIsKnownByItsProgram() {
        let rows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        let itsOwn = Set(rows.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }).filter(Apps.isDock).compactMap(SecureFieldMask.processPath)
        #expect(itsOwn.contains { $0.hasSuffix("/MacOS/Dock") } && !Apps.isDock(getpid()))
    }

    /// Another running copy of xDive is xDive as well, and an app of somebody else isn't.
    @Test func whatIsXdive() throws {
        #expect(Apps.isXdive(getpid()) && Apps.isXdive(at: Bundle.main.bundleURL))
        let finder = try #require(Apps.find("com.apple.finder"))
        #expect(!Apps.isXdive(finder.processIdentifier) && !Apps.isXdive(at: finder.bundleURL) && !Apps.isXdive(at: nil))
    }
}
