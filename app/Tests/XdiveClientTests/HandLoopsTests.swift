import CoreGraphics
import Foundation
import ScreenLookMacChrome
import Testing
import XdiveCore
@testable import XdiveClient

/// Made-up hands, seen 60 times a second at whole points, as a mouse gives them.
@Suite struct HandLoopsTests {
    private static let numbers = MacLook.current.rows(HandLoops.Numbers.self)

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func pick(_ low: Double, _ high: Double) -> Double { Double.random(in: low ... high, using: &self) }

        mutating func hand(_ seconds: Double, _ at: (Double) -> CGPoint) -> [CGPoint] {
            let looks = max(2, Int(seconds * 60))
            return (0 ... looks).map { look in
                let point = at(Double(look) / Double(looks))
                return CGPoint(x: (point.x + pick(-0.6, 0.6)).rounded(), y: (point.y + pick(-0.6, 0.6)).rounded())
            }
        }
        /// From one place to another as people do: it starts and ends slowly, and bends a little.
        mutating func way(_ a: CGPoint, _ b: CGPoint) -> [CGPoint] {
            let (x, y, bend) = (b.x - a.x, b.y - a.y, pick(-0.15, 0.15))
            return hand(pick(0.15, 0.8)) { t in
                let far = t * t * (3 - 2 * t), side = sin(far * .pi) * bend
                return CGPoint(x: a.x + x * far - y * side, y: a.y + y * far + x * side)
            }
        }
        /// Around the middle of a box, a bit more or less than once.
        mutating func loop(_ box: CGRect, turns: Double) -> [CGPoint] {
            let (start, way, grows) = (pick(0, 2 * .pi), Bool.random(using: &self) ? 1.0 : -1.0, pick(-0.1, 0.1))
            return hand(min(3, max(0.3, (box.width + box.height) * 1.6 / pick(500, 2500)))) { t in
                let angle = start + way * t * turns * 2 * .pi, size = 1 + grows * t
                return CGPoint(x: box.midX + box.width / 2 * size * cos(angle), y: box.midY + box.height / 2 * size * sin(angle))
            }
        }
    }

    private func loops(_ hand: [CGPoint]) -> (closed: [CGRect], showedInk: Bool) {
        var loops = HandLoops(Self.numbers), showedInk = false
        for (look, point) in hand.enumerated() {
            loops.move(to: point, now: Double(look) / 60)
            showedInk = showedInk || loops.open != nil
        }
        loops.end()
        return (loops.closed.map { HandLoops.box($0) }, showedInk)
    }

    @Test func aHandThatGoesRoundSomethingMeansIt() {
        var dice = Dice(state: 7), missed = 0, elsewhere = 0
        for round in 0 ..< 400 {
            // A button, a line of text, a column, a whole window.
            let size = [CGSize(width: 90, height: 40), CGSize(width: 480, height: 34), CGSize(width: 60, height: 300), CGSize(width: 900, height: 600)][round % 4]
            let box = CGRect(x: dice.pick(100, 500), y: dice.pick(100, 300), width: size.width * dice.pick(0.8, 1.2), height: size.height * dice.pick(0.8, 1.2))
            let round = dice.loop(box, turns: dice.pick(0.95, 1.3))
            let there = dice.way(CGPoint(x: dice.pick(0, 1600), y: dice.pick(0, 1000)), round[0])
            let found = loops(there + round + dice.way(round.last!, CGPoint(x: dice.pick(0, 1600), y: dice.pick(0, 1000)))).closed
            guard let first = found.first else {
                missed += 1
                continue
            }
            if !first.intersects(box.insetBy(dx: box.width / 4, dy: box.height / 4)) { elsewhere += 1 }
        }
        #expect(missed <= 12 && elsewhere <= 2, "\(missed) missed, \(elsewhere) elsewhere, of 400")
    }

    @Test func aHandThatOnlyGoesPlacesMeansNothing() {
        var dice = Dice(state: 11), taken = 0
        for _ in 0 ..< 400 {
            var at = CGPoint(x: dice.pick(100, 1500), y: dice.pick(100, 900)), hand = [at]
            for _ in 0 ..< Int(dice.pick(1, 6)) {
                let next = CGPoint(x: dice.pick(100, 1500), y: dice.pick(100, 900))
                hand += dice.way(at, next) + Array(repeating: next, count: Int(dice.pick(0, 40)))
                at = next
            }
            taken += loops(hand).closed.isEmpty ? 0 : 1
        }
        #expect(taken <= 6, "\(taken) of 400 taken for a loop")
        // Straight on, back and forth, and shaking are never one, nor is a hand that stands.
        for turns in [0.5, 1, 2, 4] {
            let shaken = dice.hand(1.5) { t in CGPoint(x: 700 + 150 * sin(t * turns * 2 * .pi), y: 500 + 8 * t) }
            #expect(loops(shaken).closed.isEmpty && !loops(shaken).showedInk)
        }
        #expect(loops(Array(repeating: CGPoint(x: 5, y: 5), count: 300)).closed.isEmpty && loops([]).closed.isEmpty)
        #expect(loops([CGPoint(x: Double.nan, y: 0), CGPoint(x: Double.infinity, y: 9)]).closed.isEmpty)
    }

    /// A busy Mac looks at the hand only a few times a second. What goes on between two looks hasn't stood still.
    @Test func aBusyMacKnowsALoopToo() {
        func closed(_ looks: Double, _ hand: (Double) -> CGPoint, for seconds: Double) -> Int {
            var loops = HandLoops(Self.numbers)
            for one in 0 ... Int(seconds * looks) { loops.move(to: hand(Double(one) / looks), now: 40 + Double(one) / looks) }
            loops.end()
            return loops.closed.count
        }
        func round(_ time: Double) -> CGPoint { CGPoint(x: 400 + 90 * cos(time / 1.8 * 2.2 * .pi), y: 300 + 60 * sin(time / 1.8 * 2.2 * .pi)) }
        for looks in [4.0, 5, 6, 9, 60] {
            #expect(closed(looks, round, for: 1.8) == 1, "\(looks) looks a second")
            // Half of it, a rest, and the other half: the hand stood, and that is seen.
            #expect(closed(looks, { round($0 < 0.9 ? $0 : max(0.9, $0 - 1.2)) }, for: 3) == 0, "\(looks) looks a second, with a rest")
        }
    }

    @Test func twoThingsInOneHoldAreTwoAndRoundAndRoundIsOne() {
        var dice = Dice(state: 3)
        let (one, other) = (CGRect(x: 200, y: 200, width: 120, height: 60), CGRect(x: 700, y: 400, width: 120, height: 60))
        let first = dice.loop(one, turns: 1.15), second = dice.loop(other, turns: 1.15)
        let both = loops(first + dice.way(first.last!, second[0]) + second).closed
        #expect(both.count == 2 && both[0].intersects(one) && both[1].intersects(other), "\(both)")
        #expect(loops(dice.loop(one, turns: 3)).closed.count == 1)
    }
}
