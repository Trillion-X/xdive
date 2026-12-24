import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// Moves nothing real: it remembers what it was asked.
final class FakeMover: WindowMover, @unchecked Sendable {
    private let lock = NSLock()
    private var _moves: [(CGWindowID, CGRect)] = []
    var answers = true
    /// How often a window can't be found yet.
    var refuses = 0
    /// Places that are not on any screen any more.
    var gone: [CGRect] = []
    var opens = NewWindow.none
    var moves: [(CGWindowID, CGRect)] { lock.withLock { _moves } }

    func move(_ window: PlacedWindow, to frame: CGRect) async -> Bool {
        lock.withLock {
            _moves.append((window.windowID, frame))
            defer { refuses = max(0, refuses - 1) }
            return answers && refuses == 0 && !gone.contains(frame)
        }
    }
    private(set) var inFront: [CGWindowID] = []
    func bringForward(_ window: PlacedWindow) async { inFront.append(window.windowID) }
    func openWindow(pid: pid_t, places: any SurfacePlaces) async -> NewWindow { opens }
    private(set) var given: [CGWindowID] = []
    func giveKeys(to window: PlacedWindow) async { given.append(window.windowID) }
}

/// The windows are there once the app has started.
private final class Started: SurfacePlaces, @unchecked Sendable {
    var yes = false
    let brings: [PlacedWindow], screen: CGRect
    init(_ brings: [PlacedWindow], _ screen: CGRect) { (self.brings, self.screen) = (brings, screen) }
    func frame(displayID: CGDirectDisplayID) -> CGRect? { screen }
    func windows() -> [PlacedWindow] { yes ? brings : [] }
}

@MainActor
@Suite struct AIDesktopsTests {
    private let screen = CGRect(x: -1280, y: 0, width: 1280, height: 800)
    private let mail = PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "Inbox", frame: CGRect(x: 100, y: 80, width: 900, height: 600))

    private func make(available: Bool = true, anyScreen: CGRect? = nil) -> (AIDesktops, MockVirtualDisplayBackend, FakeMover) {
        let backend = MockVirtualDisplayBackend(available: available), mover = FakeMover()
        return (AIDesktops(backend: backend, places: FakePlaces(anyScreen: anyScreen ?? screen), mover: mover), backend, mover)
    }

    @Test func aNewDesktopStandsInTheListAtOnceAndIsThenLive() async {
        let (desktops, _, _) = make()
        let id = desktops.open(name: "Inbox", ownerID: "nova")
        #expect(desktops[id]?.state == .starting)
        #expect(await desktops.ready(id) == screen)
        #expect(desktops[id]?.state == .live && desktops[id]?.displayID == 9001)
        #expect(desktops.desktop(ownedBy: "nova")?.id == id)
    }

    /// With the same number again, macOS put a window that was the person's again back on the AI's next desktop.
    @Test func theNextDesktopOfAnAIIsANewScreenToMacOS() async {
        let (desktops, backend, _) = make()
        for _ in 0..<3 {
            let id = desktops.open(name: "Inbox", ownerID: "nova")
            _ = await desktops.ready(id)
            desktops.close(id)
        }
        #expect(Set(backend.createdSpecs.values.map(\.serialNumber)).count == 3)
    }

    @Test func itIsOnlyReadyOnceItStandsAsideFromThePersonsScreen() async {
        let (desktops, backend, _) = make()
        backend.ignores = 3
        let id = desktops.open(name: "Inbox")
        #expect(await desktops.ready(id) == screen && backend.ignores == 0)
    }

    @Test func anAppThatStartsGivesANewWindowAndKeepsWhatItBroughtBackForThePerson() async {
        func window(_ id: CGWindowID, x: CGFloat = 50) -> PlacedWindow {
            PlacedWindow(windowID: id, pid: 900, appName: "Text", title: "Untitled", frame: CGRect(x: x, y: 50, width: 500, height: 400))
        }
        for (broughtBack, opens, goes) in [([], .opened(window(9)), 9), ([window(5)], .opened(window(9)), 9), ([window(5)], .hasNoMore, 5), ([window(5)], .none, nil), ([], .none, nil)] as [([PlacedWindow], NewWindow, CGWindowID?)] {
            let mover = FakeMover(), started = Started(broughtBack, screen)
            mover.opens = opens
            let desktops = AIDesktops(backend: MockVirtualDisplayBackend(available: true), places: started, mover: mover)
            desktops.launch = { _ in started.yes = true; return (900, { true }) }
            let why = await desktops.open(app: URL(fileURLWithPath: "/nowhere/Text.app"), on: desktops.open(name: "Inbox"))
            #expect(why == (goes == nil ? "Text opened, but shows no window." : nil))
            #expect(mover.moves.map(\.0) == (goes.map { [$0] } ?? []))
        }
    }

    /// Seen with TextEdit: what it brings back can come after it was asked, and looks just as new.
    @Test func whenSeveralWindowsComeAtOnceTheAppIsAskedAgain() async {
        final class Mac: SurfacePlaces, @unchecked Sendable {
            var there: [CGWindowID] = [1], comes: [[CGWindowID]] = [[2, 3, 4], [5]]
            func frame(displayID: CGDirectDisplayID) -> CGRect? { nil }
            func windows() -> [PlacedWindow] { there.map { PlacedWindow(windowID: $0, pid: 900, appName: "Text", title: "", frame: .zero) } }
            func ask() -> Bool { if !comes.isEmpty { there += comes.removeFirst() }; return true }
        }
        let mac = Mac()
        guard case .opened(let new) = await AXWindowMover.theNewOne(of: 900, places: mac, wait: .zero, ask: mac.ask) else { Issue.record("none"); return }
        #expect(new.windowID == 5)
        #expect(await AXWindowMover.theNewOne(of: 900, places: mac, wait: .zero, ask: mac.ask) == .none)
        #expect(await AXWindowMover.theNewOne(of: 900, places: mac, wait: .zero, ask: { false }) == .hasNoMore)
    }

    @Test func aNewWindowThatStillSlidesIntoPlaceIsLookedAtAgain() async {
        let (desktops, _, mover) = make()
        mover.opens = .opened(PlacedWindow(windowID: 9, pid: 900, appName: "Text", title: "Untitled", frame: CGRect(x: 50, y: 50, width: 500, height: 400)))
        mover.refuses = 3
        desktops.launch = { _ in (900, { true }) }
        #expect(await desktops.open(app: URL(fileURLWithPath: "/nowhere/Text.app"), on: desktops.open(name: "Inbox")) == nil)
        #expect(mover.moves.count == 4)
    }

    @Test func thereIsNoMadeUpLimitAndTwoWithTheSameNameAreStillTwo() async {
        let (desktops, backend, _) = make()
        for _ in 0..<20 { #expect(await desktops.ready(desktops.open(name: "Same", ownerID: "nova")) != nil) }
        #expect(desktops.all.count == 20)
        #expect(Set(backend.createdSpecs.values.map(\.serialNumber)).count == 20)
    }

    @Test func aDesktopThatCannotBeMadeSaysSoInPlainWords() async {
        let (desktops, _, _) = make(available: false)
        let id = desktops.open(name: "Inbox")
        #expect(await desktops.ready(id) == nil)
        #expect(desktops[id]?.state == .failed("This computer can't make extra desktops right now."))
    }

    @Test func closingOneFreesItAndMacOSClosingItTakesItOffTheList() async throws {
        let (desktops, backend, _) = make()
        let one = desktops.open(name: "One"), two = desktops.open(name: "Two")
        _ = await desktops.ready(one)
        _ = await desktops.ready(two)
        desktops.close(one)
        #expect(backend.destroyedIDs.count == 1 && desktops.all.map(\.id) == [two])
        backend.simulateTermination(actorID: two)
        for _ in 0..<100 where !desktops.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(desktops.all.isEmpty)
    }

    @Test func closedWhileItStartsLeavesNothingBehind() async {
        let (desktops, backend, _) = make()
        let id = desktops.open(name: "Gone")
        let start = Task { await desktops.ready(id) }
        desktops.close(id)
        _ = await start.value
        #expect(desktops.all.isEmpty && backend.createdSpecs.count == backend.destroyedIDs.count)
    }

    @Test func aWindowGoesThereAndComesBackToItsOwnSpotEvenByWayOfAnotherDesktop() async {
        let (desktops, _, mover) = make()
        let one = desktops.open(name: "One"), two = desktops.open(name: "Two")
        #expect(await desktops.move(mail, to: one))
        #expect(mover.moves[0].1 == CGRect(x: -1090, y: 116, width: 900, height: 600), "in the middle, at its own size")
        var there = mail
        there = PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "Inbox", frame: mover.moves[0].1)
        #expect(await desktops.move(there, to: two))
        #expect(desktops[one]?.homes.isEmpty == true && desktops[two]?.homes[2] == mail.frame)
        #expect(await desktops.takeBack(there, from: two))
        #expect(mover.moves.last?.1 == mail.frame)
        #expect(desktops[two]?.homes.isEmpty == true)
    }

    @Test func whenAWindowLeavesThePersonsNextWordsNeverFollowItToTheAI() async {
        let other = PlacedWindow(windowID: 5, pid: mail.pid, appName: "Mail", title: "Draft", frame: CGRect(x: 40, y: 60, width: 500, height: 400))
        let notes = PlacedWindow(windowID: 6, pid: 300, appName: "Notes", title: "", frame: CGRect(x: 0, y: 40, width: 800, height: 700))
        let onADesktop = PlacedWindow(windowID: 7, pid: mail.pid, appName: "Mail", title: "", frame: CGRect(x: -1200, y: 60, width: 500, height: 400))
        for (listed, front, given, inFront) in [([mail, onADesktop, notes, other], mail.pid, [other.windowID], [CGWindowID]()),
                                                ([mail, onADesktop, notes], mail.pid, [], [notes.windowID]),
                                                ([mail, onADesktop, notes], notes.pid, [], [])] {
            let mover = FakeMover()
            let desktops = AIDesktops(backend: MockVirtualDisplayBackend(available: true), places: FakePlaces(anyScreen: screen, listed: listed), mover: mover)
            desktops.frontPID = { front }
            #expect(await desktops.move(mail, to: desktops.open(name: "Inbox", ownerID: "nova")))
            #expect(mover.given == given && mover.inFront == inFront)
        }
    }

    @Test func aWindowThatWouldNotMoveIsNotCountedAsMoved() async {
        let (desktops, _, mover) = make()
        mover.answers = false
        let id = desktops.open(name: "One")
        #expect(await desktops.move(mail, to: id) == false)
        #expect(desktops[id]?.homes.isEmpty == true)
    }

    @Test func aWindowWhoseOwnMonitorIsGoneComesBackToTheMainScreenInFront() async {
        let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let mover = FakeMover()
        let desktops = AIDesktops(backend: MockVirtualDisplayBackend(available: true), places: FakePlaces(anyScreen: main), mover: mover)
        let id = desktops.open(name: "One"), far = CGRect(x: 4000, y: 80, width: 900, height: 600)
        #expect(await desktops.move(mail, to: id, home: far))
        #expect(desktops[id]?.homes[2] == far, "where it stood before the drag, not where it was let go")
        mover.gone = [far]
        #expect(await desktops.takeBack(mail, from: id, inFront: true))
        #expect(mover.moves.last.map { main.contains($0.1) } == true && mover.inFront == [2])
    }

    @Test func anAIFindsItsDesktopByItsIdOrEitherOfItsNames() {
        let (desktops, _, _) = make()
        let id = desktops.open(name: "Inbox", ownerID: "present:7", ownerName: "Nova · trillion")
        for who in ["present:7", "Nova · trillion", "nova"] { #expect(desktops.desktop(ownedBy: who)?.id == id, "\(who)") }
        #expect(desktops.desktop(ownedBy: "Kai") == nil)
    }

    @Test func aChatThatStartsAgainKeepsItsDesktopUnlessTwoHaveItsName() {
        let (desktops, _, _) = make()
        let id = desktops.open(name: "Inbox", ownerID: "present:7", ownerName: "Nova")
        func nova(_ id: String) -> ActorSeen { ActorSeen(id: id, name: "Nova", voice: nil, working_on: nil, speaking: false) }
        desktops.follow([nova("present:8"), nova("present:9")])
        #expect(desktops[id]?.ownerID == "present:7", "nobody can tell which of the two it is")
        desktops.follow([nova("present:8")])
        #expect(desktops[id]?.ownerID == "present:8")
    }

    /// A chat has two connections and the room shows the newest. Its desktop has its face and its name, over either.
    @Test func aDesktopBelongsToTheChatAndIsCalledWhatTheChatIsCalled() {
        let (desktops, _, _) = make()
        func chat(_ id: String, _ title: String) -> ActorSeen {
            ActorSeen(id: id, name: title, voice: nil, working_on: nil, speaking: false, sessionTitle: title, sessionId: "chat-1")
        }
        desktops.follow([chat("mcp_2", "Fix the menu")])
        let id = desktops.open(name: nil, ownerID: "present:mcp_1", session: "chat-1")
        #expect(desktops[id]?.name == "Fix the menu" && desktops.desktop(ownedBy: "mcp_2")?.id == id)
        #expect(desktops.desktop(ownedBy: "present:mcp_3", session: "chat-1")?.id == id && desktops.desktop(ownedBy: "mcp_3", session: "chat-2") == nil)
        desktops.follow([chat("mcp_4", "Fix the whole menu")])
        #expect(desktops[id]?.name == "Fix the whole menu" && desktops[id]?.shownAs == "mcp_4")
        #expect(desktops[id]?.ownerID == "present:mcp_1", "the service knows it by the connection that asked")
        let named = desktops.open(name: "Inbox", ownerID: "present:mcp_4", session: "chat-1")
        #expect(desktops[named]?.name == "Inbox", "a name the person gave stays")
    }

    @Test func aBigWindowIsMadeToFitUnderTheMenuBar() {
        #expect(AIDesktops.fit(CGSize(width: 2560, height: 1400), in: screen) == CGRect(x: -1280, y: 32, width: 1280, height: 768))
    }

    /// Too many screens that come and go hold up the whole Mac (Dec 24 2026). When they are ready, `ai-desktops.json` says so and
    /// this test goes.
    @Test func noReleaseMakesAScreenBeforeDesktopsAreReady() {
        let mac = CoreGraphicsVirtualDisplayBackend()
        #expect(!AIDesktops.areOn && !mac.isAvailable)
        #expect(mac.createDisplay(actorID: "nova", spec: VirtualDisplaySpec(name: "x", width: 1280, height: 800, serialNumber: 1)) == nil)
    }

    @Test func theRightWindowIsKnownByItsPlaceAndThenItsTitle() {
        let listed: [(Int, CGRect?, String)] = [(1, mail.frame, "Drafts"), (2, mail.frame, "Inbox"), (3, screen, "Inbox"), (4, nil, "Inbox")]
        #expect(AXWindowMover.match(mail, in: listed) == 2)
        #expect(AXWindowMover.match(mail, in: [(1, mail.frame, "Renamed since")]) == 1)
        #expect(AXWindowMover.match(mail, in: [(1, mail.frame, "Inbox"), (2, mail.frame, "Inbox")]) == nil, "two the same: moving the wrong one is worse than moving none")
    }
}
