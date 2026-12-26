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
    /// Each time it turned: when, which way it had gone, and over which points.
    private var turns: [(at: Double, went: CGVector, over: [CGPoint])] = []
    /// You were told of this wave. However long it goes on, it is that one, until your hand rests or does something else.
    private var isTold = false

    public init(_ numbers: Numbers) { self.numbers = numbers }

    /// Your pointer is there now. The answer is where your hand went, once that was a wave.
    public mutating func move(to point: CGPoint, now: Double) -> [CGPoint]? {
        guard point != way.last else { return nil }
        way.append(point)
        if Self.far(way[0], point) >= Self.far(way[0], way[farthest]) { farthest = way.count - 1 }
        guard Self.far(way[farthest], point) >= numbers.back else { return nil }
        turned(now: now)
        turns.removeAll { now - $0.at > numbers.seconds }
        if turns.count < 2 { isTold = false }
        guard turns.count >= numbers.turns, !isTold else { return nil }
        isTold = true
        // The way to the first turn can start across the screen. The wave lies between turns.
        return turns.dropFirst().flatMap(\.over)
    }

    /// It does something else now.
    public mutating func stop() { (way, farthest, turns, isTold) = ([], 0, [], false) }

    private mutating func turned(now: Double) {
        let (start, end, gone) = (way[0], way[farthest], Array(way[...farthest])), straight = Self.far(start, end)
        let went = CGVector(dx: (end.x - start.x) / max(straight, 1), dy: (end.y - start.y) / max(straight, 1))
        let long = zip(gone, gone.dropFirst()).reduce(0) { $0 + Self.far($1.0, $1.1) }
        let isStraight = straight >= numbers.least && long <= straight * numbers.bends
        if let last = turns.last?.went, !isStraight || last.dx * went.dx + last.dy * went.dy > -0.7 { turns = [] }
        if isStraight { turns.append((now, went, gone)) }
        (way, farthest) = (Array(way[farthest...]), 0)
        farthest = way.indices.max { Self.far(way[0], way[$0]) < Self.far(way[0], way[$1]) } ?? 0
    }

    private static func far(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
