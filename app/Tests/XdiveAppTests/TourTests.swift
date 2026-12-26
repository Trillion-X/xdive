import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

/// A tour lights one thing, flies there, says it, and presses it for the person. It goes on when something really happened.
@Suite(.serialized) @MainActor struct TourTests {
    private let look: TourLook = MacLook.current.rows()
    private static let popover = "screen:xdive/menu-bar-popover"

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
        /// A press takes a moment of real time.
        func until(_ isTrue: () -> Bool) async throws {
            for _ in 0..<200 where !isTrue() { try await Task.sleep(for: .milliseconds(10)) }
            try #require(isTrue())
        }
    }

    // MARK: One step after the other

    @Test func itFliesThereSaysItAndPressesItOnce() async throws {
        let run = Run([Self.icon, Self.done])
        run.world.onPress = { _ in run.world.facts["open"] = .screens([Self.popover]) }
        try await run.begin()
        #expect(run.pointer.card == nil || Theme.Motion.reduce, "first there, then the words")
        await run.pass(2)
        #expect(run.pointer.card?.title == "This is icon." && run.pointer.card?.press == look.words.show && run.pointer.card?.later == look.words.stop)
        #expect(run.guide.light == .init(isDark: true, thing: run.world.icon.map { LitThing($0, corner: 6) }), "the light has the shape of the thing, not a box around it")
        #expect(run.world.did.isEmpty, "they read first what will happen")
        await run.pass(3)
        try await run.until { run.world.did == ["press xdive"] }
        await run.pass(3)
        #expect(run.guide.step?.id == "done" && run.world.did == ["press xdive"])
        #expect(run.pointer.card?.press == look.words.done && run.pointer.card?.later == nil)
        run.guide.press()
        await run.pass(0.2)
        #expect(run.ended == 1 && run.guide.step == nil && run.pointer.card == nil && run.guide.light == .init())
    }

    @Test func showMeDoesItAtOnce() async throws {
        let run = Run([Self.icon])
        try await run.begin()
        await run.pass(1.5)
        run.guide.press()
        await run.pass(0.8)
        try await run.until { run.world.did == ["press xdive"] }
    }

    @Test func whatTheyPressThemselvesIsNotPressedAgain() async throws {
        let run = Run([Self.icon, Self.done])
        try await run.begin()
        await run.pass(1.5)
        run.world.facts["open"] = .screens([Self.popover])
        await run.pass(4)
        #expect(run.guide.step?.id == "done" && run.world.did.isEmpty)
    }

    @Test func aPressThatDidNothingEndsNoStep() async throws {
        let run = Run([Self.icon, Self.done])
        try await run.begin()
        await run.pass(5)
        try await run.until { !run.world.did.isEmpty }
        await run.pass(look.seconds.waits + 6)
        #expect(run.guide.step?.id == "icon" && run.world.did == ["press xdive"])
        #expect(!run.guide.light.isDark && run.pointer.card?.press == look.words.go_on, "it is their turn: they see everything, and can go on")
        run.guide.press()
        await run.pass(0.2)
        #expect(run.guide.step?.id == "done")
    }

    @Test func itWritesFirstAndThenSpeaks() async throws {
        let run = Run([Self.ask])
        let field = CGRect(x: 1000, y: 400, width: 240, height: 30), box = CGRect(x: 990, y: 380, width: 270, height: 90), window = LitThing(CGRect(x: 970, y: 190, width: 310, height: 296), corner: 14)
        (run.world.places["Message "], run.world.shapes["Message "], run.world.windows["Message "]) = (field, LitThing(box, corner: 12), window)
        try await run.begin()
        await run.pass(1.5)
        try await run.until { run.world.did == ["write Hi"] }
        await run.pass(1.5)
        #expect(run.pointer.card?.title == "This is ask." && run.pointer.card?.press == nil, "sending it is theirs")
        run.pointer.cardSize = CGSize(width: 250, height: 110)
        #expect(run.pointer.lit.map { !$0.frame.intersects(box) } == true, "its card covers nothing of the box the field stands in")
        #expect(run.guide.light.thing == window, "the small window it is in is in the light, and not half of it")
        run.world.facts["wrote_to"] = .number(1)
        await run.pass(0.3)
        #expect(run.ended == 1)
    }

    // MARK: When something is different

    @Test func whatIsClosedIsOpenedOnceAndWhatIsntThereIsSaid() async throws {
        let run = Run([Self.ask, Self.done])
        try await run.begin()
        await run.pass(look.seconds.finds - 0.5)
        #expect(run.world.did == ["open \(Self.popover)"])
        await run.pass(2)
        #expect(run.pointer.card?.title == look.words.missing && run.guide.light.thing == nil)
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
        await run.pass(2)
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
        #expect(run.guide.step?.id == "done" && run.pointer.card?.id == "done" && run.pointer.glide.target != before)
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
        #expect(run.pointer.card?.id == "read")
    }

    @Test func escEndsItAtOnce() async throws {
        let run = Run([Self.icon])
        try await run.begin()
        await run.pass(1.5)
        run.guide.stop()
        #expect(run.ended == 1 && run.pointer.card == nil && run.guide.light == .init())
        await run.pass(5)
        #expect(run.world.did == ["stop"])
    }

    @Test func whoListensToTheirMacPressesEverythingThemselves() async throws {
        let run = Run([Self.icon])
        run.world.isListening = true
        try await run.begin()
        await run.pass(8)
        #expect(run.world.did.isEmpty && run.pointer.card?.press == look.words.show)
        run.guide.press()
        await run.pass(0.8)
        try await run.until { run.world.did == ["press xdive"] }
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
        try await run.begin()
        await run.pass(2)
        #expect(run.pointer.card?.title == "This is icon." && screens[1].free.contains(run.pointer.glide.current), "\(run.pointer.glide.current)")
        #expect(screens[1].free.contains(run.pointer.home), "where it lives, too")
        run.world.facts["open"] = .screens([Self.popover])
        await run.pass(2)
        #expect(run.guide.step?.id == "done" && screens[1].free.contains(run.pointer.glide.current), "and what means no place is said in its middle")
    }

    /// A step about keys means no thing: the light falls on the words, and is gone the moment somebody tries the keys.
    @Test func whoTriesTheKeysSeesTheirScreen() async throws {
        let run = Run([Self.step("room", ["keys": "room"], ends: Self.fact("was_in_the_room", ["at_least": 1]))])
        try await run.begin()
        await run.pass(1.5)
        run.pointer.cardSize = CGSize(width: 320, height: 130)
        let lit = try #require(run.guide.light.thing)
        #expect(run.guide.light.isDark && lit.frame.size == run.pointer.cardSize && abs(lit.frame.minX - run.pointer.glide.current.x) < 60, "it means no thing, so the light is on its words")
        #expect(run.pointer.card?.keys.count == 3 && run.pointer.card?.held.isEmpty == true)
        run.world.held = [.control]
        await run.pass(0.1)
        #expect(!run.guide.light.isDark && run.pointer.card?.held.count == 1)
        run.world.held = []
        await run.pass(look.seconds.reads + 3)
        #expect(!run.guide.light.isDark, "they have read it: now it is their turn")
    }

    // MARK: What it shows first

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
        #expect(run.guide.light.thing?.frame.contains(Self.photo.rect) == true && run.pointer.card == nil, "the light is on it, and nothing is said yet")
        await run.pass(look.seconds.circles + 0.1)
        try await run.until { hand.rings.map(\.thing) == [Self.photo] }
        await run.pass(1)
        let card = try #require(run.pointer.card)
        #expect(card.title == "This is circle." && card.keys.count == 2 && run.guide.light.isDark && hand.rings.count == 1)
        run.pointer.cardSize = CGSize(width: 320, height: 130)
        #expect(run.pointer.lit.map { !$0.frame.intersects(Self.photo.rect) } == true, "its words lie beside it")
        await run.pass(look.seconds.reads + 3)
        #expect(!run.guide.light.isDark && run.pointer.card != nil, "they have read it: now it is their turn")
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
        #expect(run.pointer.isDrawing && run.pointer.card == nil)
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
            await run.pass(1.5)
            #expect(run.pointer.card?.title == "This is circle." && circled == 0)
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
        #expect(run.pointer.card?.note == "Juno made this tour.")
        run.guide.press()
        await run.pass(1.5)
        #expect(run.guide.step?.id == "done" && run.pointer.card?.note == nil)
    }

    // MARK: Its light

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

    private static func rows() throws -> [[String: Any]] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../crates/xdive-daemon/read-data/tours.json").standardizedFileURL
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
                let card = try #require(run.pointer.card, "\(read.id)")
                #expect(card.title == read.title && (read.keys == nil) == card.keys.isEmpty)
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
        let state = AppState(store: store), cursors = state.overlay.cursors, world = TourInApp(state: state, icon: { nil }, click: {}, popover: { nil }, room: { nil }) { _ in }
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
        let state = AppState(store: store), host = AppWindows.host(Self.popover) { PopoverView(state: state).frame(width: PopoverView.fixedWidth) }
        state.actors = [ActorSeen(id: "live:1", name: "Ada", voice: nil, working_on: nil, speaking: false, provider: "claude-code", on_call: true)]
        let window = NSWindow(contentViewController: host), controls = OwnControls(), was = OwnControls.isOpen
        window.isReleasedWhenClosed = false
        OwnControls.isOpen = { $0 === window }
        defer { OwnControls.isOpen = was }
        try await withAScreenReader {
            try await settle(window, 8)
            #expect(OwnControls.open.contains(Self.popover) && !OwnControls.open.contains("screen:xdive/add-peer"))
            let whole = try #require(OwnControls.frame(of: Self.popover)), mouse = NSEvent.mouseLocation
            for name in ["Peers in room", "Message ", "Add peer", "Invite anyone to this room"] {
                let isField = TourWords.isField(name, on: Self.popover), frame = try #require(controls.find(name, isField: isField, on: Self.popover)?.frame, "\(name) isn't there")
                #expect(whole.insetBy(dx: -2, dy: -2).contains(frame) && isField == (name == "Message "), "\(name) at \(frame) in \(whole)")
            }
            #expect(controls.find("Nobody", on: Self.popover) == nil)
            try #require(controls.find("Add peer", on: Self.popover)).press()
            try await settle(window, 12)
            #expect(OwnControls.open.contains("screen:xdive/add-peer") && OwnControls.frame(of: "screen:xdive/add-peer") != nil)
            #expect(NSEvent.mouseLocation == mouse, "their pointer stays where it is")
            let field = try #require(controls.find("Message ", isField: true, on: Self.popover))
            await controls.write("Hello", into: field, each: .milliseconds(1))
            #expect((window.firstResponder as? NSTextView)?.string == "Hello")
            await controls.write("Other", into: field, each: .milliseconds(1))
            #expect((window.firstResponder as? NSTextView)?.string == "Hello", "what stands there already is theirs")
        }
    }

    @Test func theCursorPressesOnlyWhatTheListAllows() {
        func may(_ screen: String, _ query: String?) -> Tour.Act.Does? { TourWords.cursorMay(Tour.Target(from: .words, screen: screen, query: query)) }
        #expect(may("menu-bar", "xdive") == .press && may(Self.popover, "Message ") == .type)
        #expect(may("screen:xdive/invite-popover", "Send link and share your screen") == nil && may("screen:xdive/add-peer", nil) == nil && may(Self.popover, "Quit") == nil)
    }
}
