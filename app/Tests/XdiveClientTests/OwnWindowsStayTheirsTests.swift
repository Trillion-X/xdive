import AppKit
import Testing
@testable import XdiveClient
import XdiveCore

/// "Allow", "Keep" and every other button in xDive is the person's own yes. An AI opens its menu, and presses nothing in it.
@Suite struct OwnWindowsStayTheirsTests {
    private let screen = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))
    private let xdive: pid_t = 7, notes: pid_t = 8
    private let all: [Command] = [.click(x: 100, y: 100, button: .left, count: 1), .double(x: 100, y: 100), .type(text: "yes"), .press(keys: ["return"]), .press(keys: ["space"])]

    private func hands(_ mode: InputMode) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), hands = Executor(mode: mode, poster: poster)
        hands.isXdive = { [xdive] in $0 == xdive }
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
    @Test(arguments: [InputMode.background, .drive]) func aLineInTheMenuOfItsDockIconIsTheirs(mode: InputMode) throws {
        let dock = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier)
        for isOfXdive in [true, false] {
            let (hands, poster) = hands(mode)
            var pressed = 0
            (hands.whoseWindow, hands.keepInFront) = ({ _ in dock }, { _, _ in })
            hands.outsideWindows = { _ in .init(pid: dock, role: "AXMenuItem", isOfXdive: isOfXdive) { _ in pressed += 1; return true } }
            let out = hands.execute(all[0], mapping: screen)
            #expect(out.ok != isOfXdive && (out.error == Executor.ownWindows) == isOfXdive)
            #expect((pressed + poster.log.count == 0) == isOfXdive)
        }
    }

    /// Another running copy of xDive is xDive as well, and an app of somebody else isn't.
    @Test func whatIsXdive() throws {
        #expect(Apps.isXdive(getpid()) && Apps.isXdive(at: Bundle.main.bundleURL))
        let finder = try #require(Apps.find("com.apple.finder"))
        #expect(!Apps.isXdive(finder.processIdentifier) && !Apps.isXdive(at: finder.bundleURL) && !Apps.isXdive(at: nil))
    }
}
