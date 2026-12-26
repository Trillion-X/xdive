import CoreGraphics
import Foundation

/// What your hand means while you hold the talk key: nothing, or loops around things. A loop is meant only when the hand goes round
/// without stopping: it turns one way and comes back to where it began. Going places, going back and forth and shaking never are
/// one. Points are the screen's own, Y down. Nothing here draws or waits: the same hand always gives the same loops.
public struct HandLoops: Sendable {
    /// Rows of the look (`hand-loops.json`), never numbers from here.
    public struct Numbers: Codable, Equatable, Sendable {
        /// The hand is looked at once every so many points.
        public var step: Double
        /// A loop is at least this wide and this high.
        public var least: Double
        /// How far the hand has turned, in degrees: until its ink shows, until a loop can be closed, and until it can be when you let go.
        public var shows: Double
        public var closes: Double
        public var closesAtEnd: Double
        /// How near its ends are then, as a part of its size, and when you let go.
        public var near: Double
        public var nearAtEnd: Double
        /// How much of its box a loop fills at least. Going back and forth fills nothing.
        public var fills: Double
        /// Whoever stands this long was going somewhere. A whole loop takes no longer than `seconds`.
        public var stands: Double
        public var seconds: Double
        /// How long the ink takes to go round the thing you meant, how long it stays when you were done, and how long it waits for an answer.
        public var settles: Double
        public var lingers: Double
        public var waits: Double

        public init(step: Double, least: Double, shows: Double, closes: Double, closesAtEnd: Double, near: Double, nearAtEnd: Double,
                    fills: Double, stands: Double, seconds: Double, settles: Double = 0, lingers: Double = 0, waits: Double = 0) {
            self.step = step
            self.least = least
            self.shows = shows
            self.closes = closes
            self.closesAtEnd = closesAtEnd
            self.near = near
            self.nearAtEnd = nearAtEnd
            self.fills = fills
            self.stands = stands
            self.seconds = seconds
            self.settles = settles
            self.lingers = lingers
            self.waits = waits
        }
    }

    /// The loops that are closed, the first one first, as the hand was seen.
    public private(set) var closed: [[CGPoint]] = []
    /// The loop you are drawing, as soon as it is clear that it is one.
    public var open: [CGPoint]? { begins.map { seen($0, points.count - 1) } }

    private let numbers: Numbers
    /// Where the hand went since it last stood or closed a loop, and how far it had turned in all at each point, in degrees.
    private var points: [CGPoint] = []
    private var turned: [Double] = []
    private var times: [Double] = []
    /// When the hand was last looked at.
    private var looked = 0.0
    /// Where the hand was really seen. The points between lie on the straight way from one to the next.
    private var isSeen: [Bool] = []
    /// Where the loop that is being drawn begins.
    private var begins: Int?
    /// The best place to close it so far. The hand may still come nearer.
    private var closes: (from: Int, to: Int, gap: Double)?

    public init(_ numbers: Numbers) { self.numbers = numbers }

    /// The hand is at `point` now. True when a loop was closed by then.
    @discardableResult
    public mutating func move(to point: CGPoint, now: Double) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        defer { looked = now }
        guard let last = points.last, let time = times.last else {
            begin(at: point, now)
            return false
        }
        let far = hypot(point.x - last.x, point.y - last.y)
        // It stood as long as it was seen in one place. A busy Mac looks seldom, and what goes on between two looks hasn't stood.
        if (far < numbers.step ? now : looked) - time > numbers.stands {
            let isClosed = close()
            begin(at: point, now)
            return isClosed
        }
        guard far >= numbers.step else { return false }
        // A fast hand is seen seldom. Between two looks it went straight.
        let steps = min(Int(far / numbers.step), Self.mostSteps)
        for one in 1 ... steps {
            let part = Double(one) / Double(steps)
            add(CGPoint(x: last.x + (point.x - last.x) * part, y: last.y + (point.y - last.y) * part), time + (now - time) * part, isSeen: one == steps)
        }
        if let best = beginning(near: numbers.near, turned: numbers.closes), best.gap < closes?.gap ?? .infinity {
            closes = (best.from, points.count - 1, best.gap)
        } else if let closes, points.count - 1 - closes.to > Self.goesOn {
            return close()
        }
        begins = closes?.from ?? beginningToTurn
        return false
    }

    /// You let go. A loop that is nearly closed is one. True when that closed it.
    @discardableResult
    public mutating func end() -> Bool {
        if closes == nil, let best = beginning(near: numbers.nearAtEnd, turned: numbers.closesAtEnd) { closes = (best.from, points.count - 1, best.gap) }
        defer { (points, turned, times, isSeen, begins) = ([], [], [], [], nil) }
        return close()
    }

    private mutating func begin(at point: CGPoint, _ time: Double) {
        (points, turned, times, isSeen, begins, closes) = ([point], [0], [time], [true], nil, nil)
    }

    private mutating func add(_ point: CGPoint, _ time: Double, isSeen: Bool) {
        turned.append(points.count > 1 ? turned[points.count - 1] + Self.turn(points[points.count - 2], points[points.count - 1], point) : 0)
        points.append(point)
        times.append(time)
        self.isSeen.append(isSeen)
    }

    private func seen(_ from: Int, _ to: Int) -> [CGPoint] { (from ... to).filter { $0 == from || $0 == to || isSeen[$0] }.map { points[$0] } }

    private mutating func close() -> Bool {
        guard let (from, to, _) = closes else { return false }
        let loop = seen(from, to)
        // Round and round the same thing is still that thing.
        if closed.last.map({ Self.isSame(Self.box($0), Self.box(loop)) }) != true { closed.append(loop) }
        // What the hand did since then may already belong to the next.
        (points, turned, times, isSeen) = (Array(points[to...]), Array(turned[to...]), Array(times[to...]), Array(isSeen[to...]))
        (begins, closes) = (nil, nil)
        return true
    }

    /// Where the loop began that ends here: the point nearest to here from which the hand went round something.
    private func beginning(near: Double, turned least: Double) -> (from: Int, gap: Double)? {
        guard let end = points.last, let all = turned.last, let now = times.last else { return nil }
        var best: (from: Int, gap: Double)?, box = CGRect(origin: end, size: .zero), area = 0.0
        for from in points.indices.dropLast().reversed() where now - times[from] <= numbers.seconds {
            let (point, next) = (points[from], points[from + 1])
            box = box.union(CGRect(origin: point, size: .zero))
            area += (point.x * next.y - next.x * point.y) / 2
            guard abs(all - turned[from]) >= least, min(box.width, box.height) >= numbers.least else { continue }
            let gap: Double = hypot(point.x - end.x, point.y - end.y) / hypot(box.width, box.height)
            let filled = abs(area + (end.x * point.y - point.x * end.y) / 2) / (box.width * box.height)
            if gap <= near, filled >= numbers.fills, gap < best?.gap ?? .infinity { best = (from, gap) }
        }
        return best
    }

    /// Where the hand began to turn one way, once it has turned far enough to be going round.
    private var beginningToTurn: Int? {
        guard let all = turned.last else { return nil }
        var from = points.count - 1
        for at in points.indices.reversed() where abs(all - turned[at]) > abs(all - turned[from]) { from = at }
        guard abs(all - turned[from]) >= numbers.shows else { return nil }
        let box = Self.box(points[from...])
        return min(box.width, box.height) >= numbers.least ? from : nil
    }

    public static func box(_ points: some Sequence<CGPoint>) -> CGRect {
        points.reduce(.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    private static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        let both = a.intersection(b), all = a.union(b)
        return !both.isNull && both.width * both.height >= all.width * all.height / 3
    }

    /// How far the way from a to b turns to go on to c, in degrees: to the right is more than 0.
    private static func turn(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Double {
        let (x, y, z, w) = (b.x - a.x, b.y - a.y, c.x - b.x, c.y - b.y)
        return atan2(x * w - y * z, x * z + y * w) * 180 / .pi
    }

    /// A jump across a wide wall of screens is still only so many steps.
    private static let mostSteps = 400
    /// How many steps the hand may go on before a loop is closed where it was nearest.
    private static let goesOn = 4
}
