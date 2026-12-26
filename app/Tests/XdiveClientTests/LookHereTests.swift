import CoreGraphics
import Foundation
import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

/// "Yo, look over here": who comes when you wave, what an AI hears of it, and when it goes again.
@MainActor
@Suite(.motion(reduced: false)) struct LookHereTests {
    private static let send = CGRect(x: 500, y: 300, width: 90, height: 32)
    private static let middle = CGPoint(x: 545, y: 316), corner = CGPoint(x: 590, y: 332)

    /// Your hand goes to and fro there, four times a second, and stops.
    private static func wave(at point: CGPoint, move: (CGPoint) -> Void) {
        for step in 0 ..< 48 {
            move(CGPoint(x: point.x + 60 * sin(Double(step) / 60 * 8 * .pi), y: point.y))
        }
        move(point)
    }

    /// AIs at work, one button, and your hand. Time only passes when a test says so.
    @MainActor private final class Desk {
        let day: LiveCursorsTests.Day
        let hand = HandMarks()
        let look: LookHere
        var told: [String] = []
        var isHeard = true, isAsking = false, isPenOut = false

        init(_ names: [String] = ["Ada", "Neon"]) throws {
            day = try .init(names)
            let button = HandThing(rect: LookHereTests.send, names: ["Send"], kind: "button", app: "Mail")
            hand.look = { loop, _, tell in await tell(loop.intersects(button.rect) ? button : HandThing(rect: loop, app: "Mail"), nil) }
            look = LookHere(cursors: day.cursors, hand: hand)
            look.tell = { [weak self] in
                self?.told.append($0.name)
                return self?.isHeard ?? true
            }
            day.cursors.hear(names.map { LiveCursorsTests.Day.row($0) }, now: day.now)
            pass(4)
        }
        func pass(_ seconds: Double) {
            for _ in 0 ..< max(1, Int((seconds * 60).rounded())) {
                day.now += 1.0 / 60
                day.cursors.step(pointer: day.pointer, pressed: day.pressed, now: day.now)
                hand.step(pointer: day.pointer, pressed: day.pressed, isOpen: isAsking, now: day.now)
                look.step(pointer: day.pointer, pressed: day.pressed, isAsking: isAsking, isPenOut: isPenOut, now: day.now)
            }
        }
        func wave(at point: CGPoint) {
            LookHereTests.wave(at: point) { pointer in
                day.pointer = pointer
                pass(1.0 / 60)
            }
        }
        /// What lies there is known a moment later, and who is told answers.
        func know() async {
            _ = await hand.saying("")
            for _ in 0 ..< 5 { await Task.yield() }
        }
        /// You take a cursor and carry it until its tip is on a point. Your button stays down.
        func carry(_ cursor: LiveCursor, to tip: CGPoint) {
            day.grab(cursor)
            let start = day.pointer, by = CGVector(dx: tip.x - cursor.place.tip.x, dy: tip.y - cursor.place.tip.y)
            for step in 1 ... 20 {
                day.pointer = CGPoint(x: start.x + by.dx * CGFloat(step) / 20, y: start.y + by.dy * CGFloat(step) / 20)
                pass(1.0 / 60)
            }
        }
        subscript(_ name: String) -> LiveCursor { day[name]! }
    }

    @Test func aWaveSendsWhatYouPointedAtWithoutADrawing() async throws {
        let overlay = OverlayController(), ada = LiveCursorsTests.Day.somebody("Ada")
        overlay.opensWindows = false
        overlay.hand.look = { loop, _, tell in await tell(HandThing(rect: loop, names: ["Send"]), nil) }
        overlay.hand.waved([Self.middle, Self.corner], at: Self.middle, around: Self.send.size)
        var sent = ""
        overlay.actorActions.onSendMessage = { actor, words in
            #expect(actor.id == ada.id)
            sent = words
            return true
        }
        let ok = await overlay.lookHere.tell?(ada)
        #expect(ok == true && sent.hasPrefix("Look over here!") && sent.contains("Send"))
    }

    @Test func theTripToTheFirstTurnIsNotPartOfTheWave() throws {
        let desk = try Desk([])
        desk.look.nameForFriends = { "Alex" }
        let spot = CGPoint(x: 1350, y: 850)
        desk.wave(at: spot)
        let box = try #require(desk.hand.rings.first?.thing.rect)
        #expect(abs(box.midX - spot.x) < 1 && abs(box.midY - spot.y) < 1)
    }

    @Test func aLookNeedsOneUnbrokenStay() async throws {
        let desk = try Desk()
        desk.wave(at: Self.middle)
        desk.pass(0.65)
        desk.day.pointer = CGPoint(x: 1300, y: 900)
        desk.pass(0.96)
        await desk.know()
        #expect(desk.told.isEmpty && desk.look.who != nil)
        desk.day.pointer = Self.middle
        desk.pass(1.4)
        await desk.know()
        #expect(desk.told.isEmpty)
        desk.pass(0.3)
        await desk.know()
        #expect(desk.told.count == 1)
    }

    @Test func writingOrHoldingTheKeyStartsTheWaitAgain() async throws {
        let desk = try Desk()
        desk.wave(at: Self.middle)
        desk.pass(1)
        desk.isAsking = true
        desk.pass(1)
        desk.isAsking = false
        desk.pass(1)
        await desk.know()
        #expect(desk.told.isEmpty)
        desk.hand.hold()
        desk.pass(1)
        desk.hand.drop()
        desk.pass(1)
        await desk.know()
        #expect(desk.told.isEmpty)
        desk.pass(0.7)
        await desk.know()
        #expect(desk.told.count == 1)
    }

    @Test func aLateFailureCannotDismissTheNextWaveToTheSameAI() async throws {
        let desk = try Desk(["Ada"])
        desk.look.tell = { [weak desk] actor in
            guard let desk else { return false }
            desk.told.append(actor.name)
            if desk.told.count == 1 {
                desk.wave(at: CGPoint(x: 1100, y: 600))
                return false
            }
            return true
        }
        desk.wave(at: Self.middle)
        desk.pass(2)
        await desk.know()
        desk.pass(2)
        await desk.know()
        #expect(desk.told == ["Ada", "Ada"])
    }

    @Test func aLateReceiptCannotAnswerTheNextWaveToTheSameAI() async throws {
        let desk = try Desk(["Ada"])
        desk.wave(at: Self.middle)
        desk.pass(2)
        await desk.know()
        let who = try #require(desk.look.who), turn = desk.look.turn
        desk.wave(at: CGPoint(x: 1100, y: 600))
        desk.look.heard(who, turn: turn)
        desk.pass(2)
        await desk.know()
        #expect(desk.told == ["Ada", "Ada"])
    }

    @Test func aHandThatDrawsNeverWavesAndADrawingStaysWithItsWords() async throws {
        let desk = try Desk()
        desk.isPenOut = true
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty, "the pen is out: that was hatching")

        desk.isPenOut = false
        desk.pass(1.5)
        let drawing = Drawing(id: "drawing:ab12cd34", place: CGRect(x: 100, y: 100, width: 200, height: 100), isOnPaper: true, picture: Data([1]), words: [])
        desk.hand.give(drawing)
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil && desk.hand.called == "your drawing", "a wave there doesn't take it away")

        desk.hand.clear()
        desk.pass(1.5)
        desk.wave(at: Self.middle)
        #expect(desk.look.who != nil && desk.hand.rings.count == 1, "with nothing in your hand it is a wave again")
    }

    @Test func youWaveAndTheNearestComesAndStays() async throws {
        let desk = try Desk()
        let before = desk["Ada"].place.tip
        desk.wave(at: Self.middle)
        let who = try #require(desk.look.who?.name)
        #expect(["Ada", "Neon"].contains(who) && desk.hand.rings.count == 1, "your wave is the ring now")
        desk.pass(0.2)
        #expect(desk["Ada"].face?.motion == "look-up" && desk["Neon"].face?.motion == "look-up", "everybody looks up first")
        #expect(desk["Ada"].face?.isMirrored == true, "to you, and you are on their left")
        #expect(desk["Ada"].place.tip == before, "nobody has moved yet")
        await desk.know()
        desk.pass(1.2)
        #expect(desk[who].place.tip == Self.corner && desk[who].word == "Looking", "\(desk[who].place.tip) \(desk[who].word)")
        #expect(desk.hand.rings.map(\.thing.name) == ["Send"])
        #expect(desk.told.isEmpty)
        desk.pass(0.5)
        await desk.know()
        #expect(desk.told == [who], "you stayed, so it hears of it, once")
        desk.pass(20)
        await desk.know()
        #expect(desk[who].place.tip == Self.corner && desk.told == [who], "it stays there")
    }

    @Test func whoOnlyLookedForThePointerAsksNobody() async throws {
        let desk = try Desk()
        let before = [desk["Ada"].place.tip, desk["Neon"].place.tip]
        desk.wave(at: Self.middle)
        await desk.know()
        desk.day.pointer = CGPoint(x: 1300, y: 900)
        desk.pass(6)
        await desk.know()
        #expect(desk.told.isEmpty && desk.look.who == nil && desk.hand.rings.isEmpty)
        #expect([desk["Ada"].place.tip, desk["Neon"].place.tip] == before, "and it is back where it was")
    }

    @Test func itSaysWhatItSeesAndGoesBackToItsWork() async throws {
        let desk = try Desk()
        desk.wave(at: Self.middle)
        await desk.know()
        desk.pass(2)
        await desk.know()
        let who = try #require(desk.look.who)
        desk.look.heard(who, turn: desk.look.turn)
        desk.pass(3)
        #expect(desk[who.name].face?.motion == "nod", "it heard")
        desk.day.cursors.say("That button is grey until there is a subject.", by: who.id, now: desk.day.now)
        desk.pass(4)
        #expect(desk[who.name].says != nil && desk[who.name].place.tip == Self.corner)
        desk.pass(9)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty && desk[who.name].place.tip != Self.corner)
    }

    @Test func holdSomebodyOverSomethingAndTheyAskWhetherYouMeanIt() async throws {
        let desk = try Desk()
        desk.carry(desk["Neon"], to: Self.middle)
        desk.pass(0.8)
        await desk.know()
        desk.pass(0.2)
        #expect(desk.look.who?.name == "Neon", "\(desk.hand.rings.map(\.thing.names))")
        #expect(desk["Neon"].word == "This one?" && desk.told.isEmpty, "\(desk["Neon"].word) \(desk.told)")
        desk.day.pressed = false
        desk.pass(1)
        await desk.know()
        #expect(desk.told == ["Neon"], "you let go, so you meant it")
        #expect(desk["Neon"].place.tip == Self.corner)
        #expect(desk.day.cursors.settings.choices[desk["Neon"].key]?.place == nil, "and that is no place to live")
    }

    @Test func whoIsOnlyPutSomewhereStaysThereAndHearsNothing() async throws {
        let desk = try Desk()
        desk.carry(desk["Neon"], to: Self.middle)
        desk.pass(0.1)
        desk.day.pressed = false
        desk.pass(4)
        await desk.know()
        #expect(desk.told.isEmpty && desk.look.who == nil && desk.hand.rings.isEmpty)
        #expect(desk.day.cursors.settings.choices[desk["Neon"].key]?.place != nil)
    }

    @Test func shakeTheOneInYourHandAndItMeansThis() async throws {
        let desk = try Desk()
        desk.carry(desk["Neon"], to: Self.middle)
        desk.wave(at: desk.day.pointer)
        #expect(desk.look.who?.name == "Neon", "your hand swings on, and still means this")
        let box = try #require(desk.hand.rings.first?.thing.rect)
        #expect(abs(box.midX - Self.middle.x) < 1 && abs(box.midY - Self.middle.y) < 1, "the tip meant Send: \(box)")
        await desk.know()
        desk.pass(0.2)
        #expect(desk["Neon"].word == "This one?" && desk.hand.rings.map(\.thing.name) == ["Send"])
        desk.day.pressed = false
        desk.pass(0.2)
        await desk.know()
        #expect(desk.told == ["Neon"])
    }

    @Test func whoCannotBeReachedSaysSoAndGoes() async throws {
        let desk = try Desk()
        desk.isHeard = false
        desk.wave(at: Self.middle)
        await desk.know()
        desk.pass(1.8)
        await desk.know()
        let who = try #require(desk.look.who)
        desk.pass(1.3)
        #expect(desk[who.name].word == "Can’t hear you here")
        desk.pass(3)
        #expect(desk.look.who == nil)
    }

    @Test func waveAgainAndItIsThereAlready() async throws {
        let desk = try Desk()
        desk.wave(at: Self.middle)
        await desk.know()
        desk.pass(1)
        let who = try #require(desk.look.who)
        desk.wave(at: Self.middle)
        desk.pass(0.7)
        #expect(desk.look.who?.id == who.id && desk[who.name].word == "I’m here")
    }

    @Test func theLastOfManyLooksTheWrongWayFirst() throws {
        let desk = try Desk(["Ada", "Neon", "Max", "Finn"])
        desk.wave(at: CGPoint(x: 300, y: 500))
        var ways: [String: [Bool]] = [:]
        for _ in 0 ..< 60 {
            desk.pass(1.0 / 60)
            for name in ["Ada", "Neon", "Max", "Finn"] where desk[name].face?.motion == "look-up" {
                let isLeft = desk[name].face?.isMirrored == true
                if ways[name]?.last != isLeft { ways[name, default: []].append(isLeft) }
            }
        }
        #expect(ways.values.filter { $0 == [true] }.count == 3 && ways.values.contains([false, true]), "\(ways)")
    }

    @Test func aHandThatDrawsOrDragsWavesAtNobody() throws {
        let desk = try Desk()
        desk.day.pressed = true
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil)
        desk.day.pressed = false
        desk.hand.hold()
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil)
    }

    @Test func nobodyComesOverAFilm() throws {
        let desk = try Desk()
        let film = CursorPlaces.Window(id: 9, pid: 90, owner: "Films", frame: LiveCursorsTests.screen.bounds)
        desk.day.cursors.saw(CursorDesk(screens: [LiveCursorsTests.screen], windows: [film], filled: [LiveCursorsTests.screen.bounds]), now: desk.day.now)
        desk.look.whom = { LiveCursorsTests.Day.somebody("Ada") }
        desk.wave(at: Self.middle)
        desk.pass(2)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty && desk.told.isEmpty)
    }

    // MARK: With friends

    @Test func yourWaveEndsWhenTheLastFriendLeavesOrTimeRunsOut() throws {
        let desk = try Desk([])
        desk.look.nameForFriends = { "Alex" }
        desk.wave(at: Self.middle)
        #expect(desk.day.cursors.yours == "Alex")
        desk.look.nameForFriends = { nil }
        desk.pass(1)
        #expect(desk.day.cursors.you == nil && desk.hand.rings.isEmpty)
        desk.look.nameForFriends = { "Alex" }
        desk.wave(at: Self.middle)
        #expect(desk.day.cursors.yours == "Alex")
        desk.pass(46)
        #expect(desk.day.cursors.you == nil)
    }

    @Test func aVisitorTakesTheArrowAfterYourWaveEnds() throws {
        let overlay = OverlayController(), cursors = overlay.cursors
        overlay.opensWindows = false
        overlay.hand.look = { _, _, _ in }
        overlay.lookHere.nameForFriends = { "Alex" }
        overlay.called.name = { "Alex" }
        var now = 1000.0
        Self.wave(at: Self.middle) { pointer in
            now += 1.0 / 60
            overlay.lookHere.step(pointer: pointer, pressed: false, isAsking: false, now: now)
        }
        let wave = try #require(cursors.you)
        cursors.show(SharedCursor(id: "hand", name: "Sam", whose: "sam", isPerson: true, tip: CGPoint(x: 1100, y: 600)), now: now)
        cursors.saw(LiveCursorsTests.Day.desk(LiveCursorsTests.Day.frame, []), now: now)
        let sam = try #require(cursors.shown.first)
        overlay.called.step(pointer: Self.middle, isBusy: false, now: now)
        overlay.called.wave(from: sam)
        overlay.called.step(pointer: Self.middle, isBusy: false, now: now)
        #expect(cursors.you !== wave && cursors.yours == "Alex")
        overlay.lookHere.came(sam)
        #expect(cursors.you?.face == nil)
        overlay.lookHere.step(pointer: .zero, pressed: false, isAsking: false, now: now + 2)
        #expect(cursors.yours == "Alex" && overlay.called.no())
    }

    @Test func eachFriendGetsOneWelcomePerWave() throws {
        let desk = try Desk([])
        desk.look.nameForFriends = { "Alex" }
        desk.day.cursors.onFriend = { [weak desk] friend, _ in desk?.look.came(friend) }
        func join(_ name: String, _ run: Int) {
            desk.day.cursors.show(SharedCursor(id: "hand", name: name, whose: name, isPerson: true, tip: Self.corner,
                                               did: .init(what: "looks-with-you", run: run)), now: desk.day.now)
            desk.pass(0.6)
        }
        desk.wave(at: Self.middle)
        join("Sam", 1)
        let first = try #require(desk.day.cursors.you?.face?.run)
        join("Sam", 2)
        #expect(desk.day.cursors.you?.face?.run == first)
        join("Lee", 1)
        #expect(desk.day.cursors.you?.face?.run == first + 1)
        desk.wave(at: Self.middle)
        join("Sam", 3)
        #expect(desk.day.cursors.you?.face?.motion == "hop")
    }

    @Test func whileFriendsSeeYourScreenAWaveIsForThem() async throws {
        let desk = try Desk()
        var seen: [SharedCursor] = []
        desk.day.cursors.share = { if $0.isPerson { seen.append($0) } }
        desk.look.nameForFriends = { "Alex" }
        let spot = CGPoint(x: 1350, y: 850)
        desk.wave(at: spot)
        await desk.know()
        #expect(desk.look.who == nil && desk.day.cursors.you?.word == "Look over here" && desk.day.cursors.you?.face?.motion == "wave")
        desk.pass(2.5)
        await desk.know()
        #expect(desk.told.isEmpty && seen.last?.name == "Alex" && seen.last?.did?.what == "waves" && seen.last?.tip == spot)
        #expect(desk["Ada"].face?.motion == "look-up", "everybody looks up all the same")
        desk.pass(1)
        #expect(seen.last?.did == nil && seen.last?.gone == false, "who comes later sees you there, and no old wave")
        // Sam comes.
        let sam = SharedCursor(id: "hand", name: "Sam", whose: "sam", isPerson: true, tip: CGPoint(x: 1316, y: 858), did: .init(what: "looks-with-you", run: 1))
        desk.day.cursors.onFriend = { friend, what in if what == "looks-with-you" { desk.look.came(friend) } }
        desk.day.cursors.show(sam, now: desk.day.now)
        desk.pass(1.0 / 60)
        #expect(desk.day.cursors.you?.face?.motion == "hop" && desk.day.cursors.you?.open == false, "you are glad, and need not say it again")
        desk.day.pointer = CGPoint(x: 300, y: 200)
        desk.pass(2)
        #expect(desk.day.cursors.you == nil && seen.last?.gone == true && desk.hand.rings.isEmpty)
    }

    @Test func waveRightAtAnAIAndItIsForTheAI() async throws {
        let desk = try Desk()
        desk.look.nameForFriends = { "Alex" }
        let tip = desk["Neon"].place.tip
        desk.wave(at: CGPoint(x: tip.x - 60, y: tip.y + 40))
        #expect(desk.look.who != nil && desk.day.cursors.you == nil)
    }

    @Test func whoShakesOffAFriendCallsNobody() throws {
        let desk = try Desk()
        desk.look.shakesOff = { true }
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty)
    }

    @Test func whoShallDoNothingWhenYouWaveIsLeftAlone() throws {
        let desk = try Desk()
        for name in ["Ada", "Neon"] {
            desk.day.cursors.settings.change(desk[name].key) { $0.moves = ["looks-up": LiveCursors.noMotion] }
        }
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty)
    }
}
