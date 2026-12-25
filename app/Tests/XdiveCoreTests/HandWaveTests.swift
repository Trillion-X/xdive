import CoreGraphics
import Testing
import XdiveCore

/// What is a wave of your hand, and what only looks like one. The numbers are those of `wave.json`: 40 hours of real mice (Balabit's
/// recordings) hold 26 waves by them, and ten of those hands stayed where they had waved.
struct HandWaveTests {
    private static let numbers = HandWave.Numbers(turns: 5, seconds: 1, least: 45, bends: 1.3, back: 8)

    /// Your pointer goes this way, and is seen so many times a second. How often was that a wave?
    private func waves(for seconds: Double, seen rate: Double = 60, _ way: (Double) -> CGPoint) -> Int {
        var hand = HandWave(Self.numbers), found = 0
        for step in 0 ... Int(seconds * rate) where hand.move(to: way(Double(step) / rate), now: 100 + Double(step) / rate) != nil { found += 1 }
        return found
    }
    private func shake(_ reach: Double, _ times: Double, angle: Double = 0) -> (Double) -> CGPoint {
        { CGPoint(x: 700 + reach * sin($0 * times * 2 * .pi) * cos(angle), y: 500 + reach * sin($0 * times * 2 * .pi) * sin(angle)) }
    }

    @Test(arguments: [0, 0.7, 1.57, 2.4], [30.0, 60, 120])
    func toAndFroIsAWaveWhicheverWayItGoes(angle: Double, seen: Double) {
        #expect(waves(for: 1.2, seen: seen, shake(60, 3.5, angle: angle)) == 1)
        #expect(waves(for: 1.2, seen: seen, shake(250, 4, angle: angle)) == 1, "a big one")
    }

    @Test func everythingElseIsNone() {
        #expect(waves(for: 1) { CGPoint(x: 1400 * $0, y: 300 + 90 * $0) } == 0, "you go somewhere")
        #expect(waves(for: 1) { CGPoint(x: 900 * min($0, 1 - $0), y: 300) } == 0, "you go there and come back")
        #expect(waves(for: 3) { CGPoint(x: 600 + 80 * cos($0 * 5 * .pi), y: 500 + 80 * sin($0 * 5 * .pi)) } == 0, "you go round something")
        #expect(waves(for: 6, shake(200, 0.8)) == 0, "you go to and fro between two things")
        #expect(waves(for: 3, shake(9, 7)) == 0, "your hand trembles")
        #expect(waves(for: 3) { _ in CGPoint(x: 5, y: 5) } == 0)
    }

    @Test func oneWaveIsOneHoweverLongItIs() {
        #expect(waves(for: 6, shake(80, 4)) == 1)
        #expect(waves(for: 5) { shake(80, 4)($0 < 1.5 ? $0 : max(1.5, $0 - 1.5)) } == 2, "your hand rested, and waved again")
        #expect(waves(for: 5) { $0 < 1.5 || $0 > 3 ? shake(80, 4)($0) : CGPoint(x: 700 + 400 * ($0 - 1.5), y: 500) } == 2, "it went somewhere, and waved again")
    }

    @Test func whatComesBackIsWhereYourHandWent() throws {
        var hand = HandWave(Self.numbers), line: [CGPoint]?
        for step in 0 ..< 80 where line == nil { line = hand.move(to: shake(60, 4)(Double(step) / 60), now: Double(step) / 60) }
        let xs = try #require(line).map(\.x)
        #expect(try #require(xs.min()) < 645 && (try #require(xs.max())) > 755)
    }
}
