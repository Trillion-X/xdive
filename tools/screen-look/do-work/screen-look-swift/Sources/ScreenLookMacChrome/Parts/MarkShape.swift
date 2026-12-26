import CoreGraphics
import Foundation

/// One mark as lines a hand would draw, in the caller's own points. Pure: the same input always gives the same lines.
public struct MarkShape: Equatable, Sendable {
    /// The strokes in the order a hand draws them. Each is a centre line of evenly spaced points.
    public var strokes: [[CGPoint]]
    /// A flat area instead of ink: the highlight's swipes and the cover. Empty for ink.
    public var areas: [CGRect]
    /// Of all strokes, pen lifts not counted.
    public var length: CGFloat
    /// Everything it covers, with the ink's width.
    public var bounds: CGRect
    /// True for a cover: its areas are opaque and hide what is under them. A highlight's areas are translucent.
    public var covers: Bool

    /// Builds a shape. `inflate` is half the ink's width, added round every stroke point for `bounds`.
    public init(strokes: [[CGPoint]], areas: [CGRect], inflate: CGFloat, covers: Bool = false) {
        self.strokes = strokes
        self.areas = areas
        self.covers = covers
        self.length = strokes.reduce(0) { $0 + MarkShape.length(of: $1) }
        var box = CGRect.null
        for stroke in strokes {
            for point in stroke {
                box = box.union(CGRect(x: point.x - inflate, y: point.y - inflate, width: inflate * 2, height: inflate * 2))
            }
        }
        for area in areas { box = box.union(area) }
        self.bounds = box.isNull ? .zero : box
    }

    /// Nothing to draw.
    public static let empty = MarkShape(strokes: [], areas: [], inflate: 0)

    /// Where the pen is when this part (0...1) of the mark is drawn. Between two strokes it jumps at once.
    public func pen(at drawn: Double) -> CGPoint {
        guard let first = strokes.first?.first else { return .zero }
        let part = drawn.isFinite ? min(max(drawn, 0), 1) : 0
        var left = length * CGFloat(part)
        var last = first
        for stroke in strokes where !stroke.isEmpty {
            var previous = stroke[0]
            if left <= 0 { return previous }
            for point in stroke.dropFirst() {
                let step = MarkShape.distance(previous, point)
                if step >= left, step > 0 {
                    return MarkShape.mix(previous, point, left / step)
                }
                left -= step
                previous = point
            }
            last = previous
        }
        return last
    }

    // MARK: - Shapes

    /// A loop round the thing, close to it and with its corners inside: nearly an ellipse, squarer the longer the thing is.
    public static func circle(_ thing: CGRect, seed: String, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        let room = CGFloat(look.room.circle), inner = CGFloat(look.hand.inner) * room
        let halfWidth = thing.width / 2, halfHeight = thing.height / 2
        let exponent = superExponent(halfWidth / (halfWidth + inner), halfHeight / (halfHeight + inner))
        let samples = 720
        let outline = (0..<samples).map { index -> CGPoint in
            let angle = CGFloat(look.hand.startsAt) * .pi / 180 + 2 * .pi * CGFloat(index) / CGFloat(samples)
            let x = cos(angle), y = sin(angle)
            let reach = pow(pow(abs(x), exponent) + pow(abs(y), exponent), -1 / exponent)
            return CGPoint(x: thing.midX + (halfWidth + room) * x * reach, y: thing.midY + (halfHeight + room) * y * reach)
        }
        return byHand(round: outline, seed: seed, look)
    }

    /// A rounded box round the thing, drawn from its top left corner.
    public static func box(_ thing: CGRect, seed: String, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        let rect = thing.insetBy(dx: -CGFloat(look.room.box), dy: -CGFloat(look.room.box))
        return byHand(round: roundedOutline(rect, radius: min(CGFloat(look.box.cornerRadius), rect.width / 2, rect.height / 2)), seed: seed, look)
    }

    /// A hand goes once round a closed outline (clockwise on screen) and a little further. It comes in from outside and
    /// leaves to the outside, so its two ends cross, and it wanders a little on the way.
    private static func byHand(round outline: [CGPoint], seed: String, _ look: MarkLook) -> MarkShape {
        let hand = look.hand
        let turn = evenly(outline + [outline[0]], look)
        let steps = turn.count - 1
        guard steps > 2 else { return .empty }
        let around = length(of: turn), step = around / CGFloat(steps)
        let further = min(CGFloat(hand.further) * around, CGFloat(hand.furtherMost))
        let total = around + further
        // Round something small the ends are small too.
        let ends = further / CGFloat(hand.furtherMost)
        let phaseA = CGFloat(unit(seed, "a")) * 2 * .pi, phaseB = CGFloat(unit(seed, "b")) * 2 * .pi
        let line = (0...Int(total / step)).map { index -> CGPoint in
            let walked = CGFloat(index) * step, at = index % steps
            let before = turn[(at + steps - 1) % steps], after = turn[at + 1]
            let long = max(distance(before, after), 1e-9)
            let wander = 0.6 * sin(4 * .pi * walked / total + phaseA) + 0.4 * sin(6 * .pi * walked / total + phaseB)
            let out = CGFloat(hand.wander) * wander
                + CGFloat(hand.comesFrom) * ends * (1 - smoothstep(0, further, walked))
                + CGFloat(hand.goesTo) * ends * smoothstep(around, total, walked)
            return CGPoint(x: turn[at].x + (after.y - before.y) / long * out, y: turn[at].y - (after.x - before.x) / long * out)
        }
        return ink([line], look)
    }

    /// One stroke under the thing, a few points longer on both sides, with the slightest bow.
    public static func underline(_ thing: CGRect, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        let y = thing.maxY + CGFloat(look.room.underline)
        let left = thing.minX - CGFloat(look.underline.reach)
        let right = thing.maxX + CGFloat(look.underline.reach)
        let bow = CGFloat(look.underline.bow)
        let line = (0...24).map { index -> CGPoint in
            let u = CGFloat(index) / 24
            return CGPoint(x: left + (right - left) * u, y: y + bow * sin(.pi * u))
        }
        return ink([evenly(line, look)], look)
    }

    /// Crosses the thing out: one stroke through a line of words, and two from corner to corner through anything else.
    public static func cross(_ thing: CGRect, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        let rows = look.cross, out = thing.insetBy(dx: -CGFloat(rows.reach), dy: -CGFloat(rows.reach))
        func stroke(_ from: CGPoint, _ to: CGPoint) -> [CGPoint] {
            let long = max(distance(from, to), 1e-9)
            return evenly((0...24).map { index in
                let u = CGFloat(index) / 24, on = mix(from, to, u), bow = CGFloat(rows.bow) * sin(.pi * u)
                return CGPoint(x: on.x + (to.y - from.y) / long * bow, y: on.y - (to.x - from.x) / long * bow)
            }, look)
        }
        if thing.height < CGFloat(look.highlight.lineHeight) * 2, thing.width > thing.height * CGFloat(rows.wide) {
            return ink([stroke(CGPoint(x: out.minX, y: thing.midY + CGFloat(rows.rise)), CGPoint(x: out.maxX, y: thing.midY - CGFloat(rows.rise)))], look)
        }
        return ink([stroke(out.origin, CGPoint(x: out.maxX, y: out.maxY)), stroke(CGPoint(x: out.maxX, y: out.minY), CGPoint(x: out.minX, y: out.maxY))], look)
    }

    /// Flat swipes over the thing: one for each `highlight.lineHeight` of its height, each with its centre line for the pen.
    public static func highlight(_ thing: CGRect, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        let over = thing.insetBy(dx: -CGFloat(look.room.highlight), dy: -CGFloat(look.room.highlight))
        let count = max(1, Int(thing.height / CGFloat(look.highlight.lineHeight)))
        let between = CGFloat(look.highlight.between)
        let height = (over.height - between * CGFloat(count - 1)) / CGFloat(count)
        return areas((0..<count).map { CGRect(x: over.minX, y: over.minY + (height + between) * CGFloat($0), width: over.width, height: height) }, look)
    }

    /// A flat, opaque area over the thing.
    public static func cover(_ thing: CGRect, _ look: MarkLook) -> MarkShape {
        guard valid(thing) else { return .empty }
        return areas([thing.insetBy(dx: -CGFloat(look.room.cover), dy: -CGFloat(look.room.cover))], covers: true, look)
    }

    /// Areas are filled from left to right, so the pen goes along the middle of each.
    private static func areas(_ areas: [CGRect], covers: Bool = false, _ look: MarkLook) -> MarkShape {
        let middles = areas.map { evenly([CGPoint(x: $0.minX, y: $0.midY), CGPoint(x: $0.maxX, y: $0.midY)], look) }
        return MarkShape(strokes: middles, areas: areas, inflate: 0, covers: covers)
    }

    /// A line, or an arrow, from the edge of the first thing to the edge of the second, never through either. The arrow's
    /// head is a second stroke. Things that overlap or touch still get a short line.
    public static func line(from: CGRect, to: CGRect, arrow: Bool, _ look: MarkLook) -> MarkShape {
        guard valid(from), valid(to) else { return .empty }
        let first = CGPoint(x: from.midX, y: from.midY), second = CGPoint(x: to.midX, y: to.midY)
        let span = distance(first, second)
        let along = span > 1e-9 ? CGPoint(x: (second.x - first.x) / span, y: (second.y - first.y) / span) : CGPoint(x: 1, y: 0)
        // Where it leaves the first thing and where it reaches the second, both from the first one's middle.
        var leaves = toEdge(from, along) + CGFloat(look.arrow.gap), arrives = span - toEdge(to, along) - CGFloat(look.arrow.gap)
        if arrives - leaves < 6 { leaves = span / 2 - 3; arrives = span / 2 + 3 }
        let start = CGPoint(x: first.x + along.x * leaves, y: first.y + along.y * leaves)
        let end = CGPoint(x: first.x + along.x * arrives, y: first.y + along.y * arrives)
        // It bows to the side that is up on the screen, and to the left when it goes straight up or down.
        let bow = min(CGFloat(look.arrow.bow) * (arrives - leaves), CGFloat(look.arrow.bowMost)) * (along.x < 0 ? -2 : 2)
        let side = abs(along.x) < 1e-9 ? CGPoint(x: -1, y: 0) : CGPoint(x: along.y, y: -along.x)
        let control = CGPoint(x: (start.x + end.x) / 2 + side.x * bow, y: (start.y + end.y) / 2 + side.y * bow)
        let curve = (0...48).map { index -> CGPoint in
            let t = CGFloat(index) / 48
            return mix(mix(start, control, t), mix(control, end, t), t)
        }
        guard arrow else { return ink([evenly(curve, look)], look) }
        // The curve comes in from its control point, so the head opens back that way. A short arrow has a small head.
        let back = atan2(control.y - end.y, control.x - end.x), open = CGFloat(look.arrow.headDegrees) * .pi / 180
        let size = min(CGFloat(look.arrow.head), (arrives - leaves) / 2)
        let wings = [back + open, back - open].map { CGPoint(x: end.x + size * cos($0), y: end.y + size * sin($0)) }
        return ink([evenly(curve, look), evenly([wings[0], end], look) + evenly([end, wings[1]], look).dropFirst()], look)
    }

    /// Any points: a person's own line, or a trail. Smooth (Catmull-Rom) through them, evenly spaced again.
    public static func points(_ points: [CGPoint], _ look: MarkLook) -> MarkShape {
        guard !points.isEmpty, points.allSatisfy(valid) else { return .empty }
        var kept = points
        if kept.count > look.points.thinAbove {
            kept = thin(kept, by: CGFloat(look.points.thinBy))
        }
        return ink([evenly(smooth(kept), look)], look)
    }

    /// An SVG path (`d`), the field it was drawn in (`view`, or 100 by 100) fitted into `box` (uniform scale, centred). Nil when the
    /// text is not a path.
    public static func path(_ d: String, view: CGSize? = nil, in box: CGRect, _ look: MarkLook) -> MarkShape? {
        guard let pieces = MarkPath.pieces(d) else { return nil }
        let view = view ?? CGSize(width: 100, height: 100)
        guard valid(box), box.width > 0, box.height > 0, view.width > 0, view.height > 0 else { return .empty }
        let scale = min(box.width / view.width, box.height / view.height)
        func place(_ point: CGPoint) -> CGPoint {
            CGPoint(x: box.midX + (point.x - view.width / 2) * scale, y: box.midY + (point.y - view.height / 2) * scale)
        }
        var strokes: [[CGPoint]] = []
        var left = mostPoints
        var last = CGPoint.zero
        /// Points about one apart, and never more than are left.
        func walk(_ long: CGFloat, _ point: (CGFloat) -> CGPoint) {
            let count = min(max(1, Int(min(long, CGFloat(mostPoints)).rounded(.up))), left)
            guard count > 0 else { return }
            strokes[strokes.count - 1] += (1...count).map { point(CGFloat($0) / CGFloat(count)) }
            left -= count
        }
        for piece in pieces {
            let from = last
            switch piece {
            case .move(let point):
                last = place(point)
                if left > 0 { strokes.append([last]) }
                left = max(left - 1, 0)
            case .line(let point):
                last = place(point)
                let end = last
                walk(distance(from, end)) { mix(from, end, $0) }
            case .curve(let first, let second, let point):
                last = place(point)
                let end = last, c1 = place(first), c2 = place(second)
                walk(distance(from, c1) + distance(c1, c2) + distance(c2, end)) { t in
                    let u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    return CGPoint(x: a * from.x + b * c1.x + c * c2.x + d * end.x, y: a * from.y + b * c1.y + c * c2.y + d * end.y)
                }
            }
        }
        return ink(strokes, look)
    }

    // MARK: - Helpers shared by the shapes

    static func ink(_ strokes: [[CGPoint]], _ look: MarkLook) -> MarkShape {
        MarkShape(strokes: strokes, areas: [], inflate: CGFloat(look.ink.width) / 2 + CGFloat(look.ink.casingWidth))
    }

    /// The most points one line is drawn with.
    static let mostPoints = 20_000

    /// A place on a screen: a number, and not a million points away.
    static func valid(_ point: CGPoint) -> Bool {
        abs(point.x) < 1_000_000 && abs(point.y) < 1_000_000
    }

    static func valid(_ rect: CGRect) -> Bool {
        valid(rect.origin) && valid(CGPoint(x: rect.maxX, y: rect.maxY)) && rect.width >= 0 && rect.height >= 0
    }

    /// The line again with its points `draw.spacing` apart, its first and last point where they were.
    static func evenly(_ line: [CGPoint], _ look: MarkLook) -> [CGPoint] {
        guard let first = line.first, line.count > 1 else { return line }
        var lengths: [CGFloat] = [0]
        for index in 1..<line.count { lengths.append(lengths[index - 1] + distance(line[index - 1], line[index])) }
        let total = lengths[lengths.count - 1]
        guard total > 0 else { return [first] }
        let count = Int(min(max(total / CGFloat(look.draw.spacing), 1), CGFloat(mostPoints)).rounded())
        var index = 1
        return (0...count).map { part in
            let target = total * CGFloat(part) / CGFloat(count)
            while index < line.count - 1, lengths[index] < target { index += 1 }
            let span = lengths[index] - lengths[index - 1]
            return mix(line[index - 1], line[index], span > 0 ? min(max((target - lengths[index - 1]) / span, 0), 1) : 0)
        }
    }

    static func length(of line: [CGPoint]) -> CGFloat {
        guard line.count > 1 else { return 0 }
        var total: CGFloat = 0
        for index in 1..<line.count { total += distance(line[index - 1], line[index]) }
        return total
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    static func mix(_ a: CGPoint, _ b: CGPoint, _ fraction: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
    }

    static func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// How far it is from a rectangle's middle to its edge in the direction `along` (or straight back).
    static func toEdge(_ rect: CGRect, _ along: CGPoint) -> CGFloat {
        min(abs(along.x) > 1e-9 ? rect.width / 2 / abs(along.x) : .infinity, abs(along.y) > 1e-9 ? rect.height / 2 / abs(along.y) : .infinity)
    }

    /// The exponent n in |x|^n + |y|^n = 1 for which the corner (x, y) is just inside, found by halving from 2 to 12.
    static func superExponent(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
        func corner(_ n: CGFloat) -> CGFloat { pow(x, n) + pow(y, n) }
        if corner(2) <= 1 { return 2 }
        if corner(12) > 1 { return 12 }
        var low: CGFloat = 2, high: CGFloat = 12
        for _ in 0..<30 {
            let middle = (low + high) / 2
            if corner(middle) <= 1 { high = middle } else { low = middle }
        }
        return high
    }

    /// The outline of a rounded rectangle, clockwise on screen from where its top edge begins.
    static func roundedOutline(_ rect: CGRect, radius: CGFloat) -> [CGPoint] {
        let inner = rect.insetBy(dx: radius, dy: radius)
        let corners = [CGPoint(x: inner.maxX, y: inner.minY), CGPoint(x: inner.maxX, y: inner.maxY),
                       CGPoint(x: inner.minX, y: inner.maxY), CGPoint(x: inner.minX, y: inner.minY)]
        return [CGPoint(x: inner.minX, y: rect.minY)] + corners.enumerated().flatMap { quarter, corner in
            (0...16).map { index -> CGPoint in
                let angle = (CGFloat(quarter) - 1 + CGFloat(index) / 16) * .pi / 2
                return CGPoint(x: corner.x + radius * cos(angle), y: corner.y + radius * sin(angle))
            }
        }
    }

    /// A stable hash of the seed, the same on every run (never `Hasher`, which is random per process).
    static func hash(_ text: String) -> UInt64 {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x100000001b3
        }
        return value
    }

    /// A number from 0 to 1 that is the same for the same seed and salt.
    static func unit(_ seed: String, _ salt: String) -> Double {
        Double(hash(seed + "/" + salt) % 100_000) / 100_000
    }

    /// Catmull-Rom through the points, eight parts to each gap.
    static func smooth(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var out: [CGPoint] = []
        for index in 0..<(points.count - 1) {
            let p0 = points[max(index - 1, 0)], p1 = points[index]
            let p2 = points[index + 1], p3 = points[min(index + 2, points.count - 1)]
            for step in 0..<8 {
                let t = CGFloat(step) / 8
                let t2 = t * t, t3 = t2 * t
                func axis(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                    0.5 * (2 * b + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
                }
                out.append(CGPoint(x: axis(p0.x, p1.x, p2.x, p3.x), y: axis(p0.y, p1.y, p2.y, p3.y)))
            }
        }
        out.append(points[points.count - 1])
        return out
    }

    /// Ramer-Douglas-Peucker: keeps the points that together stay within `by` of every point taken out.
    static func thin(_ points: [CGPoint], by tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        let limit = tolerance * tolerance
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var pending = [(0, points.count - 1)]
        points.withUnsafeBufferPointer { p in
            while let next = pending.popLast() {
                let (from, to) = next
                let a = p[from], b = p[to]
                let dx = b.x - a.x, dy = b.y - a.y
                let squared = dx * dx + dy * dy
                var farthest = -1
                var farDistance = limit
                for index in (from + 1)..<max(to, from + 1) {
                    // The squared distance from the point to the segment: no square root on the hot path.
                    let px = p[index].x - a.x, py = p[index].y - a.y
                    let t = squared > 0 ? min(max((px * dx + py * dy) / squared, 0), 1) : 0
                    let ex = px - dx * t, ey = py - dy * t
                    let offset = ex * ex + ey * ey
                    if offset > farDistance {
                        farDistance = offset
                        farthest = index
                    }
                }
                if farthest >= 0 {
                    keep[farthest] = true
                    pending.append((from, farthest))
                    pending.append((farthest, to))
                }
            }
        }
        return points.indices.filter { keep[$0] }.map { points[$0] }
    }
}
