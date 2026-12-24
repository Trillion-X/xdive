import AppKit
import CoreGraphics
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveClient

/// Holds Reduce Motion still while a test runs, whatever this Mac is set to.
struct HeldMotion: SuiteTrait, TestTrait, TestScoping {
    let isReduced: Bool
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing run: @Sendable () async throws -> Void) async throws {
        try await Theme.Motion.$reduceInTest.withValue(isReduced) { try await run() }
    }
}

extension Trait where Self == HeldMotion {
    static func motion(reduced: Bool) -> Self { HeldMotion(isReduced: reduced) }
}

/// A made-up day: work starts, windows move, somebody needs you, a helper comes and goes. Time only passes when a test says so.
@MainActor
@Suite(.motion(reduced: false)) struct LiveCursorsTests {
    static let screen = CursorDesk.Screen(bounds: CGRect(x: 0, y: 0, width: 1600, height: 1000), free: CGRect(x: 0, y: 25, width: 1600, height: 975))
    static let look = MacLook.current.rows(CursorLook.self)

    final class Day {
        let cursors: LiveCursors
        let store: UserDefaults
        var now = 1000.0
        var pointer = CGPoint(x: 20, y: 980)
        var pressed = false
        private let suite = "ai.xdive.test.live-cursors.\(UUID().uuidString)"

        @MainActor init(_ names: [String] = ["Ada", "Neon"]) throws {
            store = try #require(UserDefaults(suiteName: suite))
            cursors = LiveCursors(visibility: AgentCursorVisibilityStore(defaults: store), look: LiveCursorsTests.look, see: nil)
            cursors.know(names.map(Day.somebody), connected: [])
            open(Day.frame)
        }
        static let frame = CGRect(x: 100, y: 100, width: 900, height: 700)
        deinit { store.removePersistentDomain(forName: suite) }

        static func somebody(_ name: String) -> ActorSeen {
            ActorSeen(id: "present:\(name)", name: name, voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true, lifecycle: "active", sessionId: "chat-\(name)")
        }
        static func row(_ name: String, _ say: String = "Editing code", state: String = "working", kind: String = "code", same: String? = nil, parent: String? = nil, step: Double = 0) -> AIAtWork {
            AIAtWork(id: "chat-\(name)", parent: parent, state: state, kind: kind, say: say, since_ms: Date().timeIntervalSince1970 * 1000 + step, same: same, windows: ["Chat"])
        }
        /// The chat's window is there now, and `controls` is what a click can press.
        @MainActor func open(_ frame: CGRect, controls: [CGRect] = []) { cursors.saw(Day.desk(frame, controls), now: now) }
        static func desk(_ frame: CGRect, _ controls: [CGRect]) -> CursorDesk {
            CursorDesk(screens: [LiveCursorsTests.screen], windows: [.init(id: 1, pid: 10, owner: "Chat (Nightly)", frame: frame)], controls: controls)
        }
        /// Lets time pass, a frame at a time.
        @MainActor func pass(_ seconds: Double) {
            let end = now + seconds
            while now < end {
                now = min(end, now + 1.0 / 60)
                cursors.step(pointer: pointer, pressed: pressed, now: now)
            }
        }
        @MainActor func hear(_ rows: AIAtWork...) { cursors.hear(rows, now: now) }
        @MainActor subscript(_ name: String) -> LiveCursor? { cursors.shown.first { $0.id == "chat-\(name)" } }
    }

    @Test func aCursorFollowsRealWorkAndNothingElse() throws {
        let day = try Day()
        day.pass(1)
        #expect(day.cursors.shown.isEmpty, "nobody works, so nobody has a cursor")
        day.hear(Day.row("Ada"))
        #expect(day["Ada"]?.here == false, "it is drawn once before it is here, so you see it come")
        day.pass(0.3)
        let ada = try #require(day["Ada"])
        #expect(ada.here && ada.open && ada.word == "Editing code" && ada.name == "Ada")
        #expect(ada.place.tip == CGPoint(x: 1008, y: 188), "beside its own window")
        day.pass(3)
        #expect(!ada.open, "the word closes, the face stays")
        day.hear()
        day.pass(1)
        #expect(day.cursors.shown.isEmpty)
    }

    @Test func aNewWordOpensTheCardButNeverFasterThanYouCanRead() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        let steps = ada.steps
        day.hear(Day.row("Ada", "Running tests", step: 1))
        #expect(ada.word == "Running tests" && ada.open && ada.steps == steps + 1)
        day.pass(0.3)
        day.hear(Day.row("Ada", "Reading", step: 2))
        #expect(ada.word == "Running tests")
        day.pass(1.2)
        #expect(ada.word == "Reading")
        // The same step told again is no new step.
        let same = Day.row("Ada", "Reading", step: 3)
        day.hear(same)
        let counted = ada.steps
        day.hear(same)
        #expect(ada.steps == counted)
    }

    @Test func itGoesWithItsWindowAndLeavesWithIt() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(1)
        let ada = try #require(day["Ada"])
        day.open(CGRect(x: 300, y: 150, width: 900, height: 700))
        day.pass(1.0 / 60)
        #expect(ada.place.tip.x > 1008 && ada.place.tip.x < 1208, "pulled along, not thrown")
        day.pass(1)
        #expect(ada.place.tip == CGPoint(x: 1208, y: 238))
        day.cursors.saw(CursorDesk(screens: [Self.screen], windows: []), now: day.now)
        day.pass(1)
        #expect(day.cursors.shown.isEmpty, "its window is out of sight, so it has no true place")
    }

    @Test func aFilmIsLeftAloneUnlessTheAIsLiveThere() {
        let film = CursorPlaces.Window(id: 2, pid: 20, owner: "Films", frame: Self.screen.bounds)
        let chat = CursorPlaces.Window(id: 1, pid: 10, owner: "Chat", frame: Self.screen.bounds)
        let home = [CursorPlaces.Home(pid: 10)]
        #expect(CursorDesk(screens: [Self.screen], windows: [film, chat], filled: [Self.screen.bounds]).free(for: home).isEmpty)
        #expect(CursorDesk(screens: [Self.screen], windows: [chat], filled: [Self.screen.bounds]).free(for: home) == [Self.screen.free])
        #expect(CursorDesk(screens: [Self.screen], windows: [film, chat]).free(for: home) == [Self.screen.free])
    }

    @Test func whoNeedsYouComesOnceThenWaitsAndTheDoneOneSaysSoAndGoes() throws {
        let day = try Day()
        day.pointer = CGPoint(x: 500, y: 500)
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(1)
        day.hear(Day.row("Ada", "Needs you", state: "needs-you", kind: "ask", step: 1), Day.row("Neon"))
        day.pass(2)
        let ada = try #require(day["Ada"])
        #expect(ada.place.tip == CGPoint(x: 556, y: 528) && ada.open && ada.status == .needsYou)
        #expect(ada.awake)
        day.pass(6)
        #expect(ada.place.tip.x == 1008 && ada.open, "back at its window, still saying so")
        #expect(!ada.awake, "its face rests, however long you let it wait")
        day.hear(Day.row("Ada", "Done", state: "finished", step: 2), Day.row("Neon"))
        #expect(ada.nods == 1)
        day.pass(1.5)
        #expect(ada.open && ada.word == "Done" && ada.here)
        day.pass(2)
        #expect(day["Ada"] == nil && day["Neon"] != nil)
    }

    @Test func aHelperComesOutOfItsAIAndGoesBackIn() throws {
        let day = try Day(["Ada", "Neon"])
        day.hear(Day.row("Ada"))
        day.pass(1)
        let home = try #require(day["Ada"]).place.tip
        day.hear(Day.row("Ada"), Day.row("Neon", "Reading", parent: "chat-Ada"))
        let helper = try #require(day["Neon"])
        #expect(helper.place.tip == home)
        day.pass(1.5)
        #expect(helper.place.tip == CGPoint(x: 1008, y: 238))
        day.hear(Day.row("Ada"), Day.row("Neon", "Done", state: "finished", parent: "chat-Ada", step: 1))
        day.pass(2.6)
        #expect(helper.here && helper.place.tip != CGPoint(x: 1008, y: 238), "on its way home")
        day.pass(1.5)
        #expect(day["Neon"] == nil)
    }

    @Test func twoOnOneFileSaySo() throws {
        let day = try Day()
        day.hear(Day.row("Ada", same: "x"), Day.row("Neon", same: "x"))
        day.pass(5)
        #expect(day["Ada"]?.lines == ["Same file as Neon"] && day["Ada"]?.open == true)
        #expect(day["Neon"]?.lines == ["Same file as Ada"])
        #expect(day["Ada"]?.colour != day["Neon"]?.colour)
    }

    @Test func aRealClickBringsTheCursorThere() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(1)
        // The click is known at once, who made it a moment later.
        day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
        day.pass(0.5)
        day.hear(Day.row("Ada"), Day.row("Neon", "Using the screen", kind: "screen", step: 1))
        day.pass(1.5)
        #expect(day["Neon"]?.place.tip == CGPoint(x: 400, y: 300) && day["Neon"]?.clicks == 1)
        #expect(day["Ada"]?.place.tip.x == 1008 && day["Ada"]?.clicks == 0)
        day.pass(9)
        #expect(day["Neon"]?.place.tip.x == 1008, "and home again")
        // A click nobody claims moves nobody.
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.cursors.act(at: CGPoint(x: 700, y: 700), now: day.now)
        day.pass(4)
        #expect(day.cursors.shown.allSatisfy { $0.place.tip.x == 1008 })
    }

    @Test func theSameSpotClickedTwiceIsPressedTwice() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(1)
        for clicks in 1 ... 2 {
            day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
            day.pass(1.5)
            #expect(day["Ada"]?.place.tip == CGPoint(x: 400, y: 300) && day["Ada"]?.clicks == clicks)
        }
    }

    /// With Reduce Motion nothing flies: everybody is at their place in the next frame, and a click still counts.
    @Test(.motion(reduced: true)) func withReduceMotionEverybodyIsThereAtOnce() throws {
        let day = try Day()
        let frame = 1.0 / 60
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(0.3)
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"), Day.row("Neon", "Reading", parent: "chat-Ada"))
        day.pass(frame)
        let ada = try #require(day["Ada"]), helper = try #require(day["Neon"])
        #expect(ada.place.tip == CGPoint(x: 1008, y: 188) && helper.place.tip == CGPoint(x: 1008, y: 238))
        day.open(CGRect(x: 300, y: 150, width: 900, height: 700))
        day.pass(frame)
        #expect(ada.place.tip == CGPoint(x: 1208, y: 238), "with its window")
        day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
        day.pass(frame)
        #expect(ada.place.tip == CGPoint(x: 400, y: 300) && ada.clicks == 1)
        var sam = SharedCursor(id: "hand", name: "Sam", whose: "sam", isPerson: true, tip: CGPoint(x: 500, y: 8))
        day.cursors.show(sam, now: day.now)
        day.pass(0.3)
        sam.tip = CGPoint(x: 900, y: 400)
        day.cursors.show(sam, now: day.now)
        day.pass(frame)
        #expect(day.cursors.shown.first { $0.whose == "sam" }?.place.tip == sam.tip, "where their hand is")
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"), Day.row("Neon", "Done", state: "finished", parent: "chat-Ada", step: 1))
        day.pass(4)
        #expect(day["Neon"] == nil && day["Ada"] != nil)
    }

    @Test func itTakesYourClickOnlyAfterYouRestOnIt() async throws {
        let day = try Day()
        day.cursors.ask = { id in ["Fix the search", "\(id) · 2 min"] }
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        #expect(!ada.open && day.cursors.takesClicks == nil)
        // Passing over it: the click belongs to the window underneath.
        day.pointer = CGPoint(x: ada.place.tip.x + 5, y: ada.place.tip.y + 8)
        day.pass(0.1)
        #expect(day.cursors.takesClicks == nil)
        day.pass(0.2)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true && ada.open)
        for _ in 0 ..< 50 where ada.lines.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ada.lines == ["Fix the search", "chat-Ada · 2 min"])
        // It holds still while you are on it, and forgets the lines when you leave.
        day.open(CGRect(x: 300, y: 150, width: 900, height: 700))
        day.pass(0.5)
        #expect(ada.place.tip.x == 1008)
        day.pointer = CGPoint(x: 20, y: 980)
        day.pass(4)
        #expect(day.cursors.takesClicks == nil && ada.lines.isEmpty && !ada.open && ada.place.tip.x == 1208)
    }

    static let button = CGRect(x: 1000, y: 180, width: 90, height: 32)

    @Test func aButtonUnderACursorGetsYourClick() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        #expect(ada.touchFrame(Self.look).intersects(Self.button))
        // Your pointer comes to the button: Ada makes room, and at no moment is the click hers.
        day.pointer = CGPoint(x: 1020, y: 200)
        day.pass(0.05)
        day.open(Day.frame, controls: [Self.button])
        for _ in 0 ..< 90 {
            day.pass(1.0 / 60)
            #expect(day.cursors.takesClicks == nil && !ada.open)
        }
        let there = ada.place.tip
        #expect(ada.here && there.x == 1008 && !ada.touchFrame(Self.look).intersects(Self.button))
        // Where she can go nowhere she stays. Through her arrow the click goes to the app.
        day.open(Day.frame, controls: [Self.screen.bounds])
        day.pointer = CGPoint(x: there.x + 5, y: there.y + 8)
        day.pass(1)
        #expect(ada.here && ada.place.tip == there && day.cursors.takesClicks == nil && !ada.open)
        // Her card opens first, so you see that the click will be hers.
        day.pointer = CGPoint(x: there.x + 35, y: there.y + 31)
        day.pass(0.1)
        #expect(day.cursors.takesClicks == nil)
        day.pass(0.2)
        #expect(ada.open && day.cursors.takesClicks?.contains(day.pointer) == true)
    }

    @Test func oneThatComesToYouWaitsUntilYouMove() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(5)
        // Your pointer stands still, and the card lands right under it: your next click is still for what you were at.
        day.pointer = CGPoint(x: 435, y: 331)
        day.pass(1)
        day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
        day.pass(3)
        let ada = try #require(day["Ada"])
        #expect(ada.place.tip == CGPoint(x: 400, y: 300) && ada.cardFrame(Self.look).contains(day.pointer))
        #expect(day.cursors.takesClicks == nil)
        day.pointer.x += 1
        day.pass(0.3)
        #expect(day.cursors.takesClicks != nil, "now you mean her")
    }

    @Test func whatYouDragOverACursorIsForTheAppUnderIt() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        let onHer = CGPoint(x: ada.place.tip.x + 5, y: ada.place.tip.y + 8)
        (day.pointer, day.pressed) = (onHer, true)
        day.pass(1)
        #expect(day.cursors.takesClicks == nil && !ada.open)
        day.pressed = false
        day.pass(0.5)
        day.pointer.x += 1
        day.pass(0.5)
        #expect(day.cursors.takesClicks == nil && !ada.open, "you clicked through her, so the second click of two is not hers either")
        day.pointer = CGPoint(x: 20, y: 980)
        day.pass(0.1)
        day.pointer = onHer
        day.pass(0.3)
        #expect(day.cursors.takesClicks != nil)
        day.pressed = true
        day.pass(0.3)
        #expect(day.cursors.takesClicks != nil, "this press is for her")
    }

    /// With the clock and the queue it has in the app.
    @Test func itAsksWhatIsThereBeforeItTakesAClick() async throws {
        for hasButton in [false, true] {
            let cursors = LiveCursors(visibility: AgentCursorVisibilityStore(defaults: try Day().store), look: Self.look) { _, points in
                Day.desk(Day.frame, hasButton && points.contains(where: Self.button.contains) ? [Self.button] : [])
            }
            cursors.know([Day.somebody("Ada")], connected: [])
            cursors.hear([Day.row("Ada")])
            var pointer = CGPoint(x: 20, y: 980)
            func pass(atMost seconds: Double, until isDone: () -> Bool) async throws {
                let end = BuddyModel.now + seconds
                while !isDone(), BuddyModel.now < end {
                    cursors.step(pointer: pointer)
                    try await Task.sleep(for: .milliseconds(4))
                }
            }
            try await pass(atMost: 20) { cursors.shown.first?.here == true }
            let ada = try #require(cursors.shown.first)
            #expect(ada.place.tip == CGPoint(x: 1008, y: 188))
            pointer = CGPoint(x: 1012, y: 194)
            var wasHers = false
            try await pass(atMost: hasButton ? 1 : 20) {
                wasHers = wasHers || cursors.takesClicks != nil
                return !hasButton && wasHers
            }
            #expect(wasHers != hasButton)
            #expect((ada.place.tip == CGPoint(x: 1008, y: 188)) != hasButton)
        }
    }

    @Test func aHiddenAIHasNoCursorAndTheOthersKeepTheirs() async throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(1)
        day.cursors.visibility.setCursorVisible(false, for: "present:Ada")
        try await Task.sleep(for: .milliseconds(30))
        day.pass(1)
        #expect(day["Ada"] == nil && day["Neon"] != nil)
        #expect(AgentCursorVisibilityStore(defaults: day.store).isActorHidden("present:Ada"), "and it stays hidden after a restart")
        day.cursors.visibility.setShowAllCursors(false)
        try await Task.sleep(for: .milliseconds(30))
        day.pass(1)
        #expect(day.cursors.shown.isEmpty)
    }

    @Test func onlyFiveStandAndTheRestAreANumber() throws {
        let names = (0 ..< 9).map { "AI\($0)" }
        let day = try Day(names)
        day.cursors.hear(names.map { Day.row($0) }, now: day.now)
        day.pass(1)
        #expect(day.cursors.shown.count == 5 && day.cursors.more?.count == 4)
        #expect(Set(day.cursors.shown.map(\.colour)).count == 5, "everybody has another colour")
    }

    @Test func whatACursorPointsAtCanBeClicked() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(1)
        day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
        day.pass(1.5)
        day.pointer = CGPoint(x: 404, y: 306)
        day.pass(0.5)
        #expect(day.cursors.takesClicks == nil, "that click is for the button it shows you")
        day.pointer = CGPoint(x: 435, y: 331)
        day.pass(0.5)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true && day.cursors.takesClicks?.contains(CGPoint(x: 404, y: 306)) == false)
    }

    @Test func aFriendsPointerIsWhereTheirHandIsAndNeverGoesBackOut() throws {
        let day = try Day()
        var out: [SharedCursor] = []
        day.cursors.share = { out.append($0) }
        day.hear(Day.row("Ada"))
        var sam = SharedCursor(id: "hand", name: "Sam", whose: "sam", isPerson: true, colour: "#12a150", tip: CGPoint(x: 500, y: 8))
        day.cursors.show(sam, now: day.now)
        day.pass(0.5)
        let friend = try #require(day.cursors.shown.first { $0.whose == "sam" })
        #expect(friend.place.tip == sam.tip && friend.here, "exactly there, on the menu bar too")
        #expect(friend.name == "Sam" && friend.open && friend.word.isEmpty && friend.isPerson)
        #expect(MacLook.current.cursorHexes[friend.colour] == "#12A150", "the colour they have at home")
        sam.tip = CGPoint(x: 900, y: 400)
        day.cursors.show(sam, now: day.now)
        day.pass(0.05)
        #expect(friend.place.tip.x > 500 && friend.place.tip.x < 900)
        day.pass(0.3)
        #expect(friend.place.tip == sam.tip, "close behind")
        #expect(day["Ada"]?.place.tip == CGPoint(x: 1008, y: 188), "nobody makes room for a hand")
        day.pointer = CGPoint(x: 935, y: 431)
        day.pass(0.5)
        #expect(day.cursors.takesClicks == nil, "your click goes through it")
        sam.gone = true
        day.cursors.show(sam, now: day.now)
        day.pass(1)
        #expect(day.cursors.shown.map(\.whose) == [nil])
        #expect(!out.isEmpty && out.allSatisfy { $0.id == "chat-Ada" && $0.whose == nil })
    }

    @Test func aFriendCannotMoveYourAI() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.cursors.show(SharedCursor(id: "chat-Ada", name: "Ada", whose: "sam", tip: CGPoint(x: 50, y: 60), state: .working, say: "Pointing"), now: day.now)
        day.cursors.show(SharedCursor(id: "nobody's", name: "Ada", tip: CGPoint(x: 50, y: 60)), now: day.now)
        day.pass(1)
        #expect(day["Ada"]?.place.tip == CGPoint(x: 1008, y: 188) && day.cursors.shown.count == 2)
        #expect(day.cursors.shown.first { $0.whose == "sam" }?.place.tip == CGPoint(x: 50, y: 60))
        #expect(Set(day.cursors.shown.map(\.colour)).count == 2)
        day.cursors.forget("kim")
        day.pass(1)
        #expect(day.cursors.shown.count == 2)
        day.cursors.forget("sam")
        day.pass(1)
        #expect(day.cursors.shown.map(\.id) == ["chat-Ada"])
    }

    @Test func friendsAreToldOncePerChangeAndAlwaysTheLastPlace() throws {
        let day = try Day()
        var out: [SharedCursor] = []
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(1)
        day.cursors.share = { out.append($0) }
        day.pass(1.0 / 60)
        let ada = try #require(day["Ada"])
        #expect(out == [SharedCursor(id: "chat-Ada", name: "Ada", colour: MacLook.current.cursorHexes[ada.colour], tip: CGPoint(x: 1008, y: 188), state: .working, say: "Using the screen")])
        day.pass(1)
        #expect(out.count == 1, "nothing changed")
        day.cursors.act(at: CGPoint(x: 400, y: 300), now: day.now)
        day.pass(1.5)
        #expect(out.count > 20 && out.count <= 92 && out.last?.tip == CGPoint(x: 400, y: 300))
        day.hear()
        day.pass(1)
        #expect(out.last?.gone == true && out.filter(\.gone).count == 1)
        day.cursors.share = nil
        day.hear(Day.row("Ada"))
        let told = out.count
        day.pass(1)
        #expect(out.count == told)
    }

    @Test func friendsNeverLearnWhatYouWorkOnFromAName() {
        let name = { (id: String, name: String, provider: String?, title: String?) in
            ActiveActors.nameForFriends(ActorSeen(id: id, name: name, voice: nil, working_on: nil, speaking: false, provider: provider, sessionTitle: title))
        }
        #expect(name("present:Ada", "Ada", "claude", "Fix the sign-in page") == "Ada")
        #expect(name("session:1", "Fix the sign-in page", "claude", nil) == "Claude")
        #expect(name("mcp_rust_1", "Fix the sign-in page", "claude", "Fix the sign-in page") == "Claude")
        #expect(name("a", "Claude in secret-project", "claude", nil) == "Claude")
        #expect(name("a", "Claude Code · secret-project", "claude", nil) == "Claude Code")
        for subject in [" in Q4 Budget", " · Q4 Budget", " - Q4 Budget", ": Q4 Budget", " (Q4 Budget)", " and the Q4 Budget"] {
            #expect(name("a", "Neon" + subject, "claude", nil) == "Neon")
        }
        for title in ["Fix the sign-in page", "q4-budget-sheet", "", "Quarterlybudgetforthebigclient"] {
            #expect(name("a", title, "claude", nil) == "Claude")
        }
        #expect(name("mcp_rust_1", "mcp_rust_1", "mcp-stdio", nil) == "AI")
    }

    @Test func aFlightArrivesWhereItWasGoingEvenWhenThatMoved() {
        var glide = CursorGlideState(initialPoint: .zero)
        glide.glide(to: CGPoint(x: 800, y: 400), at: 0, reduceMotion: false)
        glide.advance(dt: 0.016, now: 0.2)
        #expect(glide.isMoving && glide.current != .zero)
        glide.follow(to: CGPoint(x: 900, y: 400), behind: 0.15, reduceMotion: false)
        glide.advance(dt: 0.016, now: 3)
        #expect(!glide.isMoving && glide.current == CGPoint(x: 900, y: 400))
        // Behind something that moves it is the same at any frame rate, and never swings past.
        var slow = glide, quick = glide
        slow.follow(to: CGPoint(x: 1000, y: 400), behind: 0.15, reduceMotion: false)
        quick.follow(to: CGPoint(x: 1000, y: 400), behind: 0.15, reduceMotion: false)
        for frame in 1 ... 24 {
            quick.advance(dt: 1.0 / 120, now: 3)
            if frame % 12 == 0 { slow.advance(dt: 0.1, now: 3) }
            #expect(quick.current.x <= 1000)
        }
        #expect(abs(slow.current.x - quick.current.x) < 0.001 && slow.current.x > 960)
        glide.glide(to: CGPoint(x: 10, y: 10), at: 4, reduceMotion: true)
        #expect(!glide.isMoving && glide.current == CGPoint(x: 10, y: 10))
    }

    @Test func theLinesSayWhichChatWhatExactlyAndForHowLong() {
        let now = Date(timeIntervalSince1970: 10_000)
        let lines = { (title: String?, what: String?, ago: Double) in
            AIAtWork.Detail(title: title, what: what, since_ms: (10_000 - ago) * 1000).lines(now: now)
        }
        #expect(lines("Fix the search", "PopoverView.swift", 125) == ["Fix the search", "PopoverView.swift · 2 min"])
        #expect(lines(nil, " ", 8) == ["8 s"])
        #expect(lines("", nil, 4000) == ["1 h 6 min"])
    }

    @Test func oneBrokenRowDoesNotCostTheOthers() {
        let rows = AIAtWork.rows(in: ["rows": [["id": "a", "state": "working", "kind": "code", "say": "Editing code", "since_ms": 5.0, "pid": 7], ["id": 3], "x"]])
        #expect(rows.map(\.id) == ["a"] && rows.first?.pid == 7 && rows.first?.isWorking == true)
        #expect(AIAtWork.rows(in: [:]).isEmpty)
    }

    /// Set XDIVE_CURSOR_PICTURES to a folder to look at them with the real faces.
    @Test func itDrawsInBothLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"]
        for scheme in [ColorScheme.light, .dark] {
            let day = try Day(["Ada", "Neon", "Kai"])
            day.hear(Day.row("Ada", same: "x"), Day.row("Neon", "Running tests", same: "x"), Day.row("Kai", "Needs you", state: "needs-you"))
            day.pass(1)
            let view = ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(day.cursors.shown) { cursor in
                    LiveCursorFigure(cursor: cursor, chosen: cursor.name == "Kai")
                        .offset(x: 20, y: 10 + CGFloat(day.cursors.shown.firstIndex { $0.id == cursor.id } ?? 0) * 76)
                }
            }
            .frame(width: 340, height: 250)
            .background(scheme == .dark ? Color(white: 0.09) : Color(white: 0.92))
            .environment(\.colorScheme, scheme)
            // Drawn in a window that is never shown: a cursor holds a piece of AppKit that takes your click.
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 250)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0 ..< 20 where day.cursors.shown.contains(where: { $0.cardSize == .zero }) {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(day.cursors.shown.allSatisfy { $0.cardSize.width > 60 }, "it knows how big its card is, so it knows what it may take a click on")
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            if let folder {
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cursors-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
    }
}
