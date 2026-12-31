import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// A tour lights one thing, flies there, presses it for the person, and says in big words what came of that. It goes on when something
/// really happened.
@Suite(.serialized) @MainActor struct TourTests {
    private let look: TourLook = MacLook.current.rows()
    private static let popover = "screen:xdive/menu-bar-popover"
    private static let controls = "screen:xdive/controls-popover"

    private static func step(_ id: String, _ more: [String: Any], ends: [String: Any]) -> [String: Any] {
        ["id": id, "title": "This is \(id).", "advance_condition": ends].merging(more) { $1 }
    }
    private static func fact(_ id: String, _ asks: [String: Any]) -> [String: Any] { ["op": "owner-readback", "args": asks.merging(["readback_ref": id]) { $1 }] }
    private static let click: [String: Any] = ["op": "tap-next"]
    private static let icon = step("icon", ["body": "I’ll open it for you.", "target_ref": ["from": "words", "in": "menu-bar", "query": "xdive"], "act": ["do": "press"]], ends: fact("open", ["required_values_present": [popover]]))
    private static let ask = step("ask", ["target_ref": ["from": "words", "in": popover, "query": "Message "], "act": ["do": "type", "text": "Hi"]], ends: fact("wrote_to", ["at_least": 1]))
    private static let done = step("done", [:], ends: click)

    /// A tour that has just begun, and time that passes for it.
    @MainActor private final class Run {
        let world: SampleTour, pointer: GuideCursor, guide: TourGuide
        var now = 0.0, ended = 0, onFrame: () -> Void = {}

        init(_ steps: [[String: Any]], by: String? = nil) {
            world = SampleTour([["id": "tour:one", "title": "One", "steps": steps].merging(by.map { ["by": $0] } ?? [:]) { $1 }])
            pointer = GuideCursor(on: world)
            guide = TourGuide(world: world, pointer: pointer)
            pointer.begin(now: 0)
            guide.onEnd = { [weak self] in self?.ended += 1 }
        }

        /// What it says now: big on the stage in the dark, by day at its cursor. Never both.
        var said: GuideCard? {
            #expect(guide.stage.says == nil || pointer.card == nil)
            return guide.stage.says ?? pointer.card
        }

        func begin() async throws { #expect(await guide.start(try #require(world.first), now: 0) == nil) }

        /// The app looks, the cursor flies, and what the service says comes in between.
        func pass(_ seconds: Double) async {
            let end = now + seconds
            while now < end {
                now += 1 / 30
                _ = guide.look(now: now)
                _ = pointer.fly(by: 1 / 30, now: now)
                onFrame()
                for _ in 0..<6 { await Task.yield() }
            }
        }
        /// Until its finger goes down. A press takes a moment of real time, and none of the tour's passes in that, however busy the Mac is.
        func presses() async throws {
            for _ in 0..<200 where pointer.clicks == 0 { await pass(1 / 30) }
            try await until { !world.did.isEmpty }
        }
        func until(_ isTrue: () -> Bool) async throws {
            for _ in 0..<200 where !isTrue() { try await Task.sleep(for: .milliseconds(10)) }
            try #require(isTrue())
        }
    }

    // MARK: One step after the other

    /// It doesn't announce what it will do. It does it, the light goes on to what came of that, and then a few big words say what it was.
    @Test func itPressesItOnceShowsWhatCameOfThatAndThenSpeaks() async throws {
        let run = Run([Self.icon, Self.done]), opened = LitThing(CGRect(x: 960, y: 50, width: 460, height: 370), corner: 14)
        var pressed = 0
        run.guide.onPress = { _ in pressed += 1 }
        run.world.onPress = { _ in
            // The box they write in is a screen of its own in there, and comes first in the list.
            run.world.facts["open"] = .screens(["screen:xdive/a-part-of-it", Self.popover])
            run.world.places["screen:xdive/a-part-of-it"] = CGRect(x: 980, y: 300, width: 420, height: 80)
            (run.world.places[Self.popover], run.world.shapes[Self.popover]) = (opened.frame, opened)
        }
        try await run.begin()
        #expect(run.said == nil && run.guide.light == .init(isDark: true, thing: run.world.icon.map { LitThing($0, corner: 6) }), "the light has the shape of the thing, not a box around it")
        try await run.presses()
        await run.pass(0.1)
        #expect(run.guide.light.thing == opened && run.said == nil && pressed == 1, "first they see what opened, all of it")
        await run.pass(1.5)
        #expect(run.guide.stage.says?.title == "This is icon." && run.guide.stage.says?.press == nil && run.guide.stage.says?.later == look.words.stop && run.pointer.card == nil)
        #expect(!run.guide.stage.places.words.intersects(opened.frame) && run.guide.step?.id == "icon", "and it waits until that is read")
        await run.pass(look.seconds.reads + 1.5)
        #expect(run.guide.step?.id == "done" && run.world.did == ["press xdive"])
        #expect(run.said?.press == look.words.done && run.said?.later == nil)
        run.guide.press()
        await run.pass(0.2)
        #expect(run.ended == 1 && run.guide.step == nil && run.said == nil && run.guide.light == .init())
    }

    /// Somebody presses what has just opened away again while they still read about it. It was there, and so the tour goes on.
    @Test func whatItOpenedCountsWhateverBecomesOfIt() async throws {
        let run = Run([Self.icon, Self.done])
        run.world.onPress = { _ in run.world.facts["open"] = .screens([Self.popover]) }
        try await run.begin()
        try await run.presses()
        await run.pass(0.2)
        run.world.facts["open"] = .screens([])
        await run.pass(look.seconds.brings + look.seconds.reads + 2)
        #expect(run.guide.step?.id == "done" && run.world.did == ["press xdive"])
    }

    @Test func whatTheyPressThemselvesIsNotPressedAgain() async throws {
        let run = Run([Self.icon, Self.done])
        try await run.begin()
        await run.pass(0.3)
        run.world.facts["open"] = .screens([Self.popover])
        await run.pass(4)
        #expect(run.guide.step?.id == "done" && run.world.did.isEmpty)
    }

    /// The words belong to what is lit. They go with it, so nobody reads the last thing while the next one happens.
    @Test func whatWasSaidGoesWithWhatItWasAbout() async throws {
        let run = Run([Self.done, Self.ask])
        run.world.places["Message "] = CGRect(x: 1000, y: 400, width: 240, height: 30)
        try await run.begin()
        await run.pass(2)
        #expect(run.said?.title == "This is done.")
        run.guide.press()
        await run.pass(0.1)
        #expect(run.guide.step?.id == "ask" && run.said == nil)
    }

    @Test func aPressThatDidNothingEndsNoStep() async throws {
        let run = Run([Self.icon, Self.done])
        try await run.begin()
        try await run.presses()
        await run.pass(look.seconds.brings + 1)
        #expect(run.guide.stage.says?.title == "This is icon." && run.guide.light.isDark, "nothing came, so it says it all the same")
        await run.pass(look.seconds.reads + look.seconds.waits + 2)
        #expect(run.guide.step?.id == "icon" && run.world.did == ["press xdive"])
        #expect(!run.guide.light.isDark && run.guide.stage.says == nil && run.pointer.card?.press == look.words.go_on, "it is their turn: they see everything, and can go on")
        run.guide.press()
        await run.pass(0.2)
        #expect(run.guide.step?.id == "done")
    }

    @Test func itWritesFirstAndThenSpeaks() async throws {
        let run = Run([Self.ask])
        let field = CGRect(x: 1000, y: 400, width: 240, height: 30), box = LitThing(CGRect(x: 990, y: 380, width: 270, height: 90), corner: 12), window = LitThing(CGRect(x: 970, y: 190, width: 310, height: 296), corner: 14)
        (run.world.places["Message "], run.world.shapes["Message "], run.world.windows["Message "]) = (field, box, window)
        try await run.begin()
        try await run.presses()
        #expect(run.said == nil && run.world.did == ["write Hi"])
        await run.pass(1.5)
        #expect(run.guide.stage.says?.title == "This is ask." && run.guide.stage.says?.press == nil, "sending it is theirs")
        #expect(run.guide.light.thing == box && !box.frame.contains(run.pointer.glide.current), "the light is on the box they write in, and nothing covers that")
        #expect(!run.guide.stage.places.words.intersects(window.frame), "nor the small window it is in")
        await run.pass(look.seconds.reads + look.seconds.waits + 2)
        run.pointer.cardSize = CGSize(width: 250, height: 110)
        #expect(run.pointer.card?.title == "This is ask." && run.pointer.lit.map { !$0.frame.intersects(box.frame) } == true, "by day the small card stands beside it")
        run.world.facts["wrote_to"] = .number(1)
        await run.pass(0.3)
        #expect(run.ended == 1)
    }

    /// Whoever a step is about may go while it is still read.
    @Test func theNameStaysWhenTheyHaveJustGone() async throws {
        let run = Run([Self.step("answer", ["title": "{who} is on it.", "body": "Click {who} to write back.", "target_ref": ["from": "cursor", "query": "anyone"]], ends: Self.click), Self.step("next", ["title": "{who} is here."], ends: Self.click)])
        run.world.places["anyone"] = CGRect(x: 300, y: 400, width: 160, height: 50)
        try await run.begin()
        await run.pass(2)
        #expect(run.said?.title == "Juno is on it." && run.said?.text == "Click Juno to write back.")
        run.world.who = nil
        await run.pass(1)
        #expect(run.said?.title == "Juno is on it.")
        run.guide.press()
        await run.pass(2)
        #expect(run.said?.title == "Your AI is here.", "and nobody is called by the name of somebody else")
    }

    // MARK: When something is different

    @Test func whatIsClosedIsOpenedOnceAndWhatIsntThereIsSaid() async throws {
        let run = Run([Self.ask, Self.done])
        try await run.begin()
        await run.pass(look.seconds.finds - 0.5)
        #expect(run.world.did == ["open \(Self.popover)"])
        await run.pass(2)
        #expect(run.said?.title == look.words.missing && run.guide.light.thing == nil)
        run.guide.press()
        await run.pass(1)
        #expect(run.guide.step?.id == "done" && run.world.did == ["open \(Self.popover)"], "nothing else is pressed instead")
    }

    private static let read = step("read", ["target_ref": ["from": "cursor", "query": "anyone"]], ends: click)

    /// Their pointer is on the card, to press it. It stays, however what it stands beside moves or gets smaller, and goes along when they left.
    @Test func theCardNeverFliesAwayUnderTheirPointer() async throws {
        let run = Run([Self.read, Self.done])
        run.world.places["anyone"] = CGRect(x: 300, y: 400, width: 260, height: 90)
        try await run.begin()
        await run.pass(look.seconds.reads + look.seconds.waits + 3)  // it is day, and their turn
        run.pointer.cardSize = CGSize(width: 260, height: 96)
        let card = try #require(run.pointer.lit?.frame), there = run.pointer.glide.target
        run.world.hand = CGPoint(x: card.midX, y: card.midY)
        run.world.places["anyone"] = CGRect(x: 700, y: 640, width: 60, height: 40)
        await run.pass(2)
        #expect(run.pointer.card?.id == "read" && run.pointer.glide.target == there)
        run.world.hand = .zero
        await run.pass(2)
        #expect(run.pointer.card?.id == "read" && run.pointer.glide.target != there)
        // The next step comes wherever their pointer is.
        run.world.hand = run.pointer.lit.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let before = run.pointer.glide.target
        run.guide.press()
        await run.pass(2)
        #expect(run.guide.step?.id == "done" && run.said?.id == "done" && run.pointer.glide.target != before)
    }

    /// A cursor is alive and may bob a little: what stands beside it says its words all the same.
    @Test func whatBobsIsSpokenOf() async throws {
        let run = Run([Self.read])
        run.world.places["anyone"] = CGRect(x: 300, y: 400, width: 120, height: 40)
        try await run.begin()
        for at in 0..<40 {
            run.world.places["anyone"] = CGRect(x: 300, y: at % 2 == 0 ? 400 : 404, width: 120, height: 40)
            await run.pass(0.1)
        }
        #expect(run.said?.id == "read")
    }

    /// Also in the moment its finger goes down.
    @Test func escEndsItAtOnce() async throws {
        let run = Run([Self.icon])
        run.guide.onPress = { [weak guide = run.guide] _ in guide?.stop() }
        try await run.begin()
        for _ in 0..<200 where run.pointer.clicks == 0 { await run.pass(1 / 30) }
        #expect(run.pointer.clicks == 1 && run.ended == 1 && run.said == nil && run.guide.light == .init())
        try await Task.sleep(for: .milliseconds(300))
        await run.pass(5)
        #expect(run.world.did == ["stop"])
    }

    /// Also before there is a first step: the service answers, and nothing comes of it any more.
    @Test func escBeforeItBeginsEndsItToo() async throws {
        let run = Run([Self.icon]), tour = try #require(run.world.first)
        run.world.onAsk = { [weak guide = run.guide] in guide?.stop() }
        #expect(await run.guide.start(tour, now: 0) == nil)
        await run.pass(2)
        #expect(run.ended == 1 && run.guide.step == nil && run.said == nil && run.guide.light == .init() && run.world.did == ["stop"])
    }

    @Test func whoListensToTheirMacPressesEverythingThemselves() async throws {
        let run = Run([Self.icon])
        run.world.isListening = true
        try await run.begin()
        await run.pass(8)
        #expect(run.world.did.isEmpty && run.said?.press == look.words.show)
        run.guide.press()
        try await run.presses()
        await run.pass(look.seconds.brings + 1)
        #expect(run.said?.press == nil && run.world.did == ["press xdive"])
    }

    @Test func theDarkMakesRoomForAMenuOrAnotherApp() async throws {
        let run = Run([Self.icon])
        try await run.begin()
        await run.pass(1)
        run.world.isCovered = true
        #expect(run.guide.light == .init())
        run.world.isCovered = false
        #expect(run.guide.light.isDark)
    }

    /// The icon is in the menu bar, which nothing may cover. It belongs to its screen all the same, and there it all happens.
    @Test func onTheSecondScreenItStaysOnTheSecondScreen() async throws {
        let run = Run([Self.icon, Self.done]), wide = 1728.0
        let screens = [0, wide].map { GuideScreen(all: CGRect(x: $0, y: 0, width: wide, height: 1117), free: CGRect(x: $0, y: 33, width: wide, height: 1084)) }
        (run.world.screens, run.world.icon) = (screens, CGRect(x: wide + 1390, y: 4, width: 30, height: 24))
        func isThere() -> Bool { screens[1].all.contains(run.pointer.glide.current) && screens[1].all.contains(run.guide.stage.places.words) }
        run.world.onPress = { _ in run.world.facts["open"] = .screens([Self.popover]) }
        try await run.begin()
        try await run.presses()
        await run.pass(look.seconds.brings + 1)
        #expect(run.said?.title == "This is icon." && isThere(), "\(run.pointer.glide.current), \(run.guide.stage.places.words)")
        #expect(screens[1].free.contains(run.pointer.home), "where it lives, too")
        await run.pass(look.seconds.reads + 2)
        #expect(run.guide.step?.id == "done" && isThere(), "and what means no place is said in its middle")
    }

    // MARK: What it shows first

    private static let room = step("room", ["keys": "room"], ends: fact("was_in_the_room", ["at_least": 1]))

    /// Three keys on a card say nothing about a room. So they go down large, one after another, the room opens for a moment, and only
    /// then it is said what that was.
    @Test func itShowsThemTheRoomBeforeItIsTheirTurn() async throws {
        let run = Run([Self.room])
        var heard = 0
        run.guide.onPress = { _ in heard += 1 }
        try await run.begin()
        await run.pass(0.05)
        #expect(run.guide.stage.keys.count == 3 && run.guide.stage.down.isEmpty && run.said == nil)
        #expect(run.guide.light == .init(isDark: true) && run.guide.stage.places.lit == run.guide.stage.places.row, "it means no thing, so the lamp is on the keys")
        for _ in 0..<40 where run.world.did.isEmpty { await run.pass(0.1) }
        #expect(run.world.did == ["open the room"] && run.guide.stage.down.count == 3 && heard == 3 && run.said == nil)
        await run.pass(look.seconds.visits + 0.1)
        #expect(run.world.did == ["open the room", "close the room"] && run.guide.stage.down.isEmpty)
        await run.pass(1)
        #expect(run.guide.stage.says?.title == "This is room." && !run.guide.stage.places.words.intersects(run.guide.stage.places.row))
        await run.pass(look.seconds.reads + 1)
        #expect(!run.guide.light.isDark && run.guide.stage.says == nil && run.guide.stage.keys.isEmpty && run.pointer.card?.keys.count == 3, "they have read it: now it is their turn")
        run.world.held = [.control]
        await run.pass(0.1)
        #expect(run.pointer.card?.held.count == 1 && run.world.did.count == 2, "and it shows it once")
    }

    /// A busy Mac opens the room late. The time they are to see it for begins once it is there.
    @Test func aRoomThatComesLateIsSeenJustAsLong() async throws {
        let run = Run([Self.room])
        run.world.isLate = true
        try await run.begin()
        for _ in 0..<40 where run.world.did.isEmpty { await run.pass(0.1) }
        await run.pass(look.seconds.visits * 3)
        #expect(run.world.did == ["open the room"] && run.guide.stage.down.count == 3, "nobody has seen it yet, and the keys stay down")
        run.world.isLate = false
        await run.pass(look.seconds.visits - 0.3)
        #expect(run.world.did == ["open the room"])
        await run.pass(0.6)
        #expect(run.world.did == ["open the room", "close the room"] && run.guide.stage.down.isEmpty)
    }

    /// The step before ended by day, with its card at the cursor. The card goes with that step, the cursor comes to the big keys, and nothing
    /// is said while the room is open or still flies home.
    @Test func nothingIsSaidWhileItShowsThemTheRoom() async throws {
        guard !Theme.Motion.reduce else { return }
        let run = Run([Self.circle, Self.room]), both = ["open the room", "close the room"]
        (run.world.thing, run.world.flies) = (Self.photo, true)
        try await run.begin()
        for _ in 0..<200 where run.pointer.card == nil { await run.pass(0.1) }
        #expect(run.pointer.card?.id == "circle", "it is day, and their turn")
        var said: Set<String> = []
        run.onFrame = { [unowned run] in if run.guide.step?.id == "room", let card = run.said { said.insert(card.title) } }
        run.world.facts["circled"] = .number(1)
        for _ in 0..<60 where run.world.did.isEmpty { await run.pass(0.1) }
        let last = try #require(run.guide.stage.places.key(2, of: 3)), tip = run.pointer.glide.current
        #expect(last.insetBy(dx: -4, dy: -4).contains(tip), "it stands at the last of the keys: \(tip), \(last)")
        await run.pass(look.seconds.visits + 1)
        #expect(run.world.did == both && said.isEmpty, "it still flies home: \(said)")
        run.world.isVisit = false
        await run.pass(1)
        #expect(said == ["This is room."] && run.guide.stage.says != nil)
    }

    /// The dark is gone the moment somebody tries the keys, also in the middle of being shown them.
    @Test func whoTriesTheKeysSeesTheirScreen() async throws {
        let run = Run([Self.room])
        try await run.begin()
        await run.pass(0.3)
        run.world.held = [.control]
        await run.pass(0.1)
        #expect(!run.guide.light.isDark && run.guide.stage.keys.isEmpty)
        await run.pass(2)
        #expect(run.pointer.card?.keys.count == 3 && run.pointer.card?.held.count == 1 && run.world.did.isEmpty)
        run.world.held = []
        await run.pass(look.seconds.reads + 3)
        #expect(!run.guide.light.isDark)
    }

    private static let circle = step("circle", ["keys": "talk"], ends: fact("circled", ["at_least": 1]))
    private static let photo = HandThing(rect: CGRect(x: 620, y: 380, width: 96, height: 104), names: ["Beach.jpg"])

    /// What the stage draws while its cursor goes round something.
    private func ink(of run: Run) -> HandMarks {
        let hand = HandMarks()
        run.guide.onCircle = { hand.shows($0?.thing) }
        run.onFrame = { hand.step(pointer: run.pointer.glide.current, pressed: false, isOpen: false, now: run.now) }
        return hand
    }

    /// Nobody has to imagine how it is meant: xdive goes round something that is really there, and only then it speaks.
    @Test func itCirclesSomethingItselfBeforeItIsTheirTurn() async throws {
        guard !Theme.Motion.reduce else { return }
        let run = Run([Self.circle]), hand = ink(of: run)
        run.world.thing = Self.photo
        try await run.begin()
        for _ in 0..<40 where !hand.isHeld { await run.pass(0.1) }
        #expect(run.guide.light.thing?.frame.contains(Self.photo.rect) == true && run.guide.stage.down.count == 2 && run.said == nil, "it holds the keys, the light is on it, and nothing is said yet")
        await run.pass(look.seconds.circles + 0.1)
        try await run.until { hand.rings.map(\.thing) == [Self.photo] }
        await run.pass(1)
        #expect(run.guide.stage.says?.title == "This is circle." && run.guide.stage.keys.count == 2 && run.guide.stage.down.isEmpty && hand.rings.count == 1)
        let stage = run.guide.stage.places
        #expect(!stage.words.intersects(Self.photo.rect) && !stage.row.intersects(Self.photo.rect) && !stage.words.intersects(stage.row), "neither its words nor its keys lie on it")
        await run.pass(look.seconds.reads + 3)
        #expect(!run.guide.light.isDark && run.pointer.card?.keys.count == 2, "they have read it: now it is their turn")
        await run.pass(1)
        #expect(hand.rings.isEmpty && !hand.isHeld, "and the screen is theirs, without its ring")
    }

    @Test func whoIsQuickerThanItsExampleHasTheirTurnAtOnce() async throws {
        guard !Theme.Motion.reduce else { return }
        let run = Run([Self.circle]), hand = ink(of: run)
        run.world.thing = Self.photo
        try await run.begin()
        for _ in 0..<40 where !hand.isHeld { await run.pass(0.1) }
        await run.pass(0.5)
        #expect(run.pointer.isDrawing && run.said == nil)
        run.world.held = [.control, .option]
        await run.pass(0.1)
        #expect(!run.guide.light.isDark && !run.pointer.isDrawing && !hand.isHeld)
        await run.pass(2)
        #expect(run.pointer.card?.title == "This is circle." && run.pointer.card?.held.count == 2 && hand.rings.isEmpty)
    }

    /// An empty screen has nothing to go round, and who listens to their Mac doesn't see it.
    @Test func withoutAnExampleItOnlySaysIt() async throws {
        for (thing, listens) in [(nil, false), (Self.photo, true)] {
            let run = Run([Self.circle])
            var circled = 0
            run.guide.onCircle = { _ in circled += 1 }
            (run.world.thing, run.world.isListening) = (thing, listens)
            try await run.begin()
            await run.pass(3)
            #expect(run.said?.title == "This is circle." && circled == 0)
        }
    }

    @Test func aServiceThatIsGoneLeavesNobodyInTheDark() async throws {
        let run = Run([Self.icon])
        try await run.begin()
        run.world.answers = false
        await run.pass(1)
        #expect(run.ended == 1 && run.guide.light == .init())
        #expect(await run.guide.start(try #require(run.world.first)) != nil, "and says why it doesn't begin")
    }

    @Test func aTourOfAnAISaysOnceWhoMadeIt() async throws {
        let run = Run([Self.step("first", [:], ends: Self.click), Self.done], by: "Juno")
        try await run.begin()
        await run.pass(1.5)
        #expect(run.said?.note == "Juno made this tour.")
        run.guide.press()
        await run.pass(1.5)
        #expect(run.guide.step?.id == "done" && run.said?.id == "done" && run.said?.note == nil)
    }

    // MARK: Its light and its stage

    /// Wherever the lit thing is, the words and the keys stand beside it, and all of them on the screen.
    @Test(arguments: [CGSize(width: 1470, height: 956), CGSize(width: 1280, height: 800), CGSize(width: 2560, height: 1440)]) func nothingStandsOnWhatIsLit(size: CGSize) {
        let screen = CGRect(x: 100, y: 0, width: size.width, height: size.height), icon = CGPoint(x: screen.maxX - 292, y: 5)
        let things = [CGRect(origin: icon, size: CGSize(width: 30, height: 24)), CGRect(x: icon.x - 258, y: 34, width: 546, height: 250), CGRect(x: icon.x - 258, y: 34, width: 546, height: 620),
                      CGRect(x: screen.midX - 100, y: screen.midY - 30, width: 210, height: 60), CGRect(x: screen.minX + 60, y: screen.maxY - 260, width: 140, height: 150), CGRect(x: screen.maxX - 200, y: screen.maxY - 200, width: 140, height: 150)]
        for (at, thing) in things.enumerated() {
            for keys in [0, 2, 3] {
                var places = TourPlaces()
                places.go(on: screen, clearOf: thing, keys: keys, size: look.keys)
                #expect(screen.contains(places.words) && !places.words.intersects(thing), "\(at) with \(keys) keys: \(places.words)")
                guard keys > 0 else { #expect(places.row == .zero); continue }
                #expect(screen.contains(places.row) && !places.row.intersects(thing) && !places.row.intersects(places.words), "\(at) with \(keys) keys: \(places.row)")
                let last = places.key(keys - 1, of: keys)?.maxX ?? 0
                #expect(abs(last - places.row.maxX) < 0.01 && places.key(keys, of: keys) == nil)
            }
        }
        var places = TourPlaces()
        places.go(on: screen, clearOf: nil, keys: 0, size: look.keys)
        let stood = places.words
        places.go(on: screen, clearOf: things[3], keys: 0, size: look.keys)
        #expect(places.words == stood, "they stay where they are as long as nothing comes under them")
    }

    @Test func theLightRestsOnAThingAndGoesOnToTheNext() {
        let icon = LitThing(CGRect(x: 1180, y: 5, width: 30, height: 24), corner: 5), field = LitThing(CGRect(x: 900, y: 500, width: 240, height: 30), corner: 9)
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        var light = TourLight(look, isCalm: false), now = 0.0
        func pass(_ seconds: Double, _ goal: TourGuide.Light) { for _ in 0..<Int(seconds * 60) { now += 1 / 60; light.go(to: goal, by: 1 / 60, at: now) } }
        #expect(light.isGone && light.dark(at: 0).share == 0)
        pass(2, .init(isDark: true, thing: icon))
        let there = light.dark(at: now), lamp = light.picture(on: screen, at: now).light
        #expect(there.share > 0.99 && there.lit.count == 1 && abs(there.lit[0].frame.width - 30) < 0.5 && abs(there.lit[0].corner - 5) < 0.5, "it has the shape of the thing")
        #expect(abs(lamp.beam - look.beam) < 0.01 && lamp.dark == 0 && abs(lamp.on.x - icon.frame.midX) < 1, "the lamp only draws light over the dark there is")
        #expect(light.picture(on: screen.offsetBy(dx: 1470, dy: 0), at: now).light.beam == 0, "no lamp hangs over the other screen")
        pass(0.12, .init(isDark: true, thing: field))
        #expect((40...480).contains(light.dark(at: now).lit[0].frame.midY), "it goes there, and doesn't jump")
        pass(3, .init())
        #expect(light.isGone)
    }

    @Test func withReduceMotionNothingInItMoves() {
        let field = LitThing(CGRect(x: 900, y: 500, width: 240, height: 30), corner: 9), icon = LitThing(CGRect(x: 1180, y: 5, width: 30, height: 24), corner: 5)
        let screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        var light = TourLight(look, isCalm: true)
        for at in 1...60 {
            light.go(to: .init(isDark: true, thing: field), by: 1 / 60, at: Double(at) / 60)
            #expect(light.dark(at: Double(at) / 60).lit.first?.frame == field.frame)
        }
        let now = light.picture(on: screen, at: 1), later = light.picture(on: screen, at: 3)
        #expect(now.alive == later.alive && now.light.beam == 0)
        light.ring(from: .zero, far: 100, strong: 1, at: 4)
        #expect(light.picture(on: screen, at: 4.05).rings.isEmpty && light.dark(at: 4.05).lit[0].share < 0.6 && light.dark(at: 4.2).lit[0].share > 0.95, "what was pressed blinks once")
        light.go(to: .init(isDark: true, thing: icon), by: 1 / 60, at: 5)
        #expect(light.dark(at: 5).lit.map(\.frame) == [field.frame, icon.frame], "one goes out, and the other comes on")
    }

    // MARK: The rows

    fileprivate static func rows() throws -> [[String: Any]] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../crates/xdive-service/read-data/tours.json").standardizedFileURL
        return try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["tours"] as? [[String: Any]])
    }

    /// Set XDIVE_CURSOR_PICTURES to a folder to look at every card.
    @Test func everyTourThatComesWithXdiveCanBeReadAndFits() async throws {
        let folder = ProcessInfo.processInfo.environment["XDIVE_CURSOR_PICTURES"].map(URL.init(fileURLWithPath:)), rows = try Self.rows()
        #expect(rows.compactMap { Tour.read($0) as Tour? }.filter(\.followsTheFirstMinute).count == 1)
        for row in rows {
            for step in try #require(row["steps"] as? [[String: Any]]) {
                let read: Tour.Step = try #require(Tour.read(step)), run = Run([step])
                if let name = read.target?.query ?? read.target?.screen { run.world.places[name] = CGRect(x: 700, y: 300, width: 200, height: 40) }
                (run.world.facts["ais_here"], run.world.facts["hands"], run.world.isListening) = (.number(0), .yes(true), true)
                try await run.begin()
                guard run.guide.step != nil else { continue }  // true already on this made-up screen
                await run.pass(2)
                let title = read.title.replacingOccurrences(of: "{who}", with: "Juno"), says = try #require(run.guide.stage.says, "\(read.id)"), place = run.guide.stage.places.page.size
                let stage = try #require(draw(TourWordsView(guide: run.guide, isStill: true), .dark, place))
                #expect(says.title == title && isFreeAtItsEdges(stage), "\(read.id) doesn't fit on the stage")
                await run.pass(look.seconds.waits + 12)
                let card = try #require(run.pointer.card, "\(read.id)")
                #expect(card.title == title && (read.keys == nil) == card.keys.isEmpty)
                for scheme in [ColorScheme.light, .dark] {
                    let picture = try #require(draw(GuideView(guide: run.pointer), scheme, GuideView.size))
                    #expect(isFreeAtItsEdges(picture), "\(read.id) doesn't fit its window")
                    let name = "tour-\((row["id"] as? String ?? "").dropFirst(5))-\(read.id)-\(scheme == .dark ? "dark" : "light").png"
                    if let folder { try picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name)) }
                }
            }
        }
    }

    @Test func theListHearsWhatAnAIAddsAndWhatIsWrong() async throws {
        let rows = try Self.rows(), tours = Tours { _ in ["ok": true, "tours": rows, "problem": NSNull()] }
        await tours.refresh()
        #expect(tours.all.count == rows.count && tours.problem == nil && tours.first?.id == "tour:first-real-thing")
        tours.hear(["tours": rows + [["id": "tour:mine", "title": "Mine", "by": "Juno", "steps": [Self.done]]], "problem": "The tour “Old” is left out."])
        #expect(tours.all.last?.by == "Juno" && tours.problem == "The tour “Old” is left out.")
        tours.hear(nil)
        #expect(tours.all.count == rows.count + 1, "a service that says nothing empties no list")
    }

    // MARK: Who is here

    /// An AI that waits for you shows no cursor, and is in the room all the same: it isn't called once more. It comes out when a step is
    /// about its cursor.
    @Test func whoWaitsForYouIsHereAndComesOutWhenItIsAboutThem() throws {
        let suite = "ai.xdive.tests.tours.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite)), screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        defer { store.removePersistentDomain(forName: suite) }
        _ = NSApplication.shared
        let state = AppState(store: store), cursors = state.overlay.cursors, world = TourInApp(state: state, icon: { nil }, click: {}, popover: { nil }, room: { nil }) {}
        var now = BuddyModel.now
        func pass(_ seconds: Double, at pointer: CGPoint = CGPoint(x: 20, y: 900)) { for _ in 0..<Int(seconds * 60) { now += 1 / 60; cursors.step(pointer: pointer, now: now) } }
        #expect(world.facts["ais_here"] == .number(0))
        state.actors = [ActorSeen(id: "present:Juno", name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "claude", on_call: true, lifecycle: "idle_ready", sessionId: "chat-Juno")]
        cursors.saw(CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: []), now: now)
        pass(1)
        #expect(cursors.shown.isEmpty && world.facts["ais_here"] == .number(1))
        for who in ["anyone", "Juno"] {
            let target = Tour.Target(from: .cursor, query: who)
            #expect(world.place(of: target) == nil)
            pass(1)
            let rests = try #require(world.place(of: target), "\(who)")
            #expect(world.facts["ais_here"] == .number(1) && world.place(of: target) == rests)
            pass(1, at: CGPoint(x: 1000, y: 300))
            #expect(world.place(of: target) == rests, "what a step is about doesn't run away from the pointer that comes to press its card")
            world.begins()
            pass(1)
            #expect(cursors.shown.isEmpty)
        }
        #expect(world.place(of: Tour.Target(from: .cursor, query: "Nobody")) == nil)
        pass(1)
        #expect(cursors.shown.isEmpty)
    }

    // MARK: xdive's own controls

    /// Each thing in the popover a tour may point at is there under its name, once, and can be pressed without a mouse. Somebody who
    /// renames a button hears it here, and no tour stands before a thing that isn't there.
    @Test func whatATourPointsAtInThePopoverIsFoundAndPressed() async throws {
        let suite = "ai.xdive.tests.tours.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store), group = ScreenLookHoverPopoverGroup.xdive()
        state.status = .connected
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: nil, speaking: false, provider: "claude-code", on_call: true)]
        group.ordersPanelFront = false
        group.submenu.ordersPanelFront = false
        let host = AppWindows.host(Self.popover) { PopoverView(state: state, hoverGroup: group) }
        let window = NSWindow(contentViewController: host), controls = OwnControls(), was = OwnControls.isOpen
        window.isReleasedWhenClosed = false
        var panels: [NSWindow] = []
        OwnControls.isOpen = { candidate in candidate === window || panels.contains { $0 === candidate } }
        defer { group.dismissAll(); OwnControls.isOpen = was; window.close() }

        func openedFrom(_ parent: NSWindow) throws -> ScreenLookHoverPopoverPanel {
            let panel = try #require(NSApp.windows.compactMap { $0 as? ScreenLookHoverPopoverPanel }.first {
                !$0.ordersFront && $0.triggerScreenRect.intersects(parent.frame) && !panels.contains($0)
            })
            panels.append(panel)
            return panel
        }

        try await withAScreenReader {
            try await settle(window, 8)
            let add = "screen:xdive/add-peer", mouse = NSEvent.mouseLocation
            #expect(OwnControls.open.contains(Self.popover) && !OwnControls.open.contains(add))
            let whole = try #require(OwnControls.frame(of: Self.popover))
            for name in ["People", "Write to anyone", "Controls and settings"] {
                let frame = try #require(controls.find(name, on: Self.popover)?.frame)
                #expect(whole.insetBy(dx: -2, dy: -2).contains(frame), "\(name) at \(frame) in \(whole)")
            }
            #expect(controls.find("Message ", isField: true, on: Self.popover) == nil)
            #expect(controls.find("Add an AI", on: Self.popover) == nil)
            #expect(controls.find("Nobody", on: Self.popover) == nil)

            try #require(controls.find("People", on: Self.popover)).press()
            try #require(group.activeID == "people")
            let people = try openedFrom(window)
            try await settle(people, 8)
            let headings = labels(in: people.contentView)
            #expect(headings.contains("With you right now") && headings.contains("Bring into this moment"))

            try #require(controls.find("Controls and settings", on: Self.popover)).press()
            try #require(group.activeID == "controls")
            let card = try openedFrom(window)
            try await settle(card, 8)
            let rail = try #require(OwnControls.frame(of: Self.controls))
            for name in ["Screens", "Notifications", "Invite", "Rooms", "Shared files", "Voices & sounds", "Add an AI"] {
                let frame = try #require(controls.find(name, on: Self.controls)?.frame, "\(name) isn't in Controls")
                #expect(rail.insetBy(dx: -6, dy: -2).contains(frame), "a line reaches out to the card's edge")
            }
            try #require(controls.find("Add an AI", on: Self.controls)).press()
            try #require(group.submenu.activeID == "add")
            let launcher = try openedFrom(card)
            try await settle(launcher, 8)
            let box = try #require(OwnControls.shape(of: add)), addFrame = try #require(OwnControls.frame(of: add))
            #expect(OwnControls.open.contains(add) && addFrame.insetBy(dx: -2, dy: -2).contains(box.frame) && !rail.contains(box.frame),
                    "what a press opened is lit in its own shape: \(box)")
            try #require(controls.find("Write to anyone", on: Self.popover)).press()
            try await settle(window, 8)
            let fieldName = "Message "
            #expect(TourWords.isField(fieldName, on: Self.popover))
            let field = try #require(controls.find(fieldName, isField: true, on: Self.popover)), page = try #require(window.contentView)
            let expanded = try #require(OwnControls.frame(of: Self.popover)), fieldFrame = try #require(field.frame)
            #expect(expanded.insetBy(dx: -2, dy: -2).contains(fieldFrame))
            #expect(controls.find("Live", on: Self.popover) != nil)
            #expect(NSEvent.mouseLocation == mouse, "their pointer stays where it is")
            @MainActor func written() -> NSTextField? { views(NSTextField.self, in: page).first { !$0.stringValue.isEmpty } }
            // Another test's text field can take the focus (`keepsTheFocus`). The rest isn't written then, as with a person who went somewhere else.
            for _ in 0..<5 where written()?.stringValue != "Hello" {
                if let box = written(), window.makeFirstResponder(box), let editor = box.currentEditor() as? NSTextView {
                    editor.insertText("", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                }
                await controls.write("Hello", into: field, each: .milliseconds(1))
            }
            #expect(written()?.stringValue == "Hello")
            await controls.write("Other", into: field, each: .milliseconds(1))
            #expect(written()?.stringValue == "Hello", "what stands there already is theirs")
            // A busy Mac needs long for every change. Then it gets several letters at once, and the sentence is there just as soon.
            let filled = try #require(written())
            _ = window.makeFirstResponder(filled)
            let editor = try #require(filled.currentEditor() as? NSTextView), sentence = "Start this for me, I keep putting it off: "
            nonisolated(unsafe) var changes = 0
            let slow = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: editor, queue: nil) { _ in changes += 1; Thread.sleep(forTimeInterval: 0.06) }
            defer { NotificationCenter.default.removeObserver(slow) }
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            changes = 0
            await controls.write(sentence, into: field, each: .milliseconds(10))
            #expect(editor.string == sentence && changes > 1 && changes < sentence.count / 2, "\(changes) changes, \(editor.string)")
        }
    }

    /// An AI that leads somebody through xdive hears the names on the list and where they are. Each of them is there, so somebody who renames a
    /// button or a page hears it here, and nothing that somebody wrote ever gets out.
    @Test func anAIHearsTheNamesOnTheListAndNothingSomebodyWrote() async throws {
        let suite = "ai.xdive.tests.tours.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite)), secret = "Settings for the surprise party"
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store), pages = "screen:xdive/settings", navigation = SettingsNavigationState()
        state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: secret, speaking: false, provider: "claude-code", on_call: true)]
        state.recordCoordinatorMessage(id: "desk:1", role: "user", text: secret, partial: false, modality: "typed", timestamp: Date())
        state.status = .connected
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        let panel = NSWindow(contentViewController: AppWindows.host(Self.popover) {
            PopoverView(state: state, initialRoomChatExpanded: true).frame(width: PopoverView.fixedWidth)
        })
        let settings = NSWindow(contentViewController: AppWindows.host(pages) { SettingsView(state: state, navigation: navigation).frame(minWidth: 820, maxWidth: 820, minHeight: 600, maxHeight: .infinity) })
        settings.setContentSize(NSSize(width: 820, height: 900))
        let card = NSWindow(contentViewController: AppWindows.host(Self.controls) { PopoverView(state: state).controlsHoverPopoverView.frame(width: 300) })
        for window in [panel, card, settings] { window.isReleasedWhenClosed = false }
        // Whole on the screen, also on a small one: what lies outside it doesn't count as there.
        card.setFrameOrigin(NSPoint(x: 100, y: 100))
        /// The menu hangs from the top. It grows while its page is laid out, so it is put there again after each look.
        @MainActor func hang() { panel.setFrameTopLeftPoint(NSPoint(x: 100, y: (NSScreen.screens.first?.visibleFrame.maxY ?? 700) - 8)) }
        hang()
        let was = (OwnControls.isOpen, OwnControls.isInSight, OwnControls.icon)
        defer { (OwnControls.isOpen, OwnControls.isInSight, OwnControls.icon) = was }
        var controlsAreOpen = true, covered: NSWindow?
        OwnControls.isOpen = { $0 === settings || $0 === card && controlsAreOpen || $0 === panel }
        OwnControls.isInSight = { window, _ in window !== covered }
        OwnControls.icon = { NSScreen.screens.first.map { CGRect(x: $0.frame.maxX - 200, y: $0.frame.maxY - 24, width: 30, height: 24) } }

        let session = ClientSession(config: SessionConfig())
        var sent = [Envelope]()
        session.axTrusted = { false }  // what xdive says about itself needs nobody's permission
        @MainActor func told(_ app: String, by other: ClientSession? = nil) async throws -> AXResult {
            sent = []
            (other ?? session).connection.sentTap = { sent.append($0) }
            (other ?? session).answerAX(AXQuery(query_id: "q", app: app))
            while !sent.contains(where: { $0.type == EventType.axResult }) { try await Task.sleep(for: .milliseconds(5)) }
            return try #require(try sent.last { $0.type == EventType.axResult }?.payload(AXResult.self))
        }
        @MainActor func names(_ screens: Set<String>) -> Set<String> {
            Set(OwnThing.all.filter { screens.contains($0.in) }.compactMap { $0.query?.trimmingCharacters(in: .whitespaces) })
        }
        /// What of these isn't there yet. A busy Mac needs longer to draw a page, so this looks again until all of it is.
        @MainActor func missing(_ wanted: Set<String>) async throws -> Set<String> {
            var missing = wanted
            for _ in 0..<100 where !missing.isEmpty {
                OwnControls.wakes()
                for window in [panel, card, settings] { try await settle(window, 1) }
                hang()
                missing = wanted.subtracting(OwnControls.shown().compactMap { $0.thing.query?.trimmingCharacters(in: .whitespaces) })
            }
            return missing
        }
        let listed = names(["menu-bar", Self.popover, Self.controls, pages]).subtracting(["Copy the line"])  // that one is there while no AI is
        _ = try await missing(listed)
        let all = try await told("xdive"), there = Set(all.elements.compactMap(\.title))
        let began = ContinuousClock.now
        _ = OwnControls.shown()
        print("[own things] one look took \(ContinuousClock.now - began)")
        #expect(all.app == "xDive" && all.error == nil)
        #expect(listed.subtracting(there).isEmpty, "named in the list and not there. There: \(there.sorted()). The menu: \(panel.frame), the screens: \(NSScreen.screens.map(\.visibleFrame))")
        #expect(there.subtracting(listed.union(names([SettingsView.Pane.general.address]))).isEmpty, "there and not named in the list")
        #expect(all.elements.allSatisfy { $0.app == "xDive" && $0.help?.isEmpty == false && $0.w > 4 && $0.h > 4 })
        #expect(try !String(decoding: JSONEncoder().encode(all), as: UTF8.self).contains("surprise"), "what somebody wrote stays with them")
        #expect(try await told("no-such-app").elements.isEmpty)
        // An AI at its own desktop, or one that may only see one app, hears nothing of what is open here.
        for elsewhere in [{ $0.desktopID = "desk:1" }, { ($0.captureMode, $0.targetApp) = (.app, "xDive") }] as [(inout SessionConfig) -> Void] {
            var config = SessionConfig()
            elsewhere(&config)
            let other = ClientSession(config: config)
            other.axTrusted = { false }
            #expect(try await told("xDive", by: other).elements.isEmpty)
        }
        // Every row is on its page, also one that somebody only sees further down. Some are only there once they are seen, in one app, and once
        // the service has said how they may interrupt.
        settings.setContentSize(NSSize(width: 820, height: 2600))
        (state.consent, state.captureMode) = (Disclosure.Consent(accepted: Set(state.recipients)), .app)
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer()))
        for page in SettingsView.Pane.allCases where OwnThing.all.contains(where: { $0.in == page.address }) {
            navigation.open(page)
            let gone = try await missing(names([page.address]))
            #expect(gone.isEmpty, "\(gone) on the page \(page.rawValue)")
        }

        // It is circled where it is, and nobody but the person presses it.
        let screens = try #require(all.elements.first { $0.title == "Screens" }), mapping = Displays.mapping(for: session.ownDisplay)
        let spot = MarkSpotWire(x: Double(screens.x), y: Double(screens.y), w: Double(screens.w), h: Double(screens.h), table: all.table, n: screens.n)
        let sight = MarkSight(displays: [CGRect(x: 0, y: 0, width: 10_000, height: 10_000)])
        guard case .ok(let checked) = session.checkMarkSpot(session.markSource(spot, mapping), sight: sight), let look = checked.look else { Issue.record("it can't be circled"); return }
        let place = checked.rect
        #expect(abs(place.width - Double(screens.w) * session.ownDisplay.widthPt / Double(mapping.shotW)) < 2)
        // Whoever circles half of it gets that half.
        let half = MarkSpotWire(x: spot.x, y: spot.y, w: spot.w / 2, h: spot.h, table: spot.table, n: spot.n)
        guard case .ok(let halfChecked) = session.checkMarkSpot(session.markSource(half, mapping), sight: sight) else { Issue.record("half of it can't be circled"); return }
        let part = halfChecked.rect
        #expect(abs(part.width - place.width / 2) < 2 && abs(part.minX - place.minX) < 2)
        covered = card
        guard case .hidden = look() else { Issue.record("something lies over it"); return }
        #expect(try await told("xDive").elements.contains { $0.title == "Screens" } == false)
        (covered, controlsAreOpen) = (nil, false)
        guard case .gone = look() else { Issue.record("the panel is closed"); return }
        #expect(try await !told("xDive").elements.contains { $0.title == "Screens" })
    }

    /// Whoever has no AI here yet finds the way right where the AIs will be, and not at the end of a page of Settings. The tour's step
    /// finds it there too, also for somebody who said Later to "May your AIs see your screen?".
    @Test(arguments: [true, false]) func withNobodyHereThePopoverSaysHowTheyCome(hasSession: Bool) async throws {
        final class Kept: PasteboardWriting {
            var text = ""
            func write(_ text: String) -> Bool { self.text = text; return true }
        }
        let suite = "ai.xdive.tests.tours.\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: suite)), kept = Kept()
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store), host = AppWindows.host(Self.popover) { PopoverView(state: state).frame(width: PopoverView.fixedWidth) }
        (state.pasteboard, state.ensureBrain) = (kept, { _, done in done(.started) })
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }  // no real service is asked who is here
        if hasSession { state.status = .connected } else { state.connect() }
        #expect(state.session == nil && state.status == (hasSession ? .connected : .off) && !state.disclosureAccepted)
        let steps = try Self.rows().flatMap { $0["steps"] as? [[String: Any]] ?? [] }, step = try #require(steps.first { $0["id"] as? String == "call" })
        let call: Tour.Step = try #require(Tour.read(step)), line = try #require(call.target?.query), place = try #require(call.target?.screen)
        let window = NSWindow(contentViewController: host), controls = OwnControls(), was = OwnControls.isOpen
        window.isReleasedWhenClosed = false
        OwnControls.isOpen = { $0 === window }
        defer { OwnControls.isOpen = was }
        try await withAScreenReader {
            try await settle(window, 8)
            let button = try #require(controls.find(line, on: place)), frame = try #require(button.frame), whole = try #require(OwnControls.frame(of: Self.popover))
            #expect(whole.contains(frame) && OwnControls.around(frame).first.map { $0.frame.width > frame.width * 2 && $0.frame.height < whole.height / 2 } == true, "the light falls on the row it stands in")
            button.press()
            try await settle(window, 8)
            #expect(kept.text.contains("say \"Hi\"") && controls.find("Copied", on: Self.popover) != nil, "\(kept.text)")
            state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: nil, speaking: false, provider: "claude-code", on_call: true)]
            try await settle(window, 8)
            // The step after that is about the field, which is behind "Write to anyone": the tour opens it, and leaves it open.
            let ask: Tour.Step = try #require(Tour.read(try #require(steps.first { $0["id"] as? String == "ask" }))), field = try #require(ask.target)
            let world = TourInApp(state: state, icon: { nil }, click: {}, popover: { window }, room: { nil }) {}
            #expect(world.place(of: field) == nil)
            for _ in 0..<2 {
                world.open(field)
                for _ in 0..<40 where world.place(of: field) == nil { try await settle(window, 1) }
                #expect(world.place(of: field) != nil)
            }
            #expect(controls.find("Copied", on: Self.popover) == nil && controls.find("Message ", isField: true, on: Self.popover) != nil, "once somebody is here, one writes to them")
        }
    }

    @Test func theCursorPressesOnlyWhatTheListAllows() {
        func may(_ screen: String, _ query: String?) -> Tour.Act.Does? { TourWords.cursorMay(Tour.Target(from: .words, screen: screen, query: query)) }
        #expect(may("menu-bar", "xdive") == .press && may(Self.popover, "Message ") == .type)
        #expect(may(Self.popover, "Copy the line") == nil, "what they have copied is theirs")
        #expect(may("screen:xdive/invite-popover", "Send link and share your screen") == nil && may("screen:xdive/add-peer", nil) == nil && may(Self.popover, "Quit") == nil)
    }
}

extension EveryScreenPictures {
    @Test func tourKeys() async throws {
        for (index, tour) in try TourTests.rows().enumerated() {
            for (step, row) in (tour["steps"] as? [[String: Any]] ?? []).enumerated() where row["keys"] != nil {
                for (phase, time) in [("stage", nil), ("cursor", 14.0)] as [(String, Double?)] {
                    let name = "tour--\(index)-\(step)--\(phase)"
                    for dark in [false, true] where name.hasPrefix(Self.only) {
                        let image = await SampleTour.picture(tour, step: step, at: time, on: CGSize(width: 1470, height: 956), desk: nil, state: try state(), everybody: Self.eight, isDark: dark)
                        try write(NSBitmapImageRep(cgImage: try #require(image)), "\(name)--\(dark ? "dark" : "light")")
                    }
                }
            }
        }
    }
}
