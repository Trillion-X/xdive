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

    /// AIs at work, one button, and your hand. Time only passes when a test says so.
    @MainActor private final class Desk {
        let day: LiveCursorsTests.Day
        let hand = HandMarks()
        let look: LookHere
        var told: [String] = []
        var isHeard = true, isAsking = false

        init(_ names: [String] = ["Ada", "Neon"]) throws {
            day = try .init(names)
            let button = HandThing(rect: LookHereTests.send, names: ["Send"], kind: "button", app: "Mail")
            hand.look = { loop, _, tell in await tell(loop.intersects(button.rect) ? button : HandThing(rect: loop, app: "Mail"), nil) }
            look = LookHere(cursors: day.cursors, hand: hand)
            look.tell = { [unowned self] in
                told.append($0.name)
                return isHeard
            }
            day.cursors.hear(names.map { LiveCursorsTests.Day.row($0) }, now: day.now)
            pass(4)
        }
        func pass(_ seconds: Double) {
            for _ in 0 ..< max(1, Int((seconds * 60).rounded())) {
                day.now += 1.0 / 60
                day.cursors.step(pointer: day.pointer, pressed: day.pressed, now: day.now)
                hand.step(pointer: day.pointer, pressed: day.pressed, isOpen: isAsking, now: day.now)
                look.step(pointer: day.pointer, pressed: day.pressed, isAsking: isAsking, now: day.now)
            }
        }
        /// Your hand goes to and fro there, four times a second, and stops.
        func wave(at point: CGPoint) {
            for step in 0 ..< 48 {
                day.pointer = CGPoint(x: point.x + 60 * sin(Double(step) / 60 * 8 * .pi), y: point.y)
                pass(1.0 / 60)
            }
            day.pointer = point
            pass(1.0 / 60)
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
        desk.look.heard(who)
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
        desk.pass(0.1)
        #expect(desk.look.who?.name == "Neon" && desk["Neon"].word == "This one?" && desk.told.isEmpty)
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
        #expect(desk.look.who?.name == "Neon")
        await desk.know()
        desk.pass(0.1)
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

    @Test func whoShallDoNothingWhenYouWaveIsLeftAlone() throws {
        let desk = try Desk()
        for name in ["Ada", "Neon"] {
            desk.day.cursors.settings.change(desk[name].key) { $0.moves = ["looks-up": LiveCursors.noMotion] }
        }
        desk.wave(at: Self.middle)
        #expect(desk.look.who == nil && desk.hand.rings.isEmpty)
    }
}
