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
            cursors = LiveCursors(settings: CursorSettings(defaults: store), look: LiveCursorsTests.look, see: nil)
            cursors.untouched = { 0 }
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
        /// That AI really does something on the screen.
        @MainActor func act(_ name: String, _ x: CGFloat, _ y: CGFloat, _ what: String = "clicks") {
            let id = "chat-" + name
            _ = cursors.aim(id, at: CGPoint(x: x, y: y), touching: true, now: now)
            _ = cursors.receipt(id, move: what, refusal: nil, now: now)
        }
        /// Your pointer goes to the middle of its face and stays there until it takes your click.
        @MainActor func rest(on cursor: LiveCursor) {
            let card = cursor.cardFrame(LiveCursorsTests.look)
            pointer = CGPoint(x: card.minX + 15, y: card.minY + 15)
            pass(0.4)
        }
        /// Your mouse button goes down where your pointer is.
        @MainActor func press() {
            cursors.press()
            pressed = true
            pass(1.0 / 60)
        }
        @MainActor func letGo() {
            pressed = false
            pass(1.0 / 60)
        }
        /// You fly to the middle of its face and press at once, without waiting for anything.
        @MainActor func grab(_ cursor: LiveCursor) {
            let card = cursor.cardFrame(LiveCursorsTests.look), end = CGPoint(x: card.minX + 15, y: card.minY + 15), start = pointer
            for step in 1 ... 12 {
                let far = CGFloat(step) / 12
                pointer = CGPoint(x: start.x + (end.x - start.x) * far, y: start.y + (end.y - start.y) * far)
                pass(1.0 / 60)
            }
            pass(3.0 / 60)
            if cursors.takesClicks?.contains(pointer) == true { cursors.press() }
            pressed = true
            pass(1.0 / 60)
        }
        /// You carry what you hold there in a third of a second, and let go.
        @MainActor func carry(to end: CGPoint) {
            let start = pointer
            for step in 1 ... 20 {
                let far = CGFloat(step) / 20
                pointer = CGPoint(x: start.x + (end.x - start.x) * far, y: start.y + (end.y - start.y) * far)
                pass(1.0 / 60)
            }
            pass(0.3)
            letGo()
        }
    }

    @Test func aQuestionReplacesTheWorkOnTheLocalCursor() throws {
        let day = try Day()
        let work = Day.row("Ada", "Running the tests")
        day.hear(work)
        day.pass(4)
        let cursor = try #require(day["Ada"])
        #expect(!cursor.open)
        var actor = Day.somebody("Ada")
        actor.speaking = true
        day.cursors.know([actor], connected: [])
        day.pass(4)
        #expect(cursor.open && cursor.displayedWord == "Speaking")
        actor.question = "Which cut should I take?"
        day.cursors.know([actor], connected: [])
        day.pass(4)
        #expect(cursor.open && cursor.displayedWord == actor.question)
        #expect(cursor.word == work.say)
        day.rest(on: cursor)
        #expect(cursor.displayedLines.isEmpty && cursor.displayedPast.isEmpty)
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
        #expect(ada.face == nil && ada.past.isEmpty)
        day.hear(Day.row("Ada", "Running tests", step: 1))
        #expect(ada.word == "Running tests" && ada.open)
        day.pass(0.3)
        day.hear(Day.row("Ada", "Reading", step: 2))
        #expect(ada.word == "Running tests")
        day.pass(1.2)
        #expect(ada.word == "Reading")
    }

    /// The arrow's press is a click and nothing else. What it works on is said by its word and its face.
    @Test func whatSomebodySaysStandsBesideTheirCursorUntilYouHaveReadIt() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        #expect(!ada.open)
        #expect(day.cursors.say("Hi Sam!\n  I’m on the landing page.", by: "present:Ada", now: day.now))
        #expect(ada.says == "Hi Sam! I’m on the landing page." && ada.open && ada.awake && day.cursors.shown.last === ada)
        day.pass(4.5)
        #expect(ada.says != nil)
        day.pass(1)
        #expect(ada.says == nil && !ada.open)
        // Many words stay longer, but not for ever.
        #expect(day.cursors.say(String(repeating: "word ", count: 200), by: "chat-Ada", now: day.now))
        day.pass(39)
        #expect(ada.says != nil)
        day.pass(1.5)
        #expect(ada.says == nil)
        // While you rest on it they are still there.
        day.cursors.say("Look here", by: "chat-Ada", now: day.now)
        day.rest(on: ada)
        day.pass(20)
        #expect(ada.says == "Look here")
    }

    @Test func whoSaysSomethingHasACursorForThatLong() throws {
        let day = try Day()
        day.pointer = CGPoint(x: 800, y: 500)
        day.pass(0.1)
        #expect(day.cursors.say("Hello", by: "present:Neon", now: day.now))
        day.pass(0.5)
        let neon = try #require(day["Neon"])
        #expect(neon.here && neon.open && neon.says == "Hello" && hypot(neon.place.tip.x - day.pointer.x, neon.place.tip.y - day.pointer.y) < 120, "nobody knows its window yet, so it comes to you")
        day.hear(Day.row("Neon"))
        day.pass(0.5)
        #expect(day["Neon"] === neon && neon.says == "Hello", "the same one when the service tells that it works")
        day.hear(Day.row("Neon", "Done", state: "finished", step: 1))
        day.pass(3)
        #expect(day["Neon"] === neon && neon.says == "Hello", "it is done, and you are still reading")
        day.pass(3)
        #expect(day.cursors.shown.isEmpty)
        // Whom you don't see says it somewhere else.
        day.hear(Day.row("Ada"))
        day.cursors.settings.change("Ada") { $0.show = CursorSettings.Show.none }
        #expect(!day.cursors.say("Hello", by: "present:Ada", now: day.now) && !day.cursors.say("Hello", by: "nobody", now: day.now))
        day.cursors.settings.change("Ada") { ($0.show, $0.parts) = (nil, [.arrow, .face]) }
        #expect(!day.cursors.say("Hello", by: "present:Ada", now: day.now), "its card never opens by itself")
    }

    @Test func onlyARealClickLooksLikeAClick() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        for (kind, say, motion) in [("test", "Running tests", "run"), ("read", "Reading", "look-around"), ("style", "Styling", "hop"), ("think", "Thinking", "tilt")] {
            day.hear(Day.row("Ada", say, kind: kind, step: day.now))
            #expect(ada.word == say && ada.face?.motion == motion, "\(kind)")
            let run = ada.face?.run
            day.pass(2)
            day.hear(Day.row("Ada", say, kind: kind, step: day.now + 0.5))
            day.pass(2)
            #expect(ada.face?.run == run, "more of the same is no news")
        }
        #expect(ada.arrow == nil && ada.clicks == 0)
        #expect(day.cursors.aim(ada.id, at: CGPoint(x: 400, y: 300), touching: false, now: day.now))
        day.pass(1)
        #expect(ada.clicks == 0, "it is on its way")
        day.act("Ada", 400, 300)
        day.pass(1.5)
        #expect(ada.clicks == 1 && ada.arrow?.motion == "press" && ada.word == "Clicking")
        day.pass(9)
        #expect(ada.clicks == 1 && ada.word == "Thinking")
        #expect(ada.face?.motion == "tilt", "back to its work without a word of news")
    }

    @Test func youChooseWhatEachMotionMeans() throws {
        let day = try Day()
        let settings = day.cursors.settings
        settings.change(CursorSettings.everybody) { $0.moves = ["step": "jump", "clicks": "nod"] }
        settings.change("Neon") { $0.moves = ["step": LiveCursors.noMotion] }
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        day.hear(Day.row("Ada", "Running tests", kind: "test", step: 1), Day.row("Neon", "Running tests", kind: "test", step: 1))
        day.act("Neon", 400, 300)
        day.pass(1.5)
        #expect(day["Ada"]?.face?.motion == "jump")
        #expect(day["Neon"]?.face == nil && day["Neon"]?.arrow?.motion == "nod" && day["Neon"]?.clicks == 1)
        // With only a face, the face says what the arrow would.
        settings.change("neon") { $0.parts = [.face] }
        day.act("Neon", 500, 300)
        day.pass(1.5)
        #expect(day["Neon"]?.face?.motion == "nod")
        day.cursors.play("spin", on: "Ada")
        #expect(day["Ada"]?.face?.motion == "spin" && day["Ada"]?.arrow?.motion == "spin" && day["Neon"]?.face?.motion == "nod")
    }

    @Test func youMoveACursorAndItStays() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        var touched: [LiveCursors.Touch] = []
        day.cursors.onTouch = { touched.append($1) }
        day.rest(on: ada)
        let home = ada.place.tip
        day.press()
        day.pass(0.5)
        day.letGo()
        #expect(touched == [.write] && ada.place.tip == home && day.cursors.settings.choices.isEmpty, "a click is a click, however long")

        day.press()
        day.pointer.x -= 500
        day.pointer.y += 300
        day.pass(0.05)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true, "it is in your hand, so nothing under it gets the drag")
        day.pass(0.6)
        day.letGo()
        let there = CGPoint(x: home.x - 500, y: home.y + 300)
        day.pass(0.5)
        #expect(ada.place.tip == there && touched == [.write] && ada.word == "I’ll stay here" && ada.face?.motion == "bounce")
        day.pointer = CGPoint(x: 20, y: 980)
        day.open(CGRect(x: 300, y: 150, width: 900, height: 700))
        day.pass(5)
        #expect(ada.place.tip == there && ada.word == "Editing code", "also when its window moves")
        #expect(day["Neon"]?.place.tip.x == 1208)
        day.act("Ada", 700, 200)
        day.pass(2)
        #expect(ada.place.tip == CGPoint(x: 700, y: 200) && ada.clicks == 1, "it still goes where it works")
        day.pass(8)
        #expect(ada.place.tip == there, "and comes back to where you put it")
        // It is kept, for the next time you open xdive, and for its next piece of work.
        #expect(CursorSettings(defaults: day.store).choices["present:ada"]?.place == there)
        day.cursors.settings.change("present:Ada") { $0.place = nil }
        day.pass(3)
        #expect(ada.place.tip.x == 1208)
    }

    /// "I want to move them around and somewhere else": no waiting, no key, no menu. And it is still there after its next step,
    /// after xdive starts again and after the AI connects anew.
    @Test func theFirstGrabTakesItAndItStaysForGood() throws {
        func ai(_ name: String, connection: Int) -> ActorSeen {
            var one = Day.somebody(name)
            one.id = "mcp_rust_\(connection)_\(name.count)_\(getpid())"
            one.canonicalKey = "session:\(name)"
            return one
        }
        let day = try Day()
        day.cursors.know(["Ada", "Neon"].map { ai($0, connection: 1) }, connected: [])
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        #expect(!ada.open)
        day.grab(ada)
        day.carry(to: CGPoint(x: 300, y: 600))
        let there = ada.place.tip
        #expect(abs(there.x - 265) <= 1 && abs(there.y - 569) <= 1, "\(there)")
        #expect(day.cursors.settings.choices == ["session:ada": .init(place: there)])
        day.pointer = CGPoint(x: 20, y: 980)
        day.hear(Day.row("Ada", "Running tests", step: 1), Day.row("Neon"))
        day.pass(3)
        #expect(ada.place.tip == there)

        let tomorrow = LiveCursors(settings: CursorSettings(defaults: day.store), look: Self.look, see: nil)
        tomorrow.know(["Ada", "Neon"].map { ai($0, connection: 2) }, connected: [])
        tomorrow.saw(Day.desk(Day.frame, []), now: 1)
        tomorrow.hear([Day.row("Ada", "Reading"), Day.row("Neon", "Reading")], now: 1)
        for frame in 1 ... 60 { tomorrow.step(pointer: day.pointer, now: 1 + Double(frame) / 60) }
        #expect(tomorrow.shown.first { $0.name == "Ada" }?.place.tip == there && tomorrow.shown.count == 2)
    }

    /// Before, a choice was kept under the id of the connection.
    @Test func whatWasKeptUnderAConnectionGoesToItsAI() throws {
        let day = try Day(), settings = day.cursors.settings, place = CGPoint(x: 300, y: 400)
        // Nobody has that process number.
        let gone = "mcp_rust_1a_99999999", waits = "mcp_rust_1b_\(getpid())", hers = "mcp_rust_1c_\(getpid())"
        settings.keep([gone: .init(size: 2), waits: .init(size: 3), hers: .init(show: .all, place: place), "session:ada": .init(show: .needsMe), "present:kai": .init(size: 4)])
        var ada = Day.somebody("Ada")
        (ada.id, ada.canonicalKey) = (hers, "session:ada")
        day.cursors.know([ada], connected: [])
        #expect(settings.choices == [waits: .init(size: 3), "session:ada": .init(show: .needsMe, place: place), "present:kai": .init(size: 4)])
        #expect(CursorSettings(defaults: day.store).choices == settings.choices)
    }

    /// A press while your pointer still flies is for the app under it. The next one, on her face, is hers: no need to go away first.
    @Test func aPressThatCameTooSoonDoesNotLoseHer() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"]), card = ada.cardFrame(Self.look)
        day.pointer = CGPoint(x: card.minX + 15, y: card.minY + 15)
        day.pass(1.0 / 60)
        #expect(day.cursors.takesClicks == nil, "you only pass")
        day.pressed = true
        day.pass(0.1)
        day.pressed = false
        day.pass(0.2)
        #expect(day.cursors.takesClicks == nil, "it can be the second click of two")
        day.pass(0.4)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
    }

    /// Her face reaches out of its room, and all you see of it is hers.
    @Test func theRimOfAFaceTakesYourClick() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"]), card = ada.cardFrame(Self.look)
        for (out, isHers) in [(6.0, false), (3.0, true)] {
            day.pointer = CGPoint(x: card.midX, y: card.maxY + out)
            for _ in 0 ..< 60 { day.pass(1.0 / 60) }
            #expect((day.cursors.takesClicks?.contains(day.pointer) == true) == isHers && ada.open == isHers, "\(out) points under it")
        }
    }

    /// With 33 at work, the one in your hand stays in it, and where you put it.
    @Test func whatYouHoldIsNotTakenOutOfYourHand() throws {
        let names = (0 ..< 33).map { "AI\($0)" }, day = try Day(names)
        func hear(_ step: Double) { day.cursors.hear(names.enumerated().map { Day.row($1, "Step \(step)", step: $0 == 0 ? 0 : step * 1000 + Double($0)) }, now: day.now) }
        day.cursors.hear([Day.row("AI0")], now: day.now)
        day.pass(5)
        let mine = try #require(day["AI0"])
        day.grab(mine)
        for step in 1 ... 8 {
            hear(Double(step))
            day.pointer.y += 40
            day.pass(5)
            #expect(day["AI0"] === mine, "after \(step * 5) s")
        }
        day.letGo()
        let there = mine.place.tip
        day.pointer = CGPoint(x: 20, y: 980)
        for step in 9 ... 12 {
            hear(Double(step))
            for busy in 1 ... 6 { day.act("AI\(busy)", 200, 200 + 90 * CGFloat(busy)) }
            day.pass(3)
            #expect(day["AI0"]?.place.tip == there)
        }
    }

    /// Their number is where you take hold of all of them.
    @Test func theNumberTakesEverybodyAlong() throws {
        let names = (0 ..< 9).map { "AI\($0)" }, day = try Day(names), step = Self.look.place.step
        day.cursors.hear(names.enumerated().map { Day.row($1, step: Double($0)) }, now: day.now)
        day.pass(5)
        let own = try #require(day.cursors.shown.first)
        day.cursors.settings.change(own.key) { $0.place = CGPoint(x: 200, y: 800) }
        day.pass(1)
        let more = try #require(day.cursors.more)
        day.cursors.moreSize = CGSize(width: 40, height: 30)
        day.pointer = CGPoint(x: more.spot.tip.x + 10, y: more.spot.tip.y + 10)
        day.pass(3.0 / 60)
        day.cursors.press()
        day.pressed = true
        day.pointer.x += 100
        day.pass(0.1)
        #expect(day.cursors.more?.spot.tip == CGPoint(x: more.spot.tip.x + 100, y: more.spot.tip.y), "it is in your hand")
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        let others = day.cursors.shown.filter { $0 !== own }
        #expect(others.count == 4 && Set(others.map(\.place.tip.x)).count > 1, "they come one after another")
        day.carry(to: CGPoint(x: 1410, y: 310))
        day.pass(1.5)
        let there = CGPoint(x: 1400, y: 300)
        #expect(day.cursors.more?.spot.tip == there && day.cursors.more?.count == 4)
        let line: [CGPoint] = (1 ... 4).map { n in CGPoint(x: 1400, y: 300 + step * Double(n)) }
        #expect(others.map(\.place.tip).sorted { $0.y < $1.y } == line)
        #expect(own.place.tip == CGPoint(x: 200, y: 800), "whoever has a place of their own stays there")
        #expect(CursorSettings(defaults: day.store).choices[CursorSettings.everybody]?.place == there && day.cursors.note?.words == "Everyone stays here")
        #expect(day.cursors.letGo() == nil, "you carried it, so its list stays closed")
        // Back again: with the line that says it, or from the list.
        day.pointer = CGPoint(x: there.x + 10, y: there.y + 10)
        day.pass(0.1)
        day.press()
        day.letGo()
        let list = try #require(day.cursors.letGo())
        let back = try #require(list.items.first { $0.title == "Everyone back to where they work" })
        _ = back.target?.perform(back.action)
        day.pass(2)
        #expect(others.allSatisfy { $0.place.tip.x == 1008 } && day.cursors.more?.spot.tip.x == 1008)
    }

    @Test func aGroupYouPutSomewhereStandsInARow() throws {
        let names = ["Ada", "Neon", "Kai"]
        let day = try Day(names)
        day.cursors.settings.change(CursorSettings.everybody) { $0.place = CGPoint(x: 1300, y: 400) }
        day.cursors.hear(names.map { Day.row($0) }, now: day.now)
        day.pass(2)
        #expect(Set(day.cursors.shown.map(\.place.tip)) == Set([400, 450, 500].map { CGPoint(x: 1300, y: $0) }))
    }

    @Test func youHideOneSomeOrAllAndTakeItBack() throws {
        let names = ["Ada", "Neon", "Kai"]
        let day = try Day(names)
        let settings = day.cursors.settings, all = CursorSettings.everybody
        day.cursors.hear(names.map { Day.row($0) }, now: day.now)
        day.pass(1)
        func shown() -> [String] {
            day.pass(1.5)
            return day.cursors.shown.map(\.name).sorted()
        }
        let ada = try #require(day["Ada"])
        day.cursors.change("Ada is hidden", at: ada) { $0.change(ada.actor.id) { $0.show = CursorSettings.Show.none } }
        #expect(shown() == ["Kai", "Neon"] && day.cursors.note?.words == "Ada is hidden")
        #expect(day.cursors.others().map(\.isHidden) == [true])
        // The line says it for a while, and pressing it takes it back.
        let note = try #require(day.cursors.note)
        day.cursors.measured(note, CGSize(width: 150, height: 30))
        day.pointer = CGPoint(x: note.tip.x + 5, y: note.tip.y + 5)
        day.pass(1.0 / 60)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        day.cursors.press()
        #expect(day.cursors.note == nil && settings.choices.isEmpty && shown() == names.sorted())

        settings.change(CursorSettings.app("Chat")) { $0.show = CursorSettings.Show.none }
        #expect(shown() == [])
        settings.change("Neon") { $0.show = .all }
        #expect(shown() == ["Neon"], "what you chose for one counts more than what you chose for its program")
        settings.show([all: .none, "present:Kai": .all])
        #expect(shown() == ["Kai"])
        settings.show([all: .needsMe])
        #expect(shown() == [])
        day.hear(Day.row("Ada"), Day.row("Neon", "Needs you", state: "needs-you", step: 1), Day.row("Kai"))
        #expect(shown() == ["Neon"])
        #expect(CursorSettings(defaults: day.store).choices == [all: .init(show: .needsMe)], "and it stays so after a restart")
        settings.show([:])
        #expect(shown() == names.sorted() && settings.choices.isEmpty)
        // The line goes by itself.
        day.cursors.change("Everyone is hidden", at: ada) { $0.show([all: .none]) }
        day.pass(7)
        #expect(day.cursors.note == nil && day.cursors.shown.isEmpty)
        settings.toggleEverybody()
        #expect(settings.showsEverybody && shown() == names.sorted())
    }

    @Test func aCursorIsAsBigAsYouLikeAndHasWhatYouWant() throws {
        let day = try Day()
        let settings = day.cursors.settings
        settings.change("Ada") { $0.size = 3 }
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        let ada = try #require(day["Ada"]), neon = try #require(day["Neon"])
        #expect(ada.size == 3 && neon.size == 1)
        #expect(ada.cardFrame(Self.look).width == 90 && neon.cardFrame(Self.look).width == 30)
        #expect(!ada.touchFrame(Self.look).intersects(neon.touchFrame(Self.look)), "the big one has the room it needs")
        settings.change("Ada") { $0.size = 100 }
        day.pass(0.2)
        #expect(ada.size == Self.look.sizes.most)
        settings.change("Ada") { $0.size = nil }
        day.pass(3)

        // Two fingers on it.
        day.rest(on: ada)
        for _ in 0 ..< 5 { day.cursors.pinch(by: 1.2) }
        day.pass(0.2)
        #expect(abs(ada.size - 2.49) < 0.01 && neon.size == 1)

        settings.change(CursorSettings.everybody) { $0.parts = [.face] }
        day.pointer = CGPoint(x: 20, y: 980)
        day.pass(5)
        day.hear(Day.row("Ada"), Day.row("Neon", "Running tests", step: 1))
        day.pass(0.2)
        #expect(!neon.open && neon.word == "Running tests", "only the avatar, whatever it does")
        #expect(neon.cardFrame(Self.look).origin == neon.place.tip, "it stands where the arrow would point")
        settings.change("Neon") { $0.parts = [.arrow] }
        day.pass(0.2)
        #expect(neon.cardFrame(Self.look).isNull && !neon.touchFrame(Self.look).isNull)
        settings.change("Neon") { $0.parts = [.arrow, .face, .words, .past] }
        day.pass(9)
        #expect(neon.open && neon.past == ["Editing code · just now"], "\(neon.past)")
    }

    @Test func whileYouRestOnItItSaysWhatItDidBefore() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Reading"))
        for (at, say) in ["Editing code", "Running tests", "Thinking", "Saving its work"].enumerated() {
            day.pass(20)
            day.hear(Day.row("Ada", say, step: Double(at + 1)))
        }
        let ada = try #require(day["Ada"])
        day.pass(12)
        #expect(ada.past.isEmpty)
        day.rest(on: ada)
        #expect(ada.past == ["Thinking · 10 s ago", "Running tests · 30 s ago", "Editing code · 50 s ago"])
        day.pointer = CGPoint(x: 20, y: 980)
        day.pass(1)
        #expect(ada.past.isEmpty)
    }

    @Test func theMostExactChoiceWinsAndWhatIsLaidOnTopGoesAway() throws {
        let settings = CursorSettings(defaults: try Day().store)
        let ada = ["present:ada", "ada", CursorSettings.group("Night"), CursorSettings.app("T3 Code"), CursorSettings.everybody]
        settings.change(CursorSettings.everybody) { $0.size = 1.5; $0.moves = ["clicks": "nod", "step": "hop"] }
        settings.change("app:t3 code") { $0.size = 2; $0.parts = [.face] }
        settings.change("Ada") { $0.moves = ["clicks": "jump"] }
        #expect(settings.value(\.size, for: ada) == 2 && settings.value(\.parts, for: ada) == [.face])
        #expect(settings.motion(for: "clicks", who: ada) == "jump" && settings.motion(for: "step", who: ada) == "hop")
        #expect(settings.value(\.size, for: ["neon", CursorSettings.everybody]) == 1.5)
        // A moment, a schedule or a menu lays its own on top. The newest counts, and all of it goes with it.
        settings.lay([CursorSettings.group("night"): .init(show: CursorSettings.Show.none, size: 0.5)], by: "evening")
        settings.lay([CursorSettings.everybody: .init(size: 4)], by: "party")
        #expect(settings.value(\.size, for: ada) == 4 && settings.value(\.show, for: ada) == CursorSettings.Show.none)
        settings.lift("party")
        #expect(settings.value(\.size, for: ada) == 0.5)
        settings.lift("evening")
        #expect(settings.value(\.size, for: ada) == 2 && settings.value(\.show, for: ada) == nil)
    }

    /// Whoever hid somebody before there were other choices still has them hidden.
    @Test func whatWasHiddenBeforeStaysHidden() throws {
        let store = try Day().store
        store.set(["present:Ada", " Session:7 "], forKey: "xdive.agentCursors.hiddenActorIDs.v1")
        #expect(CursorSettings(defaults: store).choices == ["present:ada": .init(show: CursorSettings.Show.none), "session:7": .init(show: CursorSettings.Show.none)])
        store.set(false, forKey: "xdive.agentCursors.showAll.v1")
        let settings = CursorSettings(defaults: store)
        #expect(!settings.showsEverybody && !settings.isShown("present:Neon"))
        settings.toggle("present:Neon")
        #expect(settings.isShown("present:Neon") && !settings.isShown("present:Ada") && CursorSettings(defaults: store).choices == settings.choices)
    }

    /// "It can be any one": "Character…" in its menu unfolds every family in its card.
    @Test func itsMenuShowsEveryCharacterThereIs() throws {
        let day = try Day(), overlay = OverlayController(), card = overlay.actorHoverGlance
        overlay.opensWindows = false
        day.hear(Day.row("Ada"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        overlay.cursors.onTouch?(ada, .character)
        #expect(card.isPresented && card.state.actor?.id == ada.actor.id && card.state.characterExpanded && !card.state.messageExpanded)
        overlay.cursors.onTouch?(ada, .write)
        #expect(card.state.messageExpanded && !card.state.characterExpanded)
        card.dismissImmediately()
    }

    @Test func theMenuShowsWhatYouPointAtAndKeepsWhatYouChoose() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(5)
        let ada = try #require(day["Ada"])
        day.rest(on: ada)
        let menu = try #require(day.cursors.menu())
        func item(_ path: String...) throws -> NSMenuItem {
            var menu: NSMenu = menu, found: NSMenuItem?
            for title in path {
                found = menu.items.first { $0.title == title }
                menu = found?.submenu ?? menu
            }
            return try #require(found, "\(path) in \(menu.items.map(\.title))")
        }
        func point(at item: NSMenuItem?) {
            let menu = item?.menu ?? menu
            menu.delegate?.menu?(menu, willHighlight: item)
            day.pass(0.2)
        }
        func choose(_ item: NSMenuItem) {
            item.menu!.delegate?.menuDidClose?(item.menu!)
            _ = item.target?.perform(item.action)
            day.pass(0.2)
        }
        #expect(menu.items.map(\.title) == ["Write to Ada", "", "Hide Ada", "Hide more", "Character…", "Size", "Show", "Motions", "Everyone like Ada", "", "Everything about Ada…"])
        #expect(try item("Hide more").submenu?.items.map(\.title) == ["Everyone but Ada", "Everyone in Chat", "Everyone, until they need you", "Everyone"])
        day.pointer = CGPoint(x: 1200, y: 600)  // on the menu, away from her
        point(at: try item("Size", "Huge"))
        #expect(ada.size == 3 && ada.open, "you see it before you choose it, and she waits for you")
        point(at: try item("Size", "Small"))
        #expect(ada.size == 0.75)
        point(at: nil)
        #expect(ada.size == 1 && day.cursors.settings.choices.isEmpty)
        choose(try item("Size", "Big"))
        #expect(ada.size == 1.6 && day["Neon"]?.size == 1)
        point(at: try item("Motions", "When it clicks", "Jumps high"))
        #expect(ada.arrow?.motion == "jump")
        choose(try item("Motions", "When it clicks", "Jumps high"))
        choose(try item("Show", "Its name"))
        #expect(ada.parts == [.arrow, .face, .news, .name])
        choose(try item("Everyone like Ada"))
        let neon = try #require(day["Neon"])
        #expect(neon.size == 1.6 && neon.parts == ada.parts && day.cursors.settings.motion(for: "clicks", who: day.cursors.names(of: neon)) == "jump")
        #expect(day.cursors.note?.words == "Everyone looks like Ada")
        choose(try item("Hide more", "Everyone but Ada"))
        day.pass(1.5)
        #expect(day["Neon"] == nil && day["Ada"] != nil && day.cursors.note?.words == "Only Ada is here")
        menu.delegate?.menuDidClose?(menu)
        #expect(day.cursors.menuOf == nil)
        day.rest(on: ada)
        let next = try #require(day.cursors.menu())
        choose(try #require(next.items.first { $0.title == "Show everyone again" }))
        day.pass(1)
        #expect(day["Neon"] != nil)
    }

    /// "Make yours huge", "hide everyone but Neon": you tell an AI, and it asks here.
    @Test func anAIChangesCursorsWhenYouAskItTo() throws {
        let names = ["Ada", "Neon", "Kai"]
        let day = try Day(names)
        let settings = day.cursors.settings
        day.cursors.hear(names.map { Day.row($0) }, now: day.now)
        day.pass(5)
        func ask(_ words: [String: Any], at place: CGPoint? = nil) throws -> String {
            let whole = words.merging(["cmd_id": "c1", "by": "chat-Ada"]) { $1 }
            let change = try JSONDecoder().decode(CursorChange.self, from: JSONSerialization.data(withJSONObject: whole))
            defer { day.pass(0.2) }
            return try day.cursors.change(change, place: place)
        }
        func sizes() -> [Double?] { names.map { day[$0]?.size } }
        let back = ". The person can take it back with one click."

        #expect(try ask(["size": 3]) == "Ada is 3 times as big" + back)
        #expect(sizes() == [3, 1, 1] && day.cursors.note?.words == "Ada is 3 times as big")
        settings.change("Kai") { $0.size = 2 }
        #expect(try ask(["who": ["everyone"], "but": ["Ada"], "size": 1.5]) == "Everyone but Ada is 1.5 times as big" + back)
        #expect(sizes() == [3, 1.5, 1.5], "also who had their own")
        #expect(try ask(["who": ["Neon"], "size": 1]) == "Neon is as big as usual" + back)
        #expect(sizes() == [3, 1, 1.5], "the usual size, whatever everybody has")
        day.cursors.takeBack()
        day.pass(0.2)
        #expect(sizes() == [3, 1.5, 1.5], "one click takes back what it did last")
        #expect(try ask(["who": ["everyone"], "but": ["Kai"], "things": false]) == "What everyone but Kai put on the screen is hidden" + back)
        #expect(settings.now(for: ["present:neon", "all"]).things == false && settings.now(for: ["present:kai", "all"]).things != false)
        #expect(try ask(["who": ["everyone"], "things": true]) == "What everyone put on the screen shows" + back)

        // You were away: the line that says who did it waits for you.
        #expect(try ask(["who": ["everyone"], "but": ["Neon"], "show": "none"]) == "Everyone but Neon is hidden" + back)
        day.pass(60)
        #expect(day.cursors.shown.map(\.name) == ["Neon"] && day.cursors.note?.words == "Ada: Everyone but Neon is hidden")
        day.pointer.x += 5
        day.pass(7)
        #expect(day.cursors.note == nil)
        #expect(try ask(["who": ["everyone"], "show": "all"]) == "Everyone is shown" + back)
        day.pass(2)
        #expect(day.cursors.shown.count == 3)

        // By the program they are, and by the one they work in.
        for program in ["Claude Code", "claude", "Chat"] {
            settings.keep([:])
            #expect(try ask(["who": [program], "parts": ["face"]]) == "Everyone in \(program) shows only face" + back)
            #expect(day["Kai"]?.parts == [.face])
        }
        settings.keep([:])

        // Where it stays, and that it may go again.
        let there = CGPoint(x: 700, y: 500)
        #expect(try ask([:], at: there) == "Ada stays there now" + back)
        day.pass(2)
        #expect(day["Ada"]?.place.tip == there)
        #expect(try ask(["back": true]) == "Ada goes where it works again" + back)
        day.pass(2)
        #expect(day["Ada"]?.place.tip != there && settings.choices.isEmpty)
        _ = try ask(["who": ["everyone"]], at: there)
        #expect(throws: LiveCursors.No(says: "Ada was put there together with others. To let all of them go, give who everyone.")) { try ask(["back": true]) }
        _ = try ask(["who": ["everyone"], "back": true])
        #expect(settings.choices.isEmpty)

        // What it does when, and right now.
        #expect(try ask(["moves": ["finished": "jump", "step": "none"], "size": 2])
            == "Ada is 2 times as big. Ada, when it is done: jumps high. Ada, when it starts something new: holds still" + back)
        #expect(day.cursors.note?.words == "Ada looks different" && settings.motion(for: "finished", who: ["present:ada"]) == "jump")
        #expect(try ask(["who": ["everyone"], "but": ["Kai"], "play": "dance"]) == "Everyone but Kai: dances on the spot.")
        #expect(day["Neon"]?.face?.motion == "dance" && day["Kai"]?.face?.motion != "dance")
        #expect(try ask([:]).hasPrefix("Ada is 2 times as big. Ada, when it is done: jumps high. Ada, when it starts something new: holds still.\nwhen takes clicks, "))
        #expect(try ask(["who": ["everyone"]]).hasPrefix("Ada is 2 times as big."), "who looks different is told with everyone")
        #expect(try ask(["who": ["Neon", "Kai"]]).hasPrefix("Neon and Kai look as usual.\n"))
    }

    @Test func whatAnAIAsksWronglyChangesNothingAndSaysWhatThereIs() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(5)
        func no(_ words: String, by: String = "chat-Ada") throws -> String? {
            let change = try JSONDecoder().decode(CursorChange.self, from: Data(#"{"cmd_id":"c1","by":"\#(by)",\#(words)}"#.utf8))
            do { return "changed: \(try day.cursors.change(change))" } catch { return (error as? LiveCursors.No)?.says }
        }
        #expect(try no(#""who":["Zoe"],"size":2"#) == "Nobody here is called \"Zoe\". who takes Ada, Neon, Chat, claude and everyone.")
        #expect(try no(#""size":2"#, by: "chat-Zoe") == "You have no cursor here. who takes Ada, Neon, Chat, claude and everyone.")
        #expect(try no(#""show":"off""#) == "show takes all, needs-me and none, not \"off\".")
        #expect(try no(#""parts":["hat"]"#) == "parts takes arrow, face, name, news, words and past, not \"hat\".")
        #expect(try no(#""parts":["news"]"#) == "Something of it is always there: arrow, face or name. To see nothing of it, give show none.")
        #expect(try no(#""moves":{"sneezes":"jump"}"#)?.hasPrefix("There is no \"sneezes\". when takes clicks, ") == true)
        #expect(try no(#""moves":{"clicks":"explode"}"#)?.hasPrefix("There is no motion \"explode\". The motions are blink, bounce, ") == true)
        #expect(try no(#""who":["Neon"],"play":"wave""#) == "Neon has no cursor on the screen now, so nobody would see it.")
        #expect(day.cursors.settings.choices.isEmpty && day.cursors.note == nil)
    }

    @Test func theOthersComeWhenYouCallThem() throws {
        let names = (0 ..< 8).map { "AI\($0)" }
        let day = try Day(names)
        day.cursors.hear(names.enumerated().map { Day.row($1, step: Double($0 - 8) * 1000) }, now: day.now)
        day.pass(5)
        let more = try #require(day.cursors.more)
        #expect(more.count == 3)
        day.cursors.moreSize = CGSize(width: 40, height: 30)
        day.pointer = CGPoint(x: more.spot.tip.x + 10, y: more.spot.tip.y + 10)
        day.pass(1.0 / 60)
        #expect(day.cursors.takesClicks == nil, "you only pass")
        day.pass(2.0 / 60)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        day.press()
        day.letGo()
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        let list = try #require(day.cursors.letGo())
        #expect(list.items.map(\.title) == ["AI2 · Editing code", "AI1 · Editing code", "AI0 · Editing code"])
        list.items[2].target.map { _ = $0.perform(list.items[2].action) }
        day.pass(1.5)
        #expect(day["AI0"]?.place.tip == CGPoint(x: day.pointer.x + 56, y: day.pointer.y + 28) && day.cursors.shown.count == 5)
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
        #expect(CursorDesk(screens: [Self.screen], windows: [film, chat], filled: [Self.screen.bounds]).open(for: home).map(\.free).isEmpty)
        #expect(CursorDesk(screens: [Self.screen], windows: [chat], filled: [Self.screen.bounds]).open(for: home).map(\.free) == [Self.screen.free])
        #expect(CursorDesk(screens: [Self.screen], windows: [film, chat]).open(for: home).map(\.free) == [Self.screen.free])
    }

    @Test func nobodyIsThereToSeeAFaceBlink() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        day.pass(1)
        let ada = try #require(day["Ada"])
        #expect(ada.awake)
        day.cursors.untouched = { 301 }
        day.hear(Day.row("Ada", "Running tests", step: 1), Day.row("Neon"))
        day.act("Ada", 600, 400)
        day.pass(2)
        #expect(!ada.awake && ada.open && ada.place.tip == CGPoint(x: 600, y: 400), "it still goes where it works, and says what it does")
        day.cursors.untouched = { 0 }
        day.hear(Day.row("Ada", "Editing code", step: 2), Day.row("Neon"))
        day.pass(0.2)
        #expect(ada.awake)
    }

    @Test func aCheerLeavesTheAppInPlace() throws {
        let day = try Day(["Ada"])
        day.hear(Day.row("Ada"))
        day.pass(1)
        day.hear(Day.row("Ada", "Done", state: "finished", step: 1))
        day.pass(0.5)
        let cursor = try #require(day["Ada"])
        try #require(cursor.face?.motion == "cheer" && !cursor.onLeft)
        func frame(_ ms: Double) throws -> [UInt8] {
            let view = LiveCursorFigure(cursor: cursor, chosen: true)
                .environment(\.motionMoment, ms).environment(\._accessibilityReduceMotion, false)
                .position(x: 40, y: 48).frame(width: 360, height: 140)
            return try AvatarCutOutTests.pixels(view, .dark)
        }
        let rest = try frame(0), landing = try frame(1000)
        func changed(_ columns: Range<Int>) -> Bool {
            (130..<186).contains { y in
                let from = 4 * (720 * y + columns.lowerBound)
                let span = from ..< from + 4 * columns.count
                return rest[span] != landing[span]
            }
        }
        #expect(changed(130..<175))
        #expect(!changed(198..<280), "The logo and the name stay still")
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
        #expect(ada.awake && ada.face?.motion == "bounce")
        day.pass(6)
        #expect(ada.place.tip.x == 1008 && ada.open, "back at its window, still saying so")
        #expect(!ada.awake, "its face rests, however long you let it wait")
        day.hear(Day.row("Ada", "Done", state: "finished", step: 2), Day.row("Neon"))
        #expect(ada.face?.motion == "cheer")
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
        day.hear(Day.row("Ada"), Day.row("Neon", "Using the screen", kind: "screen"))
        day.pass(1)
        // Whoever did it goes there, not whoever uses the screen.
        day.act("Ada", 400, 300)
        day.pass(1.5)
        let ada = try #require(day["Ada"])
        #expect(ada.place.tip == CGPoint(x: 400, y: 300) && ada.clicks == 1)
        #expect(day["Neon"]?.place.tip.x == 1008 && day["Neon"]?.clicks == 0)
        // It types there, without a place of its own to go to. Each thing is seen after the other.
        #expect(day.cursors.receipt("present:Ada", move: "types", refusal: nil, now: day.now))
        day.pass(1.0 / 60)
        let first = try #require(ada.arrow)
        #expect(first.motion == "strum")
        #expect(ada.word == "Typing")
        #expect(ada.place.tip == CGPoint(x: 400, y: 300))
        #expect(day.cursors.receipt("present:Ada", move: "types", refusal: nil, now: day.now))
        #expect(ada.arrow?.motion == "strum" && ada.arrow?.run == first.run + 1)
        day.pass(9)
        #expect(ada.place.tip.x == 1008 && ada.clicks == 1, "and home again")
        #expect(!day.cursors.aim("nobody", at: CGPoint(x: 700, y: 700), touching: true, now: day.now))
        day.pass(4)
        #expect(day.cursors.shown.allSatisfy { $0.place.tip.x == 1008 })
    }

    /// Its name was said, and then it has got the words. Its face shows both, and nobody speaks for it.
    @Test func whoeverYouCallLooksUpAndWhoeverGotItNods() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(1.5)  // long enough to read its last word
        day.cursors.act("called", at: nil, by: "present:Ada", now: day.now)
        day.pass(0.2)
        let ada = try #require(day["Ada"])
        #expect(ada.word == "Listening" && ada.face?.motion == "look-up")
        day.pass(9)
        day.cursors.act("hears", at: nil, by: "present:Ada", now: day.now)
        day.pass(0.2)
        #expect(ada.face?.motion == "nod" && ada.word != "Listening")
    }

    /// On the menu bar and the Dock too, where nobody would stand by themselves.
    @Test func itPointsExactlyThere() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon"))
        for point in [CGPoint(x: 700, y: 10), CGPoint(x: 1595, y: 995)] {
            day.act("Ada", point.x, point.y)
            day.pass(1.5)
            #expect(day["Ada"]?.place.tip == point)
        }
        #expect(day["Ada"]?.clicks == 2)
        day.act("Neon", 1595, 995)
        day.pass(1.5)
        #expect(day["Neon"]?.place.tip == CGPoint(x: 1595, y: 995))
        #expect(day["Ada"].map { Self.screen.bounds.contains($0.place.tip) && $0.place.tip != CGPoint(x: 1595, y: 995) } == true, "she makes room for the one that clicks there now")
        #expect(day["Neon"]?.clicks == 1)
    }

    /// The service tells who works once a second. What an AI does on the screen is known at once.
    @Test func anAIThatActsBeforeItIsKnownToWorkKeepsItsCursor() throws {
        let day = try Day()
        day.act("Neon", 400, 300)
        day.pass(1.5)
        let neon = try #require(day["Neon"])
        #expect(neon.place.tip == CGPoint(x: 400, y: 300) && neon.clicks == 1 && neon.word == "Clicking" && day.cursors.shown.count == 1)
        day.hear(Day.row("Neon", "Using the screen", kind: "screen"))
        day.pass(3)
        #expect(day["Neon"] === neon && neon.word == "Using the screen")
        day.pass(6)
        #expect(neon.place.tip.x == 1008)
        // One whose work nobody tells of goes when it is done here.
        day.act("Ada", 500, 300)
        day.pass(5)
        #expect(day["Ada"] != nil)
        day.pass(6)
        #expect(day["Ada"] == nil)
    }

    @Test func theSameSpotClickedTwiceIsPressedTwice() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(1)
        for clicks in 1 ... 2 {
            day.act("Ada", 400, 300)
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
        day.act("Ada", 400, 300)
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

    /// The layer that takes your click lies under everything else of ours, and none of that swallows the click.
    @Test func yourClickReachesACursorThroughEverythingOfOurs() throws {
        let day = try Day(), size = Self.screen.bounds.size
        day.hear(Day.row("Ada"))
        day.pass(5)
        let card = try #require(day["Ada"]).cardFrame(Self.look)
        let model = BuddyModel()
        model.visible = true
        let host = NSHostingView(rootView: OverlayRootView(model: model, cursors: day.cursors, origin: .zero, size: size))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // A window counts from its lower edge.
        #expect(host.hitTest(CGPoint(x: card.midX, y: size.height - card.midY)) is CursorTouch.TouchView)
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
        day.act("Ada", 400, 300)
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
            let cursors = LiveCursors(settings: CursorSettings(defaults: try Day().store), look: Self.look) { _, points in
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
            let ada = try #require(cursors.shown.first), at = CGPoint(x: 1008, y: 188)
            #expect(ada.place.tip == at)
            pointer = CGPoint(x: 1012, y: 194)
            var wasHers = false
            try await pass(atMost: 20) {
                wasHers = wasHers || cursors.takesClicks != nil
                return wasHers || ada.place.tip != at
            }
            #expect(wasHers != hasButton, "a click on her is hers, and one on the button under her is the button's")
            #expect((ada.place.tip != at) == hasButton, "she makes room for the button")
        }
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
        day.act("Ada", 400, 300)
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

    /// Something gives your own pointer a cursor for a while: exactly on it, and only for you.
    @Test func yourPointerHasACursorOnlyWhileSomethingWantsOne() throws {
        let day = try Day()
        var out: [SharedCursor] = []
        day.cursors.share = { out.append($0) }
        day.cursors.settings.toggleEverybody()
        #expect(day.cursors.you == nil)
        day.cursors.yours = "me"
        day.pass(0.1)
        let you = try #require(day.cursors.you)
        #expect(you.here && you.screen == Self.screen.bounds && you.parts == [.arrow] && you.size == 1, "it is there though nobody works and all others are hidden")
        for step in 1 ... 20 {
            day.pointer = CGPoint(x: 20 + Double(step) * 31, y: 980 - Double(step) * 17)
            day.pass(1.0 / 60)
            #expect(you.place.tip == day.pointer)
        }
        day.cursors.settings.lay(["me": .init(parts: [.arrow, .face], size: 2), "all": .init(size: 0.7)], by: "a moment")
        day.cursors.play("hop", on: "me")
        day.cursors.play("shake", on: "all")
        day.pass(0.5)
        #expect(you.size == 2 && you.parts == [.arrow, .face] && you.arrow?.motion == "hop")
        #expect(day.cursors.takesClicks == nil && day.cursors.shown.isEmpty && out.isEmpty, "nothing under your pointer, no place taken, no friend told")
        day.cursors.settings.lift("a moment")
        day.cursors.yours = nil
        day.pass(0.1)
        #expect(!you.here && you.size == 1)
        day.pass(0.5)
        #expect(day.cursors.you == nil)
    }

    /// Its cursor is the hand that draws: it goes to where the ink begins, holds the pen exactly, and goes home after.
    @Test func theHandThatDrawsIsItsOwnCursor() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Using the screen", kind: "screen"))
        day.pass(1)
        let ada = try #require(day["Ada"]), start = CGPoint(x: 400, y: 300)
        let seconds = try #require(day.cursors.lead("chat-Ada", to: start, now: day.now))
        #expect(seconds > 0.3 && seconds < 1.5 && ada.place.tip != start)
        day.pass(seconds + 1.0 / 60)
        #expect(ada.place.tip == start && ada.word == "Showing you" && ada.clicks == 0)
        for step in 1 ... 30 {
            let point = CGPoint(x: 400 + Double(step) * 7, y: 300 + sin(Double(step)) * 20)
            day.cursors.pen("chat-Ada", at: point, now: day.now)
            day.pass(1.0 / 60)
            #expect(ada.place.tip == point)
        }
        day.cursors.pen("chat-Ada", at: nil, now: day.now)
        day.pass(10)
        #expect(ada.place.tip.x == 1008)
        // In your hand it draws nothing, and one you hid has no hand here. The ink then draws itself.
        day.rest(on: ada)
        #expect(day.cursors.lead("chat-Ada", to: start, now: day.now) == nil)
        day.cursors.settings.toggle("present:Neon")
        #expect(day.cursors.lead("present:Neon", to: start, now: day.now) == nil && day.cursors.lead("nobody", to: start, now: day.now) == nil)
        #expect(day.cursors.look(of: "chat-Ada").colour == ada.colour && day.cursors.look(of: "present:Neon").name == "Neon")
    }

    /// By its chat while it works, by its name when it rests. For you it is the same one.
    @Test func anAIKeepsItsColourWhenItIsCalledByAnotherId() throws {
        let day = try Day()
        for name in ["Faye", "Ada", "Neon", "Kai", "Juno"] {
            let colours = ["e373bdaf-555f-469b", "present:\(name)"].map { id in
                day.cursors.know([ActorSeen(id: id, name: name, voice: nil, working_on: nil, speaking: false)], connected: [])
                return day.cursors.look(of: id).colour
            }
            #expect(colours[0] == colours[1], "\(name)")
        }
    }

    /// From afar you know an AI by its colour. All three want the same two, and after a restart they come in another order.
    @Test func everybodyHasTheirColourAgainAfterARestart() throws {
        let names = ["AI0", "AI7", "AI1"]
        func come(_ order: [String], to cursors: LiveCursors) -> [String: Int] {
            cursors.know(names.map(Day.somebody), connected: [])
            cursors.saw(Day.desk(Day.frame, []), now: 1)
            for count in 1 ... 3 { cursors.hear(order.prefix(count).map { Day.row($0) }, now: Double(count)) }
            return Dictionary(cursors.shown.map { ($0.name, $0.colour) }) { first, _ in first }
        }
        let day = try Day(names), before = come(names, to: day.cursors)
        #expect(Set(before.values).count == 3)
        #expect(come(names.reversed(), to: try Day(names).cursors) != before, "whoever comes first takes the one two of them want")
        let tomorrow = LiveCursors(settings: CursorSettings(defaults: day.store), look: Self.look, see: nil)
        #expect(come(names.reversed(), to: tomorrow) == before)
        // The same one under another id, while its cursor of a moment ago still leaves.
        var row = Day.row("AI0")
        row.id = "again"
        tomorrow.know([ActorSeen(id: "present:AI0", name: "AI0", voice: nil, working_on: nil, speaking: false, sessionId: "again")], connected: [])
        tomorrow.hear([row], now: 4)
        #expect(tomorrow.shown.first { $0.id == "again" }?.colour == before["AI0"])
    }

    /// Whoever hears you stands where you can see them: quiet, done, and though you've hidden everybody. Only one you've hidden by itself doesn't.
    @Test func whoeverHearsYouStaysInSight() throws {
        let day = try Day(), settings = day.cursors.settings
        func shown() -> [String] { day.pass(5); return day.cursors.shown.map(\.name).sorted() }
        day.hear(Day.row("Ada", "Done", state: "finished"), Day.row("Neon"))
        #expect(shown() == ["Neon"])
        day.cursors.hear = ["present:Ada"]
        day.pass(60)
        #expect(shown() == ["Ada", "Neon"] && day["Ada"]?.open == false && day["Ada"]?.status != .needsYou)
        settings.toggleEverybody()
        #expect(shown() == ["Ada"])
        #expect(day.cursors.say("I'm here.", by: "present:Ada", now: day.now) && !day.cursors.say("Me too.", by: "present:Neon", now: day.now))
        day.pass(1)
        #expect(day["Ada"]?.says == "I'm here.")
        settings.change("present:Ada") { $0.show = CursorSettings.Show.none }
        #expect(shown() == [])
        settings.change("present:Ada") { $0.show = nil }
        day.cursors.hear = ["present:Neon"]
        day.cursors.hear([], now: day.now)
        #expect(shown() == ["Neon"], "without a trace of its work, too")
        day.cursors.hear = []
        #expect(shown() == [])
    }

    @Test func allOfWhatSomebodySaysIsOnTheScreen() throws {
        let day = try Day()
        day.cursors.settings.change("present:Ada") { $0.place = CGPoint(x: 400, y: 960) }
        day.hear(Day.row("Ada"))
        day.pass(3)
        let ada = try #require(day["Ada"]), usual = ada.cardFrame(Self.look)
        #expect(ada.up == 0)
        day.cursors.say("All of this has to be there, however low it stands.", by: "present:Ada", now: day.now)
        ada.cardSize = CGSize(width: 264, height: 160)
        day.pass(1)
        #expect(ada.up > 0 && ada.cardFrame(Self.look).maxY == Self.screen.bounds.maxY - Self.look.place.outside)
        ada.cardSize = usual.size
        day.pass(60)
        #expect(ada.up == 0 && ada.cardFrame(Self.look) == usual)
    }

    /// You are asked to click it, so it waits for you: done, silent, or without a trace of its work. After that it goes as always.
    @Test func whomYouAreAskedToClickWaitsForYou() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Done", state: "finished"))
        day.cursors.say("Hi Sam!", by: "present:Ada", now: day.now)
        day.cursors.keep("present:Ada")
        day.pass(60)
        let ada = try #require(day["Ada"])
        #expect(ada.here && ada.says == "Hi Sam!" && !day.cursors.isSaying(ada) && ada.word.isEmpty && ada.status != .needsYou, "what it said waits with it")
        day.cursors.settings.lay(["all": .init(show: CursorSettings.Show.none), "present:Ada": .init(show: .all, parts: [.arrow, .face, .name, .news], size: 2.4, place: CGPoint(x: 400, y: 300))], by: "a stage")
        day.pass(3)
        #expect(ada.place.tip == CGPoint(x: 400, y: 300) && ada.size == 2.4)
        // Its arrow takes your click as well: it shows you nothing but itself.
        day.pointer = CGPoint(x: 400 + 20, y: 300 + 24)
        day.pass(0.4)
        #expect(day.cursors.takesClicks != nil)
        day.pointer = CGPoint(x: 20, y: 980)
        // What it does now that you wrote to it is told as always.
        day.cursors.answered("present:Ada")
        day.hear(Day.row("Ada", "Thinking", kind: "think", step: 5000))
        day.pass(3)
        #expect(ada.says == nil && ada.word == "Thinking")
        day.hear(Day.row("Ada", "Done", state: "finished", step: 9000))
        day.cursors.keep(nil)
        day.cursors.settings.lift("a stage")
        day.pass(10)
        #expect(day["Ada"] == nil)
        // One without a row comes when you are asked to click it.
        day.cursors.keep("present:Neon")
        day.cursors.settings.lay(["present:Neon": .init(place: CGPoint(x: 500, y: 300))], by: "a stage")
        day.pass(20)
        #expect(day["Neon"]?.here == true && day["Neon"]?.place.tip == CGPoint(x: 500, y: 300))
    }

    /// A busy Mac draws nothing for half a minute. What somebody said meanwhile stands there when the next picture comes, and as long as
    /// it takes to read. What they say right after it has no more time than usual.
    @Test func whatNobodyCouldSeeYetIsStillThereToRead() throws {
        let day = try Day()
        day.hear(Day.row("Ada"))
        day.pass(3)
        func reads(_ words: String) -> Double {
            let began = day.now
            while day["Ada"]?.says == words, day.now - began < 60 { day.pass(0.1) }
            return day.now - began
        }
        day.cursors.say("Hi Sam!", by: "present:Ada", now: day.now)
        let usual = reads("Hi Sam!")
        #expect(usual > 1 && usual < 30)
        day.cursors.say("Hi Sam!", by: "present:Ada", now: day.now)
        day.now += 30
        #expect(abs(reads("Hi Sam!") - usual) < 0.5)
        day.now += 30
        day.cursors.say("Hi Sam!", by: "present:Ada", now: day.now)
        #expect(abs(reads("Hi Sam!") - usual) < 0.5)
        // After such a gap something else often comes before the next picture: who is at work, or where the windows are.
        let first: [() -> Void] = [
            { day.hear(Day.row("Ada"), Day.row("Neon")) },
            { day.cursors.saw(CursorDesk(screens: [Self.screen], windows: []), now: day.now) },
        ]
        for comes in first {
            day.cursors.say("Hi Sam!", by: "present:Ada", now: day.now)
            day.now += 30
            comes()
            #expect(abs(reads("Hi Sam!") - usual) < 0.5)
        }
    }

    /// An AI that xdive starts anew for each answer comes over another connection every time. It is the same chat, so it is the same
    /// cursor, and what it says stands there. A program whose chats xdive can't read has no row of its work meanwhile, and one that
    /// doesn't tell which chat it is goes by the connections of that chat.
    @Test(arguments: ["chat-Neon", nil]) func whoComesBackOverANewConnectionKeepsTheirCursor(_ chat: String?) throws {
        let day = try Day()
        var first = Day.somebody("Neon")
        first.sessionId = chat
        day.cursors.know([Day.somebody("Ada"), first], connected: ["Neon"])
        day.cursors.say("Hi Sam!", by: "present:Neon", now: day.now)
        day.cursors.keep("present:Neon")
        day.pass(2)
        let neon = try #require(day.cursors.shown.first)
        day.cursors.answered("present:Neon")
        var again = first
        again.id = "present:Neon-2"
        if chat == nil { again.connections = ["present:Neon-2", "present:Neon"] }
        day.cursors.know([Day.somebody("Ada"), again], connected: ["Neon"])
        day.cursors.keep(again.id)
        day.pass(3)
        #expect(day.cursors.shown.count == 1 && day.cursors.shown[0] === neon && neon.here && neon.name == "Neon" && neon.actor.id == again.id)
        #expect(day.cursors.say("What would you like to start with?", by: again.id, now: day.now), "else it goes to the corner")
        day.pass(1)
        #expect(day.cursors.shown.map(\.says) == ["What would you like to start with?"])
    }

    @Test func theFaceKeepsSpeakingWhileSomeoneIsThereToSeeIt() throws {
        let day = try Day()
        var ai = Day.somebody("Ada")
        ai.speaking = true
        day.cursors.know([ai], connected: [])
        day.hear(Day.row("Ada"))
        day.pass(10)
        let ada = try #require(day["Ada"])
        #expect(ada.awake)
        day.cursors.untouched = { 301 }
        day.pass(1)
        #expect(!ada.awake)
    }

    @Test(.motion(reduced: true)) func aQuietQuestionHasNoMotion() throws {
        let day = try Day()
        day.hear(Day.row("Ada", "Needs you", state: "needs-you"))
        day.pass(1)
        #expect(day["Ada"]?.status == .needsYou && day["Ada"]?.face == nil)
    }

    @Test func eachQuestionHopsOnceEvenWhenTheWordsStayTheSame() throws {
        let day = try Day()
        let first = Day.row("Ada", "Needs you", state: "needs-you")
        day.hear(first)
        day.pass(2)
        let ada = try #require(day["Ada"])
        let hop = try #require(ada.face)
        #expect(hop.motion == "bounce")
        day.hear(first)
        day.pass(3)
        #expect(ada.face == hop)
        day.hear(Day.row("Ada", "Needs you", state: "needs-you", step: 6000))
        day.pass(1)
        #expect(ada.face?.motion == "bounce" && ada.face?.run != hop.run)
    }

    /// The card of a tour stands beside it, and you are about to press that: it goes nowhere, though it needs you, and its words stay.
    @Test func whomSomethingStandsBesideHoldsStill() throws {
        let day = try Day()
        day.pointer = CGPoint(x: 500, y: 500)
        day.hear(Day.row("Ada"))
        day.cursors.say("It is done. Shall I go on?", by: "present:Ada", now: day.now)
        day.pass(2)
        let ada = try #require(day["Ada"]), there = ada.place.tip
        day.cursors.keep("present:Ada", still: true)
        day.hear(Day.row("Ada", "Needs you", state: "needs-you", kind: "ask", step: 1))
        for _ in 0..<30 {
            day.pass(1)
            #expect(ada.place.tip == there && ada.says != nil)
        }
        day.cursors.keep(nil)
        day.pass(1)
        #expect(ada.says == nil)
        // Without that it comes to you.
        day.hear(Day.row("Ada", "Needs you again", state: "needs-you", kind: "ask", step: 40000))
        day.pass(3)
        #expect(ada.place.tip != there)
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
        #expect(day.cursors.aim(ada.id, at: CGPoint(x: 400, y: 300), touching: false, now: day.now))
        day.pass(0.5)
        #expect(out.count > 1 && out.last?.did == nil && out.last?.tip != CGPoint(x: 400, y: 300))
        day.act("Ada", 400, 300)
        day.pass(1.5)
        #expect(zip(out, out.dropFirst()).allSatisfy { $0 != $1 })
        #expect(out.count <= 122 && out.last?.tip == CGPoint(x: 400, y: 300) && out.last?.did == .init(what: "clicks", run: 1))
        // On their screen it clicks too.
        let there = try Day([])
        for cursor in out {
            var cursor = cursor
            cursor.whose = "sam"
            there.cursors.show(cursor, now: there.now)
            there.pass(1.0 / 60)
        }
        there.pass(0.5)
        #expect(there.cursors.shown.first?.clicks == 1 && there.cursors.shown.first?.place.tip == CGPoint(x: 400, y: 300))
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

    /// You read a menu, and nothing lies over it. A cursor lies under it, as a window does, and your click there is the menu's. Only who
    /// opened that menu, or works in it, stands over it. Set XDIVE_CURSOR_PICTURES to a folder to look at it.
    @Test func cursorsLieUnderAnOpenMenu() async throws {
        let day = try Day(), whole = Self.screen.bounds
        day.hear(Day.row("Ada"), Day.row("Neon", "Running tests"))
        day.pass(1)
        let ada = try #require(day["Ada"]), neon = try #require(day["Neon"])
        let card = ada.cardFrame(Self.look), menu = CGRect(x: card.minX - 30, y: card.minY - 30, width: 90, height: card.height + 28)
        let words = ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.3)).frame(width: menu.width, height: menu.height).offset(x: menu.minX, y: menu.minY)
            Text("Quit").foregroundStyle(.white).offset(x: menu.minX + 14, y: menu.minY + 12)
        }
        func host(_ view: some View) -> NSHostingView<AnyView> {
            let host = NSHostingView(rootView: AnyView(view.frame(width: whole.width, height: whole.height, alignment: .topLeading)))
            host.frame = whole
            return host
        }
        let live = LiveCursorsView(cursors: day.cursors, talk: ActorHoverGlanceState(), screen: whole), view = host(live)
        let window = NSWindow(contentRect: whole, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        func picture(of part: CGRect, _ view: NSView) throws -> NSBitmapImageRep {
            // AppKit counts up from the bottom, unless the view says otherwise.
            let there = view.isFlipped ? part : CGRect(x: part.minX, y: whole.height - part.maxY, width: part.width, height: part.height)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: there))
            view.cacheDisplay(in: there, to: image)
            return image
        }
        /// How many dots of the menu something of ours is drawn on, once that is as it should be, or after some seconds.
        func drawn(over part: CGRect = menu.insetBy(dx: 2, dy: 2), until isRight: (Int) -> Bool) async throws -> Int {
            var dots = -1
            for _ in 0 ..< 200 where !isRight(dots) {
                view.layoutSubtreeIfNeeded()
                let image = try picture(of: part, view)
                dots = (0 ..< image.pixelsHigh).reduce(0) { dots, y in dots + (0 ..< image.pixelsWide).count { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.02 } }
                try await Task.sleep(for: .milliseconds(20))
            }
            return dots
        }
        func menus(_ menus: [CGRect]) {
            var desk = Day.desk(Day.frame, [])
            desk.menus = menus
            day.cursors.saw(desk, now: day.now)
        }

        #expect(try await drawn { $0 > 200 } > 200, "without a menu it stands there")
        day.rest(on: ada)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        menus([menu])
        day.pass(0.1)
        #expect(day.cursors.takesClicks == nil, "your click is the menu's")
        #expect(try await drawn { $0 == 0 } == 0)
        #expect(!menu.contains(neon.place.tip) && neon.here, "who stands beside it stays")
        // Neon chooses something in it.
        day.act("Neon", menu.midX, menu.midY)
        day.pass(1.5)
        #expect(neon.place.isOver(menu) && !ada.place.isOver(menu))
        #expect(try await drawn { $0 > 200 } > 200)
        if let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"] {
            for (name, isOver) in [("over", true), ("under", false)] {
                if !isOver {
                    day.hear(Day.row("Ada"))
                    day.pass(9)
                }
                let all = host(ZStack(alignment: .topLeading) { Color(white: 0.9); words; live }), window = NSWindow(contentRect: whole, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = all
                defer { window.close() }
                try await Task.sleep(for: .seconds(1))
                let png = try #require(picture(of: menu.insetBy(dx: -90, dy: -60), all).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cursor-\(name)-a-menu.png"))
            }
        }
        menus([])
        day.pass(0.1)
        #expect(day.cursors.menus.isEmpty && !ada.place.isOver(menu))
    }

    /// An AI is often still at what it draws when you take it off. The button for that is there to be pressed, so the cursor isn't.
    @Test func aCursorGivesWayToTheButtonOnADrawing() throws {
        let day = try Day()
        day.hear(Day.row("Ada"), Day.row("Neon", "Running tests"))
        day.pass(1)
        let ada = try #require(day["Ada"]), neon = try #require(day["Neon"])
        day.rest(on: ada)
        #expect(day.cursors.takesClicks?.contains(day.pointer) == true)
        day.cursors.inkButtons = [CGRect(x: day.pointer.x - 14, y: day.pointer.y - 14, width: 28, height: 28)]
        day.pass(0.1)
        #expect(ada.place.givesWay && !neon.place.givesWay)
        #expect(day.cursors.takesClicks == nil, "your click is the button's")
        day.cursors.inkButtons = []
        day.pass(0.1)
        #expect(!ada.place.givesWay, "it's back once the button is gone")
    }

    /// Set XDIVE_CURSOR_PICTURES to a folder to look at them with the real faces.
    @Test func itDrawsInBothLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"]
        for scheme in [ColorScheme.light, .dark] {
            let day = try Day(["Ada", "Neon", "Kai", "Mila"])
            day.hear(Day.row("Ada", same: "x"), Day.row("Neon", "Running tests", same: "x"), Day.row("Kai", "Needs you", state: "needs-you"), Day.row("Mila"))
            day.pass(1)
            day.cursors.say("Hi Sam! I’m Mila. I just looked through the landing page with you, and the second heading is still the old one.", by: "chat-Mila", now: day.now)
            let view = ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(day.cursors.shown) { cursor in
                    LiveCursorFigure(cursor: cursor, chosen: cursor.name == "Kai")
                        .offset(x: 20, y: 10 + CGFloat(day.cursors.shown.firstIndex { $0.id == cursor.id } ?? 0) * 76)
                }
            }
            .frame(width: 340, height: 360)
            .background(scheme == .dark ? Color(white: 0.09) : Color(white: 0.92))
            .environment(\.colorScheme, scheme)
            // Drawn in a window that is never shown: a cursor holds a piece of AppKit that takes your click.
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 360)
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
