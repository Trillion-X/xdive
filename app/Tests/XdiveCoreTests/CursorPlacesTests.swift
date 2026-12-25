import CoreGraphics
import Testing
@testable import XdiveCore

@Suite struct CursorPlacesTests {
    typealias Places = CursorPlaces

    static let n = Places.Numbers(
        most: 5, pointer: CGSize(width: 38, height: 42), card: CGSize(width: 220, height: 30), cardOffset: CGSize(width: 40, height: 12),
        fromTop: 88, step: 44, fromBottom: 40, inside: 44, outside: 8, clear: 90, toYou: CGSize(width: 56, height: 28), toYouSeconds: 6, yieldSeconds: 30
    )
    static let desk = CGRect(x: 0, y: 25, width: 1600, height: 975)
    static let away = CGPoint(x: 20, y: 990)

    static func window(_ id: Int, _ pid: Int32, _ frame: CGRect) -> Places.Window { .init(id: id, pid: pid, owner: "App \(pid)", frame: frame) }

    static func place(_ people: [Places.Someone], windows: [Places.Window], controls: [CGRect] = [], pointer: CGPoint = away, before: [String: Places.Spot] = [:], now: Double = 100) -> Places.Answer {
        Places.place(people, screens: [desk], windows: windows, controls: controls, pointer: pointer, before: before, now: now, n)
    }

    @Test func itStandsAtItsOwnWindowAndMovesWithIt() throws {
        var home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let ada = Places.Someone(id: "ada", since: 99, home: .init(pid: 10))
        let first = Self.place([ada], windows: [home])
        let spot = try #require(first.spots["ada"])
        #expect(spot == .init(tip: CGPoint(x: 908, y: 188), cardOnLeft: false, reason: .window(1, CGSize(width: 8, height: 88))))
        home.frame.origin = CGPoint(x: 300, y: 200)
        #expect(Self.place([ada], windows: [home], before: first.spots).spots["ada"]?.tip == CGPoint(x: 1108, y: 288))
        // No room beside a window that fills the screen: inside its edge, with the card on the left.
        home.frame = Self.desk
        #expect(Self.place([ada], windows: [home]).spots["ada"] == .init(tip: CGPoint(x: 1556, y: 113), cardOnLeft: true, reason: .window(1, CGSize(width: -44, height: 88))))
    }

    @Test func noWindowInSightMeansNoCursor() {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let film = Self.window(2, 20, CGRect(x: 0, y: 0, width: 1600, height: 1000))
        let ada = Places.Someone(id: "ada", since: 99, home: .init(pid: 10))
        #expect(Self.place([ada], windows: []) == .init())
        #expect(Self.place([ada], windows: [film, home]).spots.isEmpty)
        #expect(Self.place([.init(id: "ada", since: 99, home: .init(owners: ["App 10"]))], windows: [home]).order == ["ada"])
        #expect(Self.place([.init(id: "ada", since: 99, home: .init(owners: ["App"]))], windows: [home]).order == ["ada"])
        #expect(Self.place([.init(id: "ada", since: 99, home: .init(owners: ["Ap"]))], windows: [home]).order.isEmpty)
        #expect(Self.place([.init(id: "ada", since: 99)], windows: [home]) == .init())
    }

    @Test func whoNeedsYouWalksOverOnceThenWaitsAtItsWindow() {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let ada = Places.Someone(id: "ada", needsYou: true, since: 100, home: .init(pid: 10))
        let first = Self.place([ada], windows: [home], pointer: CGPoint(x: 400, y: 400), now: 101)
        #expect(first.spots["ada"]?.reason == .you)
        #expect(first.spots["ada"]?.tip == CGPoint(x: 456, y: 428))
        // It does not follow the pointer.
        let moved = Self.place([ada], windows: [home], pointer: CGPoint(x: 1000, y: 700), before: first.spots, now: 103)
        #expect(moved.spots == first.spots)
        // Somebody else who needs you then waits for their turn.
        let bo = Places.Someone(id: "bo", needsYou: true, since: 102, home: .init(pid: 10))
        let both = Self.place([ada, bo], windows: [home], pointer: CGPoint(x: 1000, y: 700), before: first.spots, now: 103)
        #expect(both.spots["ada"]?.reason == .you && both.spots["bo"]?.reason == .window(1, CGSize(width: 8, height: 88)))
        let after = Self.place([ada, bo], windows: [home], pointer: CGPoint(x: 1000, y: 700), before: both.spots, now: 106.5)
        #expect(after.spots["bo"]?.reason == .you && after.spots["ada"]?.reason == .window(1, CGSize(width: 8, height: 88)))
        // With its window out of sight it waits at the edge of your screen.
        #expect(Self.place([ada], windows: [], now: 120).spots["ada"]?.reason == .edge)
    }

    @Test func whoSpeaksToYouIsWhereYouSeeThem() {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600)), here = CGPoint(x: 400, y: 400)
        let ada = Places.Someone(id: "ada", speaks: true, since: 100, home: .init(pid: 10))
        #expect(Self.place([ada], windows: [home], pointer: here).spots["ada"]?.reason == .window(1, CGSize(width: 8, height: 88)))
        // You don't see its window, so it walks over to you, and stands still there.
        let first = Self.place([ada], windows: [], pointer: here)
        #expect(first.spots["ada"]?.reason == .you && first.spots["ada"]?.tip == CGPoint(x: 456, y: 428))
        #expect(Self.place([ada], windows: [], pointer: CGPoint(x: 1000, y: 700), before: first.spots, now: 110).spots == first.spots)
        // Two at once stand side by side, and when it has said it, it goes.
        let bo = Places.Someone(id: "bo", speaks: true, since: 101)
        let both = Self.place([ada, bo], windows: [], pointer: here, before: first.spots, now: 101)
        #expect(both.spots["ada"] == first.spots["ada"] && both.spots["bo"]?.reason == .you && both.spots["bo"]?.tip != first.spots["ada"]?.tip)
        #expect(Self.place([.init(id: "ada", since: 100, home: .init(pid: 10))], windows: [], pointer: here, before: first.spots, now: 112).spots.isEmpty)
    }

    @Test func theMostRecentStandAndTheRestAreANumber() {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let people = (0 ..< 8).map { Places.Someone(id: "ai\($0)", since: Double($0), home: .init(pid: 10)) }
        let first = Self.place(people, windows: [home], now: 10)
        #expect(first.order == ["ai7", "ai6", "ai5", "ai4", "ai3"] && first.more == 3)
        #expect(first.moreAt?.tip == CGPoint(x: 908, y: 100 + 88 + 44 * 5))
        // Somebody who starts something new does not push out one who only just did.
        var later = people
        later[0].since = 20
        #expect(Self.place(later, windows: [home], before: first.spots, now: 20).order == first.order)
        #expect(Self.place(later, windows: [home], before: first.spots, now: 60).order.first == "ai0")
    }

    @Test func whoStandsOnAButtonMakesRoomIfThereIsAnyway() {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let ada = Places.Someone(id: "ada", since: 99, home: .init(pid: 10))
        let first = Self.place([ada], windows: [home])
        // Under its card: the card goes to the other side. Under its arrow: it goes one step further down.
        let underCard = CGRect(x: 1000, y: 200, width: 60, height: 24), underArrow = CGRect(x: 910, y: 190, width: 60, height: 24)
        #expect(Self.place([ada], windows: [home], controls: [underCard], before: first.spots).spots["ada"]
            == .init(tip: CGPoint(x: 908, y: 188), cardOnLeft: true, reason: .window(1, CGSize(width: 8, height: 88))))
        let aside = Self.place([ada], windows: [home], controls: [underArrow], before: first.spots)
        #expect(aside.spots["ada"]?.reason == .window(1, CGSize(width: 8, height: 132)))
        #expect(Self.place([ada], windows: [home], before: aside.spots) == aside, "and it stays there")
        // Better on a button than nowhere: your click goes through it.
        #expect(Self.place([ada], windows: [home], controls: [Self.desk], before: first.spots) == first)
        let waits = Places.Someone(id: "bo", needsYou: true, since: 0)
        let edge = Self.place([waits], windows: [])
        #expect(edge.spots["bo"]?.reason == .edge && Self.place([waits], windows: [], controls: [Self.desk], before: edge.spots) == edge)
        // The card of one that points at a button lies on that button, or beside it, never on the next one.
        let points = Places.Someone(id: "cy", since: 99, pointsAt: CGPoint(x: 500, y: 500))
        let wide = CGRect(x: 400, y: 490, width: 300, height: 60), next = CGRect(x: 620, y: 500, width: 80, height: 60)
        #expect(Self.place([points], windows: [], controls: [wide]).spots["cy"] == .init(tip: CGPoint(x: 500, y: 500), cardOnLeft: false, reason: .target))
        #expect(Self.place([points], windows: [], controls: [next]).spots["cy"] == .init(tip: CGPoint(x: 500, y: 500), cardOnLeft: true, reason: .target))
        // The one who comes never gets a place that somebody stands on, also when nothing else is free.
        let low = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 150))
        let both = [ada, Places.Someone(id: "bo", since: 98, home: .init(pid: 10))]
        let one = Self.place(both, windows: [low], controls: [Self.desk], before: Self.place([ada], windows: [low]).spots)
        #expect(one.order == ["ada"] && one.more == 1)
    }

    @Test func whereYouPutItItStandsAlsoWithoutAWindow() {
        let there = CGPoint(x: 700, y: 400)
        let three = (0 ..< 3).map { Places.Someone(id: "ai\($0)", since: 99, put: there, home: .init(pid: 10)) }
        let row = Self.place(three, windows: [])
        #expect(three.map { row.spots[$0.id]?.tip } == [400, 444, 488].map { CGPoint(x: 700, y: $0) }, "under each other")
        #expect(row.spots["ai0"]?.reason == .put)
        // Your own hand may come as near as it likes: you put it there.
        #expect(Self.place([three[0]], windows: [], pointer: there).spots["ai0"]?.tip == there)
        // Twice as big stands lower for the next one, and a place beside the screens becomes the nearest on them.
        let big = [Places.Someone(id: "a", since: 99, put: there, size: 2), .init(id: "b", since: 98, put: CGPoint(x: 5000, y: -900), size: 2), .init(id: "c", since: 97, put: there, size: 2)]
        let spots = Self.place(big, windows: []).spots
        #expect(spots["c"]?.tip == CGPoint(x: 700, y: 488) && spots["b"] == .init(tip: CGPoint(x: 1524, y: 25), cardOnLeft: true, reason: .put, size: 2))
        // What it points at comes first.
        #expect(Self.place([.init(id: "a", since: 99, pointsAt: CGPoint(x: 5, y: 1000), put: there)], windows: []).spots["a"] == .init(tip: CGPoint(x: 5, y: 1000), cardOnLeft: false, reason: .target))
    }

    /// You put one somewhere, and it is there: also when others need you or point at something, and whoever you hold stays in your hand.
    @Test func whereYouPutItItStaysWhoeverElseIsThere() {
        let there = CGPoint(x: 700, y: 400), home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let busy = (0 ..< 7).map { n -> Places.Someone in
            let waits = n % 2 == 0, at = CGPoint(x: 200 + 60 * CGFloat(n), y: 300)
            return .init(id: "busy\(n)", needsYou: waits, since: 95 + Double(n) / 10, pointsAt: waits ? nil : at, home: .init(pid: 10))
        }
        let put = Places.Someone(id: "put", since: 0, put: there, home: .init(pid: 10))
        let held = Places.Someone(id: "held", since: 0, pointsAt: CGPoint(x: 300, y: 700), isHeld: true, home: .init(pid: 10))
        let all = Self.place(busy + [put, held], windows: [home])
        #expect(all.spots["put"] == .init(tip: there, cardOnLeft: false, reason: .put) && all.spots["held"]?.tip == CGPoint(x: 300, y: 700))
        #expect(all.order.count == 7 && all.more == 2, "five of the others, as many as without those two")
        // Those who only stand somewhere make room for the ones you put, so your work doesn't fill up again behind them.
        let idle = (0 ..< 7).map { Places.Someone(id: "idle\($0)", since: Double($0), home: .init(pid: 10)) }
        let six = (0 ..< 6).map { n in Places.Someone(id: "put\(n)", since: 0, put: CGPoint(x: 1200, y: 100 + 100 * CGFloat(n)), home: .init(pid: 10)) }
        #expect(Self.place(idle + six.prefix(3), windows: [home]).order.filter { $0.hasPrefix("idle") }.count == 2)
        #expect(Self.place(idle + six, windows: [home]).order.sorted() == six.map(\.id))
    }

    /// You put everybody somewhere by their number. It is exactly there, and they go on from it, each on its own step.
    @Test func everybodyStandsInALineFromTheirNumber() {
        let there = CGPoint(x: 1300, y: 300), n = Self.n
        func ais(_ count: Int, since: [Int: Double] = [:], at line: CGPoint = there) -> [Places.Someone] {
            (0 ..< count).map { n in Places.Someone(id: "ai\(n)", since: since[n] ?? Double(n), line: line, home: .init(pid: 10)) }
        }
        func place(_ people: [Places.Someone], at line: CGPoint = there, before: [String: Places.Spot] = [:]) -> Places.Answer {
            Places.place(people, screens: [Self.desk], windows: [], pointer: Self.away, line: line, before: before, now: 100, n)
        }
        /// Which steps are taken, counted from where you put them.
        func steps(_ answer: Places.Answer, from line: CGPoint = there) -> [Int] {
            answer.spots.values.map { spot in Int(((spot.tip.y - line.y) / n.step).rounded()) }.sorted()
        }
        let few = place(ais(3))
        #expect(steps(few) == [0, 1, 2] && few.moreAt == nil, "also without a window in sight")
        let many = place(ais(8))
        #expect(many.moreAt?.tip == there && many.more == 3)
        #expect(steps(many) == [1, 2, 3, 4, 5] && Set(many.spots.values.map(\.tip.x)) == [1300])
        // Near the lower edge the line goes up.
        let low = CGPoint(x: 1300, y: 960)
        #expect(steps(place(ais(8, at: low), at: low), from: low) == [-5, -4, -3, -2, -1])
        // Who does something new keeps their step, and whoever comes takes the one that is free.
        #expect(place(ais(8, since: [3: 50, 5: 60]), before: many.spots).spots == many.spots)
        let left = place(ais(8).filter { $0.id != "ai5" }, before: many.spots)
        #expect(left.spots["ai2"]?.tip == many.spots["ai5"]?.tip && left.spots["ai7"] == many.spots["ai7"])
        // One with a place of its own is not in the line.
        var own = ais(8)
        own[7].put = CGPoint(x: 200, y: 200)
        #expect(place(own).spots["ai7"]?.tip == CGPoint(x: 200, y: 200))
    }

    @Test func aHandIsExactlyThereAndNobodyMakesRoomForIt() throws {
        let home = Self.window(1, 10, CGRect(x: 100, y: 100, width: 800, height: 600))
        let ais = (0 ..< 5).map { Places.Someone(id: "ai\($0)", since: 99, home: .init(pid: 10)) }
        let first = Self.place(ais, windows: [home])
        let onAnother = try #require(first.spots["ai2"]).tip
        let hands = (0 ..< 7).map { Places.Someone(id: "hand\($0)", since: 90 + Double($0), pointsAt: $0 == 6 ? onAnother : CGPoint(x: 1590, y: 3), isHand: true) }
        let all = Self.place(ais + hands, windows: [home], before: first.spots)
        for one in ais { #expect(all.spots[one.id] == first.spots[one.id]) }
        #expect(all.order.filter { $0.hasPrefix("hand") } == ["hand6", "hand5", "hand4", "hand3", "hand2"], "people are counted apart, the last to move first")
        #expect(all.spots["hand6"]?.tip == onAnother)
        #expect(all.spots["hand5"] == .init(tip: CGPoint(x: 1590, y: 3), cardOnLeft: true, reason: .target), "on the menu bar, at the very edge")
        // An AI that points at the same thing does not step aside for a hand that passes.
        let pointing = [Places.Someone(id: "ada", since: 99, pointsAt: CGPoint(x: 500, y: 500))]
        let hand = Places.Someone(id: "hand", since: 100, pointsAt: CGPoint(x: 500, y: 500), isHand: true)
        #expect(Self.place(pointing + [hand], windows: []).spots["ada"]?.tip == CGPoint(x: 500, y: 500))
    }

    /// Every rule at once, on ten thousand made-up desks.
    @Test func tenThousandDesks() {
        var dice = Dice(seed: 7)
        for round in 0 ..< 10_000 {
            var screens: [CGRect] = []
            var left: CGFloat = dice.in(-2000, 0)
            for _ in 0 ... dice.whole(2) {
                let size = CGSize(width: dice.in(900, 3000), height: dice.in(600, 1700))
                screens.append(CGRect(x: left, y: dice.in(-600, 600), width: size.width, height: size.height))
                left += size.width + 1
            }
            let all = screens.dropFirst().reduce(screens[0]) { $0.union($1) }
            func anywhere() -> CGPoint { CGPoint(x: dice.in(all.minX, all.maxX), y: dice.in(all.minY, all.maxY)) }
            let windows = (0 ..< dice.whole(12)).map { id in
                Self.window(id, Int32(dice.whole(5)), CGRect(origin: anywhere(), size: CGSize(width: dice.in(200, 1800), height: dice.in(150, 1200))))
            }
            let people = (0 ..< dice.whole(14)).map { id in
                Places.Someone(id: "ai\(id)", needsYou: dice.whole(6) == 0, since: dice.in(0, 100), pointsAt: dice.whole(7) == 0 ? anywhere() : nil,
                               put: dice.whole(9) == 0 ? anywhere() : nil, size: dice.whole(4) == 0 ? dice.in(6, 40) / 10 : 1, home: .init(pid: Int32(dice.whole(6))))
            } + (0 ..< dice.whole(8)).map { id in Places.Someone(id: "hand\(id)", since: dice.in(0, 100), pointsAt: anywhere(), isHand: true) }
            let pointer = anywhere()
            let first = Places.place(people, screens: screens, windows: windows, pointer: pointer, before: [:], now: 100, Self.n)
            let hands = first.order.filter { $0.hasPrefix("hand") }.count
            let put = people.filter { $0.put != nil && !$0.isHand }.map(\.id)
            #expect(put.allSatisfy(first.order.contains), "\(round) one you put somewhere isn't there")
            #expect(max(hands, first.order.count - hands - put.count) <= Self.n.most && first.spots.count == first.order.count, "\(round)")
            #expect(first.spots.values.filter { $0.reason == .you }.count <= 1, "\(round)")
            for (id, spot) in first.spots {
                let one = people.first { $0.id == id }!
                if one.isHand {
                    #expect(spot.tip == one.pointsAt, "\(round) \(id) is not where the hand is")
                    continue
                }
                let n = Self.n.sized(one.size)
                #expect(spot.size == one.size, "\(round)")
                #expect(spot.tip == one.pointsAt || screens.contains { $0.contains(CGRect(origin: spot.tip, size: n.pointer)) }, "\(round) \(id) is off the screens")
                switch spot.reason {
                case .window(let window, _):
                    let home = windows[window]
                    #expect(home.pid == one.home.pid, "\(round) \(id) stands at a stranger's window")
                    #expect((windows.first { $0.frame.contains(spot.tip) } ?? home).id == home.id, "\(round) \(id) stands on somebody else's window")
                    #expect(hypot(spot.tip.x - pointer.x, spot.tip.y - pointer.y) >= Self.n.clear, "\(round) \(id) is in the way")
                    let box = Places.box(tip: spot.tip, cardOnLeft: spot.cardOnLeft, n)
                    for (other, there) in first.spots where other != id {
                        if case .window = there.reason {
                            #expect(!box.intersects(Places.box(tip: there.tip, cardOnLeft: there.cardOnLeft, Self.n.sized(there.size))), "\(round) \(id) and \(other) cover each other")
                        }
                    }
                case .edge, .you: #expect(one.needsYou, "\(round)")
                case .target: #expect(one.pointsAt != nil, "\(round)")
                case .put: #expect(one.put != nil && one.pointsAt == nil, "\(round)")
                case .line: #expect(one.line != nil && one.put == nil && one.pointsAt == nil, "\(round)")
                }
            }
            // Nothing changed, so nothing changes. And whoever is still there after your pointer moved or somebody came has not moved.
            #expect(Places.place(people, screens: screens, windows: windows, pointer: pointer, before: first.spots, now: 100, Self.n) == first, "\(round) changed without a reason")
            let more = people + [.init(id: "new", since: 100, home: .init(pid: Int32(dice.whole(6))))]
            let later = Places.place(more, screens: screens, windows: windows, pointer: anywhere(), before: first.spots, now: 100, Self.n)
            // From the screen's edge home to its window is the one move somebody makes by themselves, and it can free a place.
            guard !first.spots.values.contains(where: { $0.reason == .edge }) else { continue }
            let came = later.spots["new"].map { Places.box(tip: $0.tip, cardOnLeft: $0.cardOnLeft, Self.n.sized($0.size)) }
            for (id, spot) in later.spots {
                guard let was = first.spots[id], was != spot else { continue }
                // No room was left, so it gave its place to the one who came and stands at its program's other window.
                let gave = came?.intersects(Places.box(tip: was.tip, cardOnLeft: was.cardOnLeft, Self.n.sized(was.size))) == true
                #expect(gave, "\(round) \(id) moved without a reason")
            }
        }
    }

    @Test func aHugeDeskIsQuick() {
        var dice = Dice(seed: 3)
        let screens = (0 ..< 12).map { CGRect(x: CGFloat($0) * 2000, y: 0, width: 1999, height: 1200) }
        let windows = (0 ..< 300).map { id in
            Self.window(id, Int32(id % 40), CGRect(x: dice.in(0, 23_000), y: dice.in(0, 1000), width: dice.in(200, 1800), height: dice.in(150, 1100)))
        }
        // A film in front of everything is the slowest case: nobody finds a place.
        let film = [Self.window(300, 99, CGRect(x: 0, y: 0, width: 24_000, height: 1200))] + windows
        let people = (0 ..< 1000).map { Places.Someone(id: "ai\($0)", since: Double($0), home: .init(pid: Int32($0 % 40))) }
        for (desk, shown) in [(windows, 5), (film, 0)] {
            var spots = 0
            let took = ContinuousClock().measure {
                spots = Places.place(people, screens: screens, windows: desk, pointer: .zero, before: [:], now: 0, Self.n).spots.count
            }
            #expect(spots == shown)
            #expect(took < .milliseconds(500), "\(took)")
        }
    }

    struct Dice {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func whole(_ below: Int) -> Int { Int(next() % UInt64(below + 1)) }
        mutating func `in`(_ low: CGFloat, _ high: CGFloat) -> CGFloat { (low + (high - low) * CGFloat(next() % 100_000) / 100_000).rounded() }
    }
}
