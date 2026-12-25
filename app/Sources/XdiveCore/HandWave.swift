import CoreGraphics
import Foundation

/// Knows a wave: your hand goes to and fro a few times in one go, as it does when it says "over here". Going places, going back
/// once and going round never are one. Points are the screen's own. The same hand always gives the same answer.
public struct HandWave: Sendable {
    /// Rows of the look (`wave.json`), never numbers from here.
    public struct Numbers: Codable, Equatable, Sendable {
        /// So many times it turns back, all within `seconds`.
        public var turns: Int
        public var seconds: Double
        /// How far it goes each time, at least.
        public var least: Double
        /// How much longer than the straight way its own way is, at most. Half a circle is 1.57.
        public var bends: Double
        /// How far it has come back when it counts as turned.
        public var back: Double

        public init(turns: Int, seconds: Double, least: Double, bends: Double, back: Double) {
            (self.turns, self.seconds, self.least, self.bends, self.back) = (turns, seconds, least, bends, back)
        }
    }

    private let numbers: Numbers
    /// The way it goes now: every point since it last turned, and the farthest of them.
    private var way: [CGPoint] = []
    private var farthest = 0
    /// Each time it turned, and which way it had gone before.
    private var turns: [(at: Double, went: CGVector)] = []
    /// Where it went since it began to wave.
    private var line: [CGPoint] = []

    public init(_ numbers: Numbers) { self.numbers = numbers }

    /// Your pointer is there now. The answer is where your hand went, once that was a wave.
    public mutating func move(to point: CGPoint, now: Double) -> [CGPoint]? {
        guard point != way.last else { return nil }
        way.append(point)
        if Self.far(way[0], point) >= Self.far(way[0], way[farthest]) { farthest = way.count - 1 }
        guard Self.far(way[farthest], point) >= numbers.back else { return nil }
        turned(now: now)
        turns.removeAll { now - $0.at > numbers.seconds }
        guard turns.count >= numbers.turns else { return nil }
        defer { stop() }
        return line
    }

    /// It does something else now.
    public mutating func stop() { (way, farthest, turns, line) = ([], 0, [], []) }

    private mutating func turned(now: Double) {
        let (start, end, gone) = (way[0], way[farthest], Array(way[...farthest])), straight = Self.far(start, end)
        let went = CGVector(dx: (end.x - start.x) / max(straight, 1), dy: (end.y - start.y) / max(straight, 1))
        let long = zip(gone, gone.dropFirst()).reduce(0) { $0 + Self.far($1.0, $1.1) }
        let isBack = turns.last.map { $0.went.dx * went.dx + $0.went.dy * went.dy < -0.7 } ?? true
        if straight < numbers.least || long > straight * numbers.bends || !isBack { (turns, line) = ([], []) }
        if straight >= numbers.least, long <= straight * numbers.bends {
            turns.append((now, went))
            line += gone
        }
        (way, farthest) = (Array(way[farthest...]), 0)
        farthest = way.indices.max { Self.far(way[0], way[$0]) < Self.far(way[0], way[$1]) } ?? 0
    }

    private static func far(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
