import AppKit
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

/// Window-policy enforcement in `Executor`: zero hardcoded xDive-only blocks.
/// Any app/window (including xDive or password managers) is governed by `~/.xdive/window-policy.json`.
@Suite struct OwnWindowsStayTheirsTests {
    private let screen = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))
    private let xdive: pid_t = 7, notes: pid_t = 8, dock: pid_t = 9
    private let all: [Command] = [.click(x: 100, y: 100, button: .left, count: 1), .double(x: 100, y: 100), .type(text: "yes"), .press(keys: ["return"]), .press(keys: ["space"])]

    private func blockedPolicy() -> WindowPolicyStore {
        let doc = WindowPolicyDocument(version: 1, rules: [
            WindowPolicyRule(id: "password-managers", label: "Password managers", match: WindowPolicyMatch(category: "password_managers"), actorScope: "*", see: .hide, act: .block),
            WindowPolicyRule(id: "owner-ai-xdive", label: "xDive", match: WindowPolicyMatch(bundleID: "ai.xdive.app", app: "xDive"), actorScope: "owner_ai", see: .hide, act: .block),
        ])
        return WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("winpol-\(UUID().uuidString).json"), initial: doc)
    }

    private func hands(_ mode: InputMode, policy: WindowPolicyStore? = nil) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), hands = Executor(mode: mode, poster: poster)
        hands.windowPolicy = policy ?? WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("winpol-\(UUID().uuidString).json"), initial: .starter)
        (hands.isXdive, hands.isDock) = ({ [xdive] in $0 == xdive }, { [dock] in $0 == dock })
        (hands.outsideWindows, hands.preferAX, hands.appKeys) = ({ _ in nil }, false, AppKeys())
        return (hands, poster)
    }

    @Test func starterPolicyAllowsOwnerAIClicksInXdiveByDefault() {
        let (hands, _) = hands(.drive)
        hands.whoseWindow = { [xdive] _ in xdive }
        (hands.frontmostPID, hands.whoHasTheKeys, hands.pointerLocation) = ({ [xdive] in xdive }, { [xdive] in xdive }, { (100, 100) })
        #expect(hands.refusal(xdive, role: "AXButton") == nil)
        #expect(hands.execute(.click(x: 100, y: 100, button: .left, count: 1), mapping: screen).ok)
    }

    /// When a user adds a rule blocking an app (e.g. xDive), real clicks and keys are refused by that generic rule.
    @Test func aConfiguredBlockRuleRefusesClicksAndKeysGenerically() {
        let (hands, poster) = hands(.drive, policy: blockedPolicy())
        hands.whoseWindow = { [xdive, notes] in $0.x < 500 ? xdive : notes }
        (hands.frontmostPID, hands.whoHasTheKeys, hands.pointerLocation) = ({ [xdive] in xdive }, { [xdive] in xdive }, { (100, 100) })
        for command in all + [.drag(x1: 800, y1: 100, x2: 100, y2: 100), .holdMouse(button: .left)] {
            #expect(hands.execute(command, mapping: screen).error?.contains("blocked by window policy rule 'xDive'") == true, "\(command)")
        }
        #expect(poster.log.isEmpty && hands.held.isEmpty)
        #expect(hands.execute(.click(x: 800, y: 100, button: .left, count: 1), mapping: screen).ok, "the window beside it")
        hands.outsideWindows = { [xdive] _ in .init(pid: xdive, role: "AXMenuBarItem") { _ in true } }
        #expect(hands.execute(all[0], mapping: screen).ok, "menu bar item opens")
        hands.outsideWindows = { [xdive] _ in .init(pid: xdive, role: "AXMenuItem") { _ in true } }
        #expect(hands.execute(all[0], mapping: screen).error?.contains("blocked by window policy rule 'xDive'") == true)
    }

    @Test func backgroundTargetHonorsConfiguredBlockRule() {
        let (hands, poster) = hands(.background, policy: blockedPolicy())
        (hands.targetApp, hands.copiesOf) = ("xDive", { [xdive] _ in [xdive] })
        for command in all { #expect(hands.execute(command, mapping: screen).error?.contains("blocked by window policy rule 'xDive'") == true, "\(command)") }
        #expect(poster.log.isEmpty)
    }

    @Test func elementPressesHonorConfiguredBlockRule() {
        let me = getpid(), hands = Executor(mode: .background, poster: RecordingPoster())
        hands.windowPolicy = blockedPolicy()
        let button = ElementSnapshot(role: "AXButton", name: "Allow", frame: [0, 0, 10, 10], enabled: true, pid: me)
        for target in [nil, "xDive"] {
            (hands.targetApp, hands.copiesOf) = (target, { _ in [me] })
            for command in [Command.pressElement(n: 1), .focusElement(n: 1), .typeElement(n: 1, text: "yes")] {
                #expect(hands.executeElement(command, node: .application(pid: me), expected: button, mapping: nil).error?.contains("blocked by window policy rule 'xDive'") == true, "\(command)")
            }
        }
        #expect(hands.refusal(me, role: "AXMenuBarItem") == nil && hands.refusal(me, role: "AXMenuItem")?.contains("blocked by window policy rule 'xDive'") == true)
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

    @Test func whatIsXdive() throws {
        #expect(Apps.isXdive(getpid()) && Apps.isXdive(at: Bundle.main.bundleURL))
        let finder = try #require(Apps.find("com.apple.finder"))
        #expect(!Apps.isXdive(finder.processIdentifier) && !Apps.isXdive(at: finder.bundleURL) && !Apps.isXdive(at: nil))
    }
}
