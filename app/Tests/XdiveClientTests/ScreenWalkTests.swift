import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// A made-up thing on a screen. It keeps a list of what the walk asked of it, so a test can say what was never asked.
final class FakeThing: ScreenNode {
    var role: String
    var subrole = "", title = "", label = "", placeholder = "", help = "", identifier = ""
    var frame: CGRect?
    var text: String
    var kids: [FakeThing] = []
    var asked: [String] = []
    var pid: pid_t = 1

    init(_ role: String, _ title: String = "", label: String = "", frame: CGRect?, text: String = "") {
        self.role = role
        self.title = title
        self.label = label
        self.frame = frame
        self.text = text
    }

    var value: String? {
        asked.append("value")
        return text.isEmpty ? nil : text
    }
    var children: [FakeThing] { kids }
    var parent: FakeThing? { nil }

    func facts() -> NodeFacts<FakeThing>? {
        asked.append("facts")
        return NodeFacts(role: role, subrole: subrole, title: title, label: label, placeholder: placeholder, help: help,
                         identifier: identifier, frame: frame, enabled: true, pid: pid, children: kids)
    }

    func says(atMost characters: Int) -> String {
        asked.append("says \(characters)")
        return String(text.prefix(characters))
    }

    func isSameElement(as other: FakeThing) -> Bool { self === other }
}

func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

/// A window (the first of the screen's windows) holding `kids`.
func window(_ title: String, _ kids: [FakeThing]) -> FakeThing {
    let w = FakeThing("AXWindow", title, frame: ScreenWalkTests.display)
    w.kids = kids
    return w
}

@Suite struct ScreenWalkTests {
    static let mapping = Mapping(shotW: 1600, shotH: 1000, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1600, heightPt: 1000, scale: 1))
    static let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    static let mail = ScreenWindow(pid: 1, layer: 0, frame: display)

    static func read(_ roots: [ScreenRoot<FakeThing>], windows: [ScreenWindow] = [mail], limit: Int = 300,
                     deadline: Date = .distantFuture) -> ScreenWalk.Found<FakeThing> {
        ScreenWalk.read(roots, app: "Mail", view: ScreenView(mapping: mapping, windows: windows, covering: true), limit: limit, deadline: deadline)
    }

    @Test func twoDraftsWithTheSameTitleHaveDifferentGroups() throws {
        let buttons = ["One", "Two"].map { FakeThing("AXButton", $0, frame: rect(100, 500, 80, 30)) }
        let found = Self.read(buttons.map { ScreenRoot(node: window("Draft", [$0]), own: 0) })
        let groups = found.elements.filter { $0.info.role == "AXButton" }.compactMap { $0.info.windowGroup }
        #expect(Set(groups).count == 2)
    }

    static func titles(_ found: ScreenWalk.Found<FakeThing>) -> [String] {
        found.elements.map { $0.info.title ?? "" }
    }

    /// Mail in front on the left, with Send low down; Notes behind it on the right, with Add up at the top. Listed in that order.
    static func sideBySide() -> [ElementEntry<FakeThing>] {
        let send = FakeThing("AXButton", "Send", frame: rect(100, 500, 80, 30))
        let add = FakeThing("AXButton", "Add", frame: rect(900, 10, 80, 30))
        add.pid = 2
        let mailWindow = ScreenWindow(pid: 1, layer: 0, frame: rect(0, 0, 800, 1000))
        let notesWindow = ScreenWindow(pid: 2, layer: 0, frame: rect(800, 0, 800, 1000))
        let windows = [mailWindow, notesWindow]
        let view = ScreenView(mapping: mapping, windows: windows, covering: true)
        let mail = ScreenWalk.read([ScreenRoot(node: window("Mail", [send]), own: 0)], app: "Mail", view: view, limit: 600, deadline: .distantFuture)
        let notes = FakeThing("AXWindow", "Notes", frame: rect(800, 0, 800, 1000))
        notes.kids = [add]
        notes.pid = 2
        let behind = ScreenWalk.read([ScreenRoot(node: notes, own: 1)], app: "Notes", view: view, limit: 200, deadline: .distantFuture)
        return (mail.elements + behind.elements).map { item in
            ElementEntry(info: item.info, actionable: ElementReader.actionable.contains(item.info.role), snapshot: item.snapshot, ref: item.node)
        }
    }

    @Test func aCoveredButtonIsLeftOutAndOneThatPeeksOutIsListed() {
        let covered = FakeThing("AXButton", "Covered", frame: rect(100, 100, 80, 30))
        let peeks = FakeThing("AXButton", "Peeks", frame: rect(380, 100, 80, 30))
        let main = window("Mail", [covered, peeks])
        let front = ScreenWindow(pid: 2, layer: 0, frame: rect(0, 0, 400, 400))
        let found = Self.read([ScreenRoot(node: main, own: 1)], windows: [front, Self.mail])
        #expect(Self.titles(found) == ["Mail", "Peeks"])
    }

    @Test func aWindowBehindDoesNotHideWhatIsInFrontOfIt() {
        let button = FakeThing("AXButton", "Send", frame: rect(100, 100, 80, 30))
        let found = Self.read([ScreenRoot(node: window("Mail", [button]), own: 0)],
                              windows: [Self.mail, ScreenWindow(pid: 2, layer: 0, frame: Self.display)])
        #expect(Self.titles(found) == ["Mail", "Send"])
    }

    /// It may have no name at all until it is asked.
    @Test func aWindowThatSaysNothingIsStillInFrontOfYou() {
        let front = ScreenWindow(pid: 2, layer: 0, frame: rect(0, 0, 1600, 900))
        let secret = ScreenWindow(pid: 3, layer: 0, frame: rect(0, 0, 10, 10), shared: false)
        let view = ScreenView(mapping: Self.mapping, windows: [secret, front, Self.mail], covering: true)
        #expect([0, 1, 2, 9].map(view.shows) == [false, true, false, false])
    }

    /// A program that is made like a web page has an empty one, or none, until it is asked for its names.
    @Test func aPageCountsOnceItSaysWhatIsInIt() {
        let page = FakeThing("AXWebArea", frame: rect(0, 0, 800, 600))
        let chat = window("Chat", [page])
        #expect(!Self.read([ScreenRoot(node: window("Mail", []), own: 0)]).hasPage)
        #expect(!Self.read([ScreenRoot(node: chat, own: 0)]).hasPage)
        page.kids = [FakeThing("AXButton", "Send", frame: rect(100, 100, 80, 30))]
        let found = Self.read([ScreenRoot(node: chat, own: 0)])
        #expect(found.hasPage && Self.titles(found) == ["Chat", "Send"])
    }

    @Test func aRowScrolledOutOfAListIsLeftOutAndItsSubtreeIsNotAsked() {
        let scroll = FakeThing("AXScrollArea", frame: rect(0, 0, 400, 300))
        let shown = FakeThing("AXRow", "Row 2", frame: rect(0, 100, 300, 30))
        let scrolledAway = FakeThing("AXRow", "Row 40", frame: rect(0, 400, 300, 30))
        let inside = FakeThing("AXButton", "Inside", frame: rect(10, 405, 50, 20))
        scrolledAway.kids = [inside]
        scroll.kids = [shown, scrolledAway]
        let found = Self.read([ScreenRoot(node: window("Mail", [scroll]), own: 0)])
        #expect(Self.titles(found) == ["Mail", "Row 2"])
        #expect(inside.asked.isEmpty)
    }

    @Test func aPasswordFieldAndWhatIsUnderItAreLeftOutAndItsValueIsNeverAsked() {
        let password = FakeThing("AXTextField", "Password", frame: rect(100, 100, 300, 30), text: "hunter2")
        password.subrole = "AXSecureTextField"
        let under = FakeThing("AXStaticText", "Hint", frame: rect(100, 140, 300, 20), text: "hunter2")
        password.kids = [under]
        let found = Self.read([ScreenRoot(node: window("Login", [password]), own: 0)])
        #expect(Self.titles(found) == ["Login"])
        #expect(!password.asked.contains { $0 == "value" || $0.hasPrefix("says") })
        #expect(under.asked.isEmpty)
    }

    @Test func aHiddenWindowsThingsAreLeftOutAndNeverAsked() {
        let button = FakeThing("AXButton", "Secret plan", frame: rect(100, 100, 80, 30))
        let hidden = window("Notes", [button])
        let found = Self.read([ScreenRoot(node: hidden, own: 0)], windows: [ScreenWindow(pid: 1, layer: 0, frame: Self.display, shared: false)])
        #expect(found.elements.isEmpty)
        #expect(hidden.asked.isEmpty && button.asked.isEmpty)
    }

    @Test func rootsAreWalkedInTheOrderGivenSoAnOpenMenuComesFirst() {
        let menu = FakeThing("AXMenu", "Format", frame: rect(1000, 30, 200, 300))
        menu.kids = [FakeThing("AXMenuItem", "Bold", frame: rect(1000, 40, 200, 20))]
        let windows = [ScreenWindow(pid: 1, layer: 101, frame: rect(1000, 30, 200, 300)), Self.mail]
        let found = Self.read([ScreenRoot(node: menu, own: 0), ScreenRoot(node: window("Mail", [FakeThing("AXButton", "Send", frame: rect(10, 10, 50, 20))]), own: 1)],
                              windows: windows)
        #expect(Self.titles(found) == ["Format", "Bold", "Mail", "Send"])
    }

    @Test func eachElementSaysWhatItsAppIsAndWhatItIsInside() {
        let send = FakeThing("AXButton", "Send", frame: rect(10, 10, 50, 20))
        let compose = FakeThing("AXGroup", label: "Compose", frame: rect(0, 0, 800, 600))
        compose.kids = [send]
        let archive = FakeThing("AXButton", "Archive", frame: rect(900, 10, 50, 20))
        let found = Self.read([ScreenRoot(node: window("Inbox", [compose, archive]), own: 0)])
        let infos = found.elements.map(\.1)
        #expect(infos.first { $0.title == "Send" }?.inside == "Compose")
        #expect(infos.first { $0.title == "Archive" }?.inside == "Inbox")
        #expect(infos.first { $0.label == "Compose" }?.inside == "Inbox")
        #expect(found.elements.allSatisfy { $0.1.app == "Mail" })
    }

    @Test func aNamedToolbarIsListedWithItsRoleAndAnUnnamedOneIsNot() {
        let named = FakeThing("AXToolbar", "Main", frame: rect(0, 0, 1600, 50))
        let unnamed = FakeThing("AXToolbar", frame: rect(0, 60, 1600, 50))
        let found = Self.read([ScreenRoot(node: window("Mail", [named, unnamed]), own: 0)])
        #expect(found.elements.contains { $0.1.role == "AXToolbar" && $0.1.title == "Main" })
        #expect(found.elements.filter { $0.1.role == "AXToolbar" }.count == 1)
    }

    @Test func aLimitOrATimeLimitCutsAndSaysSo() {
        let buttons = (1...3).map { FakeThing("AXButton", "Button \($0)", frame: rect(CGFloat($0) * 100, 100, 80, 30)) }
        let root = [ScreenRoot(node: window("Mail", buttons), own: 0)]
        let two = Self.read(root, limit: 2)
        #expect(two.elements.count == 2 && two.truncated)
        let none = Self.read(root, deadline: .distantPast)
        #expect(none.elements.isEmpty && none.truncated)
        let all = Self.read(root)
        #expect(all.elements.count == 4 && !all.truncated)
    }

    @Test func aNodeWithoutAFrameDoesNotLoseItsChildren() {
        let button = FakeThing("AXButton", "OK", frame: rect(100, 100, 80, 30))
        let group = FakeThing("AXGroup", label: "Actions", frame: nil)
        group.kids = [button]
        let found = Self.read([ScreenRoot(node: window("Mail", [group]), own: 0)])
        #expect(found.elements.contains { $0.1.title == "OK" && $0.1.inside == "Actions" })
    }

    @Test func aTextAreaSaysFourThousandCharactersAndAFieldSaysAHundredAndTwenty() {
        let area = FakeThing("AXTextArea", label: "Body", frame: rect(0, 0, 800, 600), text: String(repeating: "a", count: 5000))
        let field = FakeThing("AXTextField", "Name", frame: rect(0, 700, 300, 30), text: String(repeating: "b", count: 500))
        let found = Self.read([ScreenRoot(node: window("Mail", [area, field]), own: 0)])
        #expect(found.elements.first { $0.1.role == "AXTextArea" }?.1.value?.count == 4000)
        #expect(found.elements.first { $0.1.title == "Name" }?.1.value?.count == 120)
        #expect(area.asked.contains("says 4000") && field.asked.contains("says 120"))
    }

    @Test func twoProgramsSideBySideKeepTheFrontOneFirstInTheNumbers() {
        let (numbered, _) = ElementOrdering.numbered(Self.sideBySide())
        #expect(numbered.map(\.info.title) == ["Send", "Mail", "Add", "Notes"])
        #expect(numbered.map(\.info.app) == ["Mail", "Mail", "Notes", "Notes"])
        #expect(numbered.map(\.info.n) == [1, 2, 3, 4])
    }

    @Test func aListNumberFindsItsThingAgain() {
        var store = ElementTableStore<FakeThing>()
        let (numbered, _) = ElementOrdering.numbered(Self.sideBySide())
        let id = store.add(numbered)
        #expect(store.lookup(table: id, n: 3)?.ref.title == "Add")
        #expect(store.lookup(table: id, n: 9) == nil)
    }

    @Test func theSnapshotFromTheWalkIsTheOneReadAlone() {
        let send = FakeThing("AXButton", "Send", frame: rect(100, 100, 80, 30))
        let found = Self.read([ScreenRoot(node: window("Mail", [send]), own: 0)])
        let walked = found.elements.first { $0.info.title == "Send" }?.snapshot
        let alone = send.facts().flatMap { ElementSnapshot(facts: $0) }
        #expect(walked != nil && walked == alone)
    }
}
