import CoreGraphics
@testable import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

/// A friend waves at something on your screen: who comes to whom, what your click does, and what your friends see of it.
@MainActor
@Suite(.motion(reduced: false)) struct CalledOverTests {
    private static let there = CGPoint(x: 1100, y: 600), beside = CGPoint(x: 1066, y: 608)

    /// Sam looks at your screen. Time only passes when a test says so.
    @MainActor private final class Desk {
        let day: LiveCursorsTests.Day
        let called: CalledOver
        var isBusy = false
        /// Your own cursor as your friends saw it, the newest last.
        var yours: [SharedCursor] = []
        private var waves = 0

        init() throws {
            day = try .init([])
            called = CalledOver(cursors: day.cursors)
            called.name = { "Alex" }
            day.cursors.onFriend = { [called] in if $1 == "waves" { called.wave(from: $0) } }
            day.cursors.onTouch = { [called] cursor, _ in _ = called.yes(cursor) }
            day.cursors.share = { [weak self] in if $0.isPerson { self?.yours.append($0) } }
            day.pointer = CGPoint(x: 400, y: 300)
            pass(0.1)
        }
        func pass(_ seconds: Double) {
            for _ in 0 ..< max(1, Int((seconds * 60).rounded())) {
                day.now += 1.0 / 60
                day.cursors.step(pointer: day.pointer, pressed: day.pressed, now: day.now)
                called.step(pointer: day.pointer, isBusy: isBusy, now: day.now)
            }
        }
        func wave(at point: CGPoint = CalledOverTests.there) {
            waves += 1
            self.point(at: point, did: .init(what: "waves", run: waves))
        }
        func point(at point: CGPoint, did: SharedCursor.Did? = nil) {
            day.cursors.show(SharedCursor(id: "hand", name: "Sam", whose: "sam", isPerson: true, colour: "#12A150", tip: point, did: did), now: day.now)
        }
        var sam: LiveCursor { day.cursors.shown[0] }
        var you: LiveCursor? { day.cursors.you }
        /// How far they are from your hand.
        var far: CGFloat { hypot(sam.place.tip.x - day.pointer.x, sam.place.tip.y - day.pointer.y) }
        /// You go to their face and click it.
        func click() {
            let card = sam.cardFrame(LiveCursorsTests.look), start = day.pointer
            for step in 1 ... 12 {
                day.pointer = CGPoint(x: start.x + (card.midX - start.x) * CGFloat(step) / 12, y: start.y + (card.midY - start.y) * CGFloat(step) / 12)
                pass(1.0 / 60)
            }
            pass(0.3)
            #expect(day.cursors.takesClicks?.contains(day.pointer) == true, "your click is theirs now")
            day.cursors.press()
            pass(1.0 / 60)
        }
    }

    @Test func aHiddenFriendLetsGoEvenWhileFlying() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.0 / 60)
        #expect(desk.sam.place.isFlying && desk.you != nil)
        desk.day.cursors.settings.show([CursorSettings.everybody: .none])
        desk.pass(2)
        #expect(desk.day.cursors.shown.isEmpty && desk.you == nil && !desk.called.no())
    }

    @Test func theFlightAlsoHasADeadline() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.0 / 60)
        #expect(desk.sam.place.isFlying)
        // No cursor frame has landed while the clock went on.
        desk.called.step(pointer: desk.day.pointer, isBusy: false, now: desk.day.now + 10)
        #expect(desk.day.cursors.yours == nil && !desk.called.no())
    }

    @Test func theirHandCannotSayYesForYou() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1)
        desk.point(at: desk.day.pointer)
        desk.pass(1)
        desk.day.pointer.x += 20
        desk.pass(1)
        #expect(desk.yours.isEmpty && desk.called.no())
    }

    @Test func lookingTogetherEndsEvenIfYouStayStill() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.5)
        desk.click()
        desk.pass(29)
        #expect(desk.you != nil && desk.yours.last?.gone == false)
        desk.pass(1.1)
        #expect(desk.day.cursors.yours == nil && desk.yours.last?.gone == true)
        desk.pass(1.5)
        #expect(desk.you == nil, "the arrow has flown home")
    }

    @Test func aBurstWaitsForOneFrameAndPlaysOnlyAFewTimes() throws {
        let desk = try Desk()
        desk.wave()
        desk.point(at: Self.there)
        #expect(desk.day.cursors.shown.isEmpty)
        desk.pass(1.0 / 60)
        #expect(desk.sam.arrow?.motion == "wave" && desk.you != nil)
        for run in 1 ... 600 {
            desk.point(at: Self.there, did: .init(what: "clicks", run: run))
            if run.isMultiple(of: 10) { desk.pass(1.0 / 60) }
        }
        #expect((1 ... 4).contains(desk.sam.clicks))
    }

    @Test func aWaveCanArriveBeforeTheFirstScreen() throws {
        let desk = try Desk()
        desk.day.cursors.saw(CursorDesk(), now: desk.day.now)
        desk.wave()
        desk.pass(0.2)
        #expect(desk.day.cursors.shown.isEmpty)
        desk.day.open(LiveCursorsTests.Day.frame)
        desk.pass(0.2)
        #expect(desk.sam.arrow?.motion == "wave" && desk.you != nil)
    }

    @Test func onlyAWaitingFriendAsksWhetherYouAreBusy() throws {
        let desk = try Desk()
        var checks = 0
        func busy() -> Bool { checks += 1; return false }
        func step() {
            desk.day.pass(1.0 / 60)
            desk.called.step(pointer: desk.day.pointer, isBusy: busy(), now: desk.day.now)
        }
        step()
        #expect(checks == 0)
        desk.wave()
        step()
        step()
        #expect(checks == 1 && desk.you != nil)
    }

    @Test func aClickAfterTheyLeaveNeverOpensAnAICard() throws {
        let desk = try Desk(), overlay = OverlayController()
        overlay.opensWindows = false
        desk.wave()
        desk.pass(1.5)
        let sam = desk.sam
        desk.day.cursors.forget("sam")
        #expect(!desk.called.yes(sam))
        overlay.cursors.onTouch?(sam, .write)
        #expect(!overlay.actorHoverGlance.isPresented)
    }

    @Test func aWaitingFriendDoesNotOwnYourArrow() throws {
        let desk = try Desk()
        desk.day.cursors.yours = "Alex"
        desk.isBusy = true
        desk.wave()
        desk.pass(0.2)
        desk.day.cursors.forget("sam")
        desk.pass(1)
        #expect(desk.day.cursors.yours == "Alex")
    }

    @Test func theyComeAndTakeYouByTheSleeve() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.0 / 60)
        #expect(desk.sam.arrow?.motion == "wave", "the first thing you see of them is that they wave")
        desk.pass(1.5)
        #expect(desk.far < 90 && desk.sam.open && desk.sam.word == "Look over here", "\(desk.far) \(desk.sam.word)")
        #expect(!desk.sam.onLeft, "their card is on the side they pull to, so it covers nothing you work on")
        let you = try #require(desk.you)
        #expect(you.place.tip == desk.day.pointer && you.place.pull != .zero && you.parts == [.arrow])
        #expect(desk.day.cursors.takesClicks == nil, "what you click where your hand is stays the app's")
        #expect(desk.yours.isEmpty, "nobody sees that you are pulled at")
        // It pulls: the sleeve gets longer and shorter.
        var long: [CGFloat] = []
        for _ in 0 ..< 150 {
            desk.pass(1.0 / 60)
            long.append(hypot(you.place.pull.dx, you.place.pull.dy))
        }
        #expect(long.max()! - long.min()! > 8, "\(long.min()!) to \(long.max()!)")
    }

    @Test func clickThemAndYourCursorFliesThereAndStays() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.5)
        desk.click()
        desk.pass(1.5)
        #expect(desk.sam.place.tip == Self.there && desk.you?.place.tip == Self.beside && desk.you?.place.pull == .zero)
        let first = try #require(desk.yours.first)
        #expect(first.name == "Alex" && first.did?.what == "looks-with-you" && first.id == desk.you?.id)
        #expect(desk.yours.last?.tip == Self.beside && desk.you?.parts.contains(.face) == true)
        desk.pass(20)
        #expect(desk.you?.place.tip == Self.beside && desk.yours.last?.gone == false && desk.yours.last?.did == nil)
        // They point somewhere else, and you go along.
        desk.point(at: CGPoint(x: 700, y: 800))
        desk.pass(1.5)
        #expect(desk.you?.place.tip == CGPoint(x: 666, y: 808))
        desk.day.pointer.x += 40
        desk.pass(1.5)
        #expect(desk.you == nil && desk.yours.last?.gone == true, "your hand moves, so your cursor is back in it")
    }

    @Test func goThereYourselfAndThatIsAYes() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1)
        desk.day.pointer = CGPoint(x: 1010, y: 560)
        desk.pass(1.2)
        #expect(desk.sam.place.tip == Self.there && desk.you?.place.tip == Self.beside)
    }

    @Test func doNothingAndTheyLetGo() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(12)
        #expect(desk.sam.place.tip == Self.there && desk.you == nil && desk.sam.word != "Look over here" && desk.yours.isEmpty)
        desk.wave()
        desk.pass(2)
        #expect(desk.sam.place.tip == Self.there && desk.you == nil, "nobody pulls at you all the time")
        desk.pass(30)
        desk.wave()
        desk.pass(1.5)
        #expect(desk.far < 90)
    }

    @Test func shakeThemOff() throws {
        let desk = try Desk()
        #expect(!desk.called.no())
        desk.wave()
        desk.pass(1.5)
        #expect(desk.called.no())
        desk.pass(1.5)
        #expect(desk.sam.place.tip == Self.there && desk.you == nil && !desk.called.no())
    }

    @Test func theyWaitUntilYouHaveAHandFree() throws {
        let desk = try Desk()
        desk.isBusy = true
        desk.wave()
        desk.pass(3)
        #expect(desk.sam.place.tip == Self.there && desk.you == nil)
        desk.isBusy = false
        desk.pass(1.5)
        #expect(desk.far < 90)

        let late = try Desk()
        late.isBusy = true
        late.wave()
        late.pass(9)
        late.isBusy = false
        late.pass(2)
        #expect(late.sam.place.tip == Self.there && late.you == nil, "too late, it was about something else")
    }

    @Test func goOnAndYouDragThemAlong() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.5)
        for _ in 0 ..< 60 {
            desk.day.pointer.x -= 5
            desk.pass(1.0 / 60)
            #expect(desk.far < 130, "\(desk.far)")
        }
        desk.pass(0.3)
        #expect(desk.far > 50 && desk.far < 95, "the sleeve is as long as it gets: \(desk.far)")
    }

    @Test func whoIsThereAlreadyIsNotPulled() throws {
        let desk = try Desk()
        desk.wave(at: CGPoint(x: 480, y: 340))
        desk.pass(2)
        #expect(desk.sam.place.tip == CGPoint(x: 480, y: 340) && desk.you == nil)
    }

    @Test func theyLeaveAndYourSleeveIsFree() throws {
        let desk = try Desk()
        desk.wave()
        desk.pass(1.5)
        desk.day.cursors.forget("sam")
        desk.pass(1.5)
        #expect(desk.day.cursors.shown.isEmpty && desk.you == nil)
    }

    @Test(.motion(reduced: true)) func withReduceMotionTheyStandBesideYouAndNothingPulls() throws {
        let desk = try Desk()
        desk.wave()
        var places: Set<CGFloat> = []
        for _ in 0 ..< 120 {
            desk.pass(1.0 / 60)
            places.insert(desk.sam.place.tip.x)
        }
        #expect(places.count <= 2 && desk.far < 90 && desk.you?.place.pull == .zero, "\(places)")
        desk.click()
        desk.pass(0.1)
        #expect(desk.you?.place.tip == Self.beside)
    }

    /// The side they hold is where they are, the other side stays, and nothing jumps when they go round you.
    @Test func theArrowGivesLikeRubber() {
        func along(_ point: CGVector, _ way: CGVector) -> CGFloat { point.dx * way.dx + point.dy * way.dy }
        for size in [0.6, 1, 2.5] {
            for step in 0 ..< 24 {
                let turn = Double(step) * .pi / 12, way = CGVector(dx: cos(turn), dy: sin(turn))
                let corners = PointerShape.corners.map { CGVector(dx: $0.dx * size, dy: $0.dy * size) }
                let front = corners.max { along($0, way) < along($1, way) }!, back = corners.min { along($0, way) < along($1, way) }!
                let end = CGVector(dx: way.dx * 90, dy: way.dy * 90), pulled = PointerShape.pulled(to: end, size: size)
                func moved(_ corner: CGVector) -> CGFloat {
                    let at = CGPoint(x: corner.dx, y: corner.dy).applying(pulled)
                    return along(CGVector(dx: at.x, dy: at.y), way)
                }
                #expect(abs(moved(front) - 90) < 0.001 && abs(moved(back) - along(back, way)) < 0.001)
                #expect(PointerShape.pulled(to: CGVector(dx: front.dx * 0.4, dy: front.dy * 0.4), size: size).isIdentity || along(front, way) < 1)
            }
        }
        #expect(PointerShape.pulled(to: .zero).isIdentity)
    }
}
