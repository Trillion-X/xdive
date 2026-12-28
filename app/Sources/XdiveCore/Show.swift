import CoreGraphics
import Foundation

/// A film that plays on the person's own desktop, as rows: who is in it, where they go, what they say and draw, the light, the
/// metal and the hall. Nothing here looks at a clock or a screen: one moment on one stage is always the same picture.
/// Lengths are units (`ShowStage.unit`). Times are seconds from the start.
public struct Show: Codable, Sendable, Equatable {
    /// Somebody in the film: an AI by its product's logo, or a friend by their picture.
    public struct Player: Codable, Sendable, Equatable {
        public var name: String
        public var logo: String?
        public var picture: String?
        public var colour: String
        /// What a friend has on their desktop, painted for the film.
        public var desk: String?
    }

    /// A place. Without `of`, `x` and `y` are shares of the stage. With it they are units from there: "middle", "pointer" (the
    /// person's own), "window" (their front one), "page" or a player. `turn` and `far` put it on a ring around that, 0 degrees being
    /// right; `flat` presses the ring together from above.
    public struct Spot: Codable, Sendable, Equatable {
        public var of: String?
        public var x, y, turn, far, flat: Double?

        public init(of: String? = nil, x: Double? = nil, y: Double? = nil, turn: Double? = nil, far: Double? = nil, flat: Double? = nil) {
            (self.of, self.x, self.y, self.turn, self.far, self.flat) = (of, x, y, turn, far, flat)
        }
    }

    /// A flight. `by`: how far it swings out to the side after a third and after two thirds of the way, as shares of the way.
    /// "you" flies nowhere: the person's own pointer is theirs. It only draws.
    public struct Move: Codable, Sendable, Equatable {
        /// The way is drawn in the colour of whoever flies it. It is gone at `until`; with `into` it runs together there first.
        public struct Ink: Codable, Sendable, Equatable {
            public var until: Double
            public var into: Spot?
            /// How many times as wide as usual.
            public var wide: Double?
        }
        public var who: String
        public var at, takes: Double
        public var from: Spot?
        public var to: Spot
        public var by: [Double]?
        public var ease: ShowEase?
        public var goes: Bool?
        /// Its arrow points at what the place is measured from.
        public var points: Bool?
        /// It goes round that, from one `turn` to the next, instead of straight.
        public var round: Bool?
        public var ink: Ink?
    }

    /// Something a cursor does on the spot: a row of `motions.json`. `ring`: a click's ring goes out from its tip.
    public struct Act: Codable, Sendable, Equatable {
        public var who: String
        public var at: Double
        public var does: String?
        public var much: Double?
        public var ring: Bool?
    }

    /// The card is open. `says`: the words in it, which its voice says; `speaks`: how long the voice is heard.
    public struct Card: Codable, Sendable, Equatable {
        public var who: String
        public var at, until: Double
        public var says: String?
        public var speaks: Double?
    }

    /// One line of the film, in the lower part of the stage.
    public struct Words: Codable, Sendable, Equatable {
        public var at, until: Double
        public var say: String
        public var y: Double
        public var size: Double
        /// It is the product's own name: lowercase, in the brand's type.
        public var brand: Bool?
    }

    /// Where they click, when they haven't after a while: words in the middle of the ring everybody drew around them, and circles that go
    /// out from there. `after`: seconds of waiting. `every`: how often a circle begins, and `far`: how far it goes. `up`: the words stand so
    /// far above the middle, where their own pointer and its card leave room.
    public struct Cue: Codable, Sendable, Equatable {
        public var after, size, up, every, far: Double
        public var say: String

        /// How much of it is there after so long a wait. Nobody waits: nothing.
        public func shown(waited: Double?) -> Double { waited.map { min(max(($0 - after) / 0.4, 0), 1) } ?? 0 }

        /// The circles on their way, each by how far it has come, 0 to 1.
        public func circles(waited: Double) -> [Double] {
            let since = (waited - after) / every
            return since < 0 ? [] : [since, since - 0.5].filter { $0 >= 0 }.map { $0.truncatingRemainder(dividingBy: 1) }
        }
    }

    /// The page everybody works on, and when each part of it is there.
    public struct Page: Codable, Sendable, Equatable {
        public struct Part: Codable, Sendable, Equatable {
            public var at, takes: Double
            public var part: String
        }
        public var at, until: Double
        public var on: Spot
        public var size: [Double]
        public var parts: [Part]
    }

    /// The house lights and the lamp. What a cue leaves out stays as it was.
    public struct Light: Codable, Sendable, Equatable {
        public var at, takes: Double
        public var ease: ShowEase?
        /// How dark the desktop is, how much of that the light takes away again, and how soft the desktop is, all 0 to 1.
        public var dark, lifts, soft: Double?
        /// The beam in the air, the pool it makes, and how wide that is.
        public var beam, pool, wide: Double?
        public var on: Spot?
        /// Where the lamp hangs.
        public var lamp: Spot?
    }

    /// The two halves of the mark. A half flies along `path` (world units, the mark's own height being 2), turning out of `turns`.
    public struct Metal: Codable, Sendable, Equatable {
        public struct Half: Codable, Sendable, Equatable {
            public var path: [[Double]]
            public var turns: [Double]
        }
        public struct Pose: Codable, Sendable, Equatable {
            public var at, takes: Double
            public var ease: ShowEase?
            public var on: Spot
            /// How many units one world unit is.
            public var size: Double
        }
        public struct Twist: Codable, Sendable, Equatable {
            public var at, takes: Double
            /// Half turns of the upper and the lower half.
            public var upper, lower: Double
        }
        public var at, takes: Double
        public var upper, lower: Half
        public var poses: [Pose]
        public var twists: [Twist]
        /// It sways this many degrees to both sides, once in so many seconds.
        public var sways: [Double]
        public var until: Double
    }

    /// A ring of light that runs over the desktop.
    public struct Ring: Codable, Sendable, Equatable {
        public var at, takes: Double
        public var from: Spot
        public var far, strong: Double
    }

    /// The hall: the desktop steps back, friends' screens stand beside it, and the AIs stand before it.
    public struct Hall: Codable, Sendable, Equatable {
        public struct Screen: Codable, Sendable, Equatable {
            public var who: String
            /// When its light goes on.
            public var at: Double
            /// Its middle, and how wide it is, in widths of the person's own screen.
            public var x, y, z, wide, yaw: Double
        }
        /// Who has no screen of their own there, where they stand, and how many times as big as on the stage they are.
        public struct Face: Codable, Sendable, Equatable {
            public var who: String
            public var at, x, y, z, size: Double
        }
        public var at, back, home, until: Double
        /// Where the camera goes, in widths of the person's own screen: right, up and away from it. And what it looks at: right and up.
        public var camera, looks: [Double]
        /// How much further it drifts while everybody stands there.
        public var drifts: Double
        public var screens: [Screen]
        public var faces: [Face]
    }

    /// When the picture waits for the person. What comes after that comes after their click, up to `ends`.
    public var holds, ends: Double
    /// The film for somebody who wants less motion: from when on which of its moments stands there.
    public var stills: [[Double]]
    /// How many times as big as on the screen everybody's cursor is.
    public var size: Double
    public var cast: [String: Player]
    public var moves: [Move]
    public var acts: [Act]
    public var cards: [Card]
    public var words: [Words]
    public var page: Page
    public var lights: [Light]
    public var metal: Metal
    public var rings: [Ring]
    public var hall: Hall
    /// The one button, and what it says.
    public var button: Words
    public var cue: Cue
}

/// How a thing gets from one place to another: a share of the time in, a share of the way out.
public enum ShowEase: String, Codable, Sendable {
    case linear, glide, out, into, back, kiss, swing

    public func callAsFunction(_ at: Double) -> Double {
        let t = min(max(at, 0), 1)
        switch self {
        case .linear: return t
        case .glide: return Self.curve(0.65, 0, 0.35, 1, t)
        case .out: return Self.curve(0.22, 1, 0.36, 1, t)
        case .into: return Self.curve(0.55, 0, 0.85, 0.25, t)
        case .swing: return Self.curve(0.45, 0.05, 0.2, 1, t)
        case .back: return 1 + 2.4 * pow(t - 1, 3) + 1.4 * pow(t - 1, 2)
        // Comes near, holds its breath, and closes the last bit at once.
        case .kiss: return t < 0.915 ? 0.965 * Self.curve(0.3, 0.1, 0.25, 1, t / 0.915) : 0.965 + 0.035 * pow((t - 0.915) / 0.085, 3)
        }
    }

    /// A CSS `cubic-bezier`.
    static func curve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        func bezier(_ a: Double, _ b: Double, _ t: Double) -> Double { ((1 - 3 * b + 3 * a) * t + (3 * b - 6 * a)) * t * t + 3 * a * t }
        var low = 0.0, high = 1.0, t = x
        for _ in 0..<24 {
            let found = bezier(x1, x2, t)
            if abs(found - x) < 1e-6 { break }
            if found < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return bezier(y1, y2, t)
    }
}

/// What the film stands on: the person's screen, their pointer, and their windows from front to back.
public struct ShowStage: Equatable, Sendable {
    public var size: CGSize
    public var pointer: CGPoint
    public var windows: [CGRect]

    public init(size: CGSize, pointer: CGPoint, windows: [CGRect] = []) {
        (self.size, self.pointer, self.windows) = (size, pointer, windows)
    }

    /// The length everything is measured in: a thousandth of the height, and on a tall screen less, so that everybody has room beside
    /// the page.
    public var unit: CGFloat { Self.unit(of: size) }
    public static func unit(of size: CGSize) -> CGFloat { min(size.height / 1000, size.width / 1400) }
    public var middle: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }
    /// The nearest place to their pointer that has room for everybody around it.
    public var gather: CGPoint {
        let room = 330 * unit
        return CGPoint(x: min(max(pointer.x, room), size.width - room), y: min(max(pointer.y, room), size.height - room))
    }
    /// Their pointer is in the lower half, where the last words would stand.
    public var isLow: Bool { gather.y > size.height * 0.52 }
}

// MARK: - One moment

public extension Show {
    /// A cursor at one moment.
    struct Seen: Equatable, Sendable {
        public var who: String
        public var tip: CGPoint
        /// Points a second, so that it leans into its way.
        public var speed: CGVector
        /// How far its arrow is turned from how an arrow stands, in degrees.
        public var turn: Double
        /// How many times as big as its player is.
        public var scale = 1.0
        /// 0 to 1: not there yet, there, going.
        public var here: Double
        /// How far its card is open.
        public var open: Double
        public var says: String?
        /// The voice is heard: how far through its words, 0 to 1.
        public var speaks: Double?
        public var act: Act?
        /// Seconds since that began.
        public var since: Double
        /// Seconds since the last ring, if it rings.
        public var ring: Double?
    }

    struct LightNow: Equatable, Sendable {
        public var dark = 0.0, lifts = 1.0, soft = 0.0, beam = 0.0, pool = 0.0, wide = 120.0
        public var on = CGPoint.zero, lamp = CGPoint.zero
        public init() {}
    }

    struct HalfNow: Equatable, Sendable {
        public var at = SIMD3<Double>(), yaw = 0.0, pitch = 0.0, roll = 0.0
    }

    struct MetalNow: Equatable, Sendable {
        public var upper = HalfNow(), lower = HalfNow()
        public var middle = CGPoint.zero
        /// Points for one world unit.
        public var size: CGFloat = 0
        public var seen = 0.0
        /// The tips have touched.
        public var isWhole = false
        public init() {}
    }

    struct PageNow: Equatable, Sendable {
        public var middle: CGPoint
        public var size: CGSize
        public var here, turn: Double
        /// How far each part is there.
        public var parts: [String: Double]
    }

    /// A line somebody has drawn: its points and how much of it is there.
    struct InkNow: Equatable, Sendable {
        public var who: String
        public var points: [CGPoint]
        public var wide, drawn, seen: Double
    }

    func spot(_ spot: Spot, at time: Double, on stage: ShowStage) -> CGPoint {
        var from: CGPoint
        switch spot.of {
        case nil: return CGPoint(x: (spot.x ?? 0.5) * stage.size.width, y: (spot.y ?? 0.5) * stage.size.height)
        case "middle": from = stage.middle
        case "pointer": from = stage.pointer
        case "gather": from = stage.gather
        case "page": from = self.spot(page.on, at: time, on: stage)
        case "window": from = stage.windows.first.map { CGPoint(x: $0.midX, y: $0.midY) } ?? stage.middle
        case let who?: from = place(of: who, at: time, on: stage) ?? stage.middle
        }
        from.x += (spot.x ?? 0) * stage.unit
        from.y += (spot.y ?? 0) * stage.unit
        if let turn = spot.turn, let far = spot.far {
            from.x += cos(turn * .pi / 180) * far * stage.unit
            from.y += sin(turn * .pi / 180) * far * (spot.flat ?? 1) * stage.unit
        }
        return from
    }

    /// Where the tip of somebody's arrow is. Nil: they have not come yet.
    func place(of who: String, at time: Double, on stage: ShowStage) -> CGPoint? {
        place(moves.filter { $0.who == who }.prefix { $0.at <= time }, at: time, on: stage)
    }

    private func place(_ legs: ArraySlice<Move>, at time: Double, on stage: ShowStage) -> CGPoint? {
        guard let leg = legs.last else { return nil }
        let gone = leg.takes > 0 ? min((time - leg.at) / leg.takes, 1) : 1
        return point(of: leg, after: legs.dropLast(), (leg.ease ?? .glide)(gone), at: time, on: stage)
    }

    /// Where a flight is after a share of its way.
    private func point(of leg: Move, after before: ArraySlice<Move>, _ part: Double, at time: Double, on stage: ShowStage) -> CGPoint {
        if leg.round == true, let from = leg.from ?? before.last?.to {
            var now = leg.to
            now.turn = Show.mix(from.turn, leg.to.turn, part)
            now.far = Show.mix(from.far, leg.to.far, part)
            return spot(now, at: time, on: stage)
        }
        let to = spot(leg.to, at: time, on: stage)
        guard part < 1 else { return to }
        return Show.way(leg.from.map { spot($0, at: time, on: stage) } ?? place(before, at: leg.at, on: stage) ?? to, to, leg.by, part)
    }

    private static func mix(_ a: Double?, _ b: Double?, _ part: Double) -> Double? {
        guard let a, let b else { return b ?? a }
        return a + (b - a) * part
    }

    /// A point on a swinging way.
    static func way(_ a: CGPoint, _ b: CGPoint, _ by: [Double]?, _ t: Double) -> CGPoint {
        let (dx, dy) = (b.x - a.x, b.y - a.y), one = CGFloat(by?.first ?? 0), two = CGFloat(by?.last ?? 0)
        let c1 = CGPoint(x: a.x + dx / 3 - dy * one, y: a.y + dy / 3 + dx * one), c2 = CGPoint(x: a.x + dx * 2 / 3 - dy * two, y: a.y + dy * 2 / 3 + dx * two)
        let u = 1 - t, (p, q, r, s) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
        return CGPoint(x: a.x * p + c1.x * q + c2.x * r + b.x * s, y: a.y * p + c1.y * q + c2.y * r + b.y * s)
    }

    /// Everybody who is on the stage, in a steady order. `alive`: the seconds they have been breathing, which go on while the film waits.
    func seen(at time: Double, alive: Double, on stage: ShowStage) -> [Seen] {
        cast.keys.sorted().compactMap { who in
            let own = moves.filter { $0.who == who }
            guard let tip = place(of: who, at: time, on: stage), let first = own.first, let last = own.last else { return nil }
            let step = 1.0 / 90, before = place(of: who, at: time - step, on: stage) ?? tip
            let going = last.goes == true ? min(max((last.at + last.takes - time) / 0.25, 0), 1) : 1
            guard going > 0 else { return nil }
            let card = cards.last { $0.who == who && $0.at <= time && time < $0.until + 0.3 }
            let act = acts.last { $0.who == who && $0.at <= time && $0.does != nil }, ring = acts.last { $0.who == who && $0.at <= time && $0.ring == true }
            // It breathes while it stands, each in its own time.
            let still = Show.stillness(own, at: time), pace = Double(who.unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) % 997 })
            let sway = CGPoint(x: sin(alive * 1.13 + pace) * 5 * still, y: cos(alive * 0.87 + pace * 1.7) * 4 * still)
            return Seen(who: who, tip: CGPoint(x: tip.x + sway.x * stage.unit, y: tip.y + sway.y * stage.unit),
                        speed: CGVector(dx: (tip.x - before.x) / step, dy: (tip.y - before.y) / step),
                        turn: Show.turn(own.prefix { $0.at <= time }, at: time),
                        here: min(max((time - first.at) / 0.18, 0), 1) * going,
                        open: card.map { Show.open(since: time - $0.at, left: $0.until - time) } ?? 0,
                        says: card?.says, speaks: card.flatMap { c in c.speaks.flatMap { time < c.at + $0 ? (time - c.at) / $0 : nil } },
                        act: act, since: act.map { time - $0.at } ?? 0, ring: ring.map { time - $0.at })
        }
    }

    /// An arrow stands with its body 62 degrees below its tip, to the right.
    private static func turn(_ legs: ArraySlice<Move>, at time: Double) -> Double {
        guard let leg = legs.last, leg.points == true, let to = leg.to.turn else { return 0 }
        func outward(_ turn: Double) -> Double { (turn - 62).remainder(dividingBy: 360) }
        let part = (leg.ease ?? .glide)(leg.takes > 0 ? (time - leg.at) / leg.takes : 1)
        if leg.round == true, let from = (leg.from ?? legs.dropLast().last?.to)?.turn { return outward(from + (to - from) * part) }
        return outward(to) * part
    }

    private static func stillness(_ legs: [Move], at time: Double) -> Double {
        guard let leg = legs.last(where: { $0.at <= time }) else { return 0 }
        let next = legs.first { $0.at > time }.map { min(max(($0.at - time) / 0.3, 0), 1) } ?? 1
        return min(max((time - leg.at - leg.takes) / 0.6, 0), 1) * next
    }

    /// On which side of the arrow somebody's card hangs: 0 is the right, 1 the left. Where one of the cards of a stay has no room on the
    /// right, they stand with it on the left from the beginning. `wide`: the room a card needs from the tip on.
    func side(of who: String, at time: Double, on stage: ShowStage, wide: (Card) -> CGFloat) -> Double {
        let own = moves.filter { $0.who == who }, near = 14 * stage.unit
        guard let now = own.lastIndex(where: { $0.at <= time }) else { return 0 }
        func isLeft(_ at: Int) -> Bool {
            let leg = own[at], ends = own.indices.contains(at + 1) ? own[at + 1].at : .infinity, x = spot(leg.to, at: leg.at + leg.takes, on: stage).x
            return cards.contains { $0.who == who && $0.at < ends && $0.until > leg.at && x + wide($0) > stage.size.width - near && x - wide($0) > near }
        }
        let to = isLeft(now) ? 1.0 : 0, from = now > 0 && isLeft(now - 1) ? 1.0 : 0
        return now == 0 ? to : Show.mix(from, to, ShowEase.glide((time - own[now].at) / 0.35))
    }

    /// Opens with a little spring, closes plainly.
    static func open(since: Double, left: Double) -> Double {
        let t = min(max(since / 0.55, 0), 1)
        return (1 - exp(-6.5 * t) * cos(9 * t)) / (1 - exp(-6.5) * cos(9)) * min(max(left / 0.22 + 1, 0), 1)
    }

    /// The picture that stands at a moment of the calm film, and how much of it is gone while one gives way to the next.
    func still(at time: Double, veil: Double = 0) -> (Double, veil: Double) {
        guard time < holds, let now = stills.last(where: { $0[0] <= time }) else { return (time, veil) }
        let next = stills.first { $0[0] > time }?[0] ?? .infinity
        return (now[1], max(veil, 1 - (time - now[0]) / 0.5, 1 - (next - time) / 0.3, 0))
    }

    /// How far a line of words is there: 0 to 1 and back.
    static func shown(_ words: Words, at time: Double) -> Double {
        min(max((time - words.at) / 0.45, 0), 1) * min(max((words.until - time) / 0.35, 0), 1)
    }

    func light(at time: Double, on stage: ShowStage) -> LightNow {
        var now = LightNow()
        (now.on, now.lamp) = (stage.pointer, CGPoint(x: stage.size.width / 2, y: -60 * stage.unit))
        func toward(_ from: Double, _ to: Double?, _ part: Double) -> Double { to.map { from + ($0 - from) * part } ?? from }
        for cue in lights where cue.at <= time {
            let part = (cue.ease ?? .glide)(cue.takes > 0 ? (time - cue.at) / cue.takes : 1)
            now.dark = toward(now.dark, cue.dark, part)
            now.lifts = toward(now.lifts, cue.lifts, part)
            now.soft = toward(now.soft, cue.soft, part)
            now.beam = toward(now.beam, cue.beam, part)
            now.pool = toward(now.pool, cue.pool, part)
            now.wide = toward(now.wide, cue.wide, part)
            if let on = cue.on { now.on = Show.mix(now.on, spot(on, at: time, on: stage), part) }
            if let lamp = cue.lamp { now.lamp = Show.mix(now.lamp, spot(lamp, at: time, on: stage), part) }
        }
        return now
    }

    static func mix(_ a: Double, _ b: Double, _ part: Double) -> Double { a + (b - a) * part }
    static func mix(_ a: CGPoint, _ b: CGPoint, _ part: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part) }

    func metal(at time: Double, alive: Double, on stage: ShowStage) -> MetalNow {
        var now = MetalNow()
        guard time >= metal.at, time < metal.until else { return now }
        let raw = (time - metal.at) / metal.takes, part = ShowEase.kiss(raw)
        now.isWhole = raw >= 1
        now.seen = min(max((time - metal.at) / 0.5, 0), 1) * min(max((metal.until - time) / 0.4, 0), 1)
        func half(_ half: Metal.Half) -> HalfNow {
            // It has stopped turning before it holds its breath.
            let left = 1 - ShowEase.out(min(raw / 0.9, 1))
            return HalfNow(at: Show.along(half.path, part), yaw: half.turns[0] * 2 * .pi * left, pitch: half.turns[1] * 2 * .pi * left, roll: half.turns[2] * 2 * .pi * left)
        }
        (now.upper, now.lower) = (half(metal.upper), half(metal.lower))
        for twist in metal.twists where twist.at <= time && time < twist.at + twist.takes {
            let raw = (time - twist.at) / twist.takes, turned = .pi * ShowEase.curve(0.83, 0, 0.17, 1, min(max((raw - 0.08) / 0.8, 0), 1))
            let breath = pow(sin(.pi * pow(raw, 0.88)), 2) * 0.09
            now.upper.yaw += turned * twist.upper
            now.lower.yaw += turned * twist.lower
            now.upper.at.y += breath
            now.lower.at.y -= breath
        }
        let calm = min(max((time - metal.at - metal.takes) / 1.2, 0), 1), swing = sin((alive - metal.at - metal.takes) * 2 * .pi / metal.sways[1]) * metal.sways[0] * .pi / 180 * calm
        now.upper.yaw += swing
        now.lower.yaw += swing
        for (at, pose) in metal.poses.enumerated() where pose.at <= time || at == 0 {
            let part = at == 0 ? 1 : (pose.ease ?? .glide)((time - pose.at) / pose.takes)
            now.middle = Show.mix(now.middle, spot(pose.on, at: time, on: stage), part)
            now.size += (pose.size * stage.unit - now.size) * part
        }
        return now
    }

    /// A point on a curve of four points in space.
    static func along(_ path: [[Double]], _ t: Double) -> SIMD3<Double> {
        let p = path.map { SIMD3($0[0], $0[1], $0[2]) }, u = 1 - t
        return p[0] * (u * u * u) + p[1] * (3 * u * u * t) + p[2] * (3 * u * t * t) + p[3] * (t * t * t)
    }

    /// The rings on their way: where from, how far they are, and how strong they still are.
    func rings(at time: Double, on stage: ShowStage) -> [(from: CGPoint, far: CGFloat, strong: Double)] {
        rings.filter { $0.at <= time && time < $0.at + $0.takes }.map {
            let gone = (time - $0.at) / $0.takes
            return (spot($0.from, at: time, on: stage), ShowEase.out(gone) * $0.far * stage.unit, $0.strong * pow(1 - gone, 1.4))
        }
    }

    func page(at time: Double, on stage: ShowStage) -> PageNow? {
        guard time >= page.at, time < page.until else { return nil }
        // It swings out where it opens.
        let since = time - page.at
        return PageNow(middle: spot(page.on, at: time, on: stage), size: CGSize(width: page.size[0] * stage.unit, height: page.size[1] * stage.unit),
                       here: Show.open(since: since, left: page.until - time), turn: sin(since * 9) * 6 * exp(-since * 3.6),
                       parts: Dictionary(page.parts.filter { $0.at <= time }.map { ($0.part, min((time - $0.at) / $0.takes, 1)) }, uniquingKeysWith: max))
    }

    /// The lines everybody has drawn so far, each in the colour of whoever drew it.
    func ink(at time: Double, on stage: ShowStage) -> [InkNow] {
        moves.enumerated().compactMap { index, leg in
            guard let ink = leg.ink, leg.at <= time, time < ink.until else { return nil }
            let before = moves[..<index].filter { $0.who == leg.who }[...], left = ink.until - time
            var points = (0...64).map { point(of: leg, after: before, Double($0) / 64, at: time, on: stage) }
            if let into = ink.into {
                let there = spot(into, at: time, on: stage), part = ShowEase.into(1 - left / 0.45)
                points = points.map { Show.mix($0, there, part) }
            }
            return InkNow(who: leg.who, points: points, wide: ink.wide ?? 1, drawn: (leg.ease ?? .glide)((time - leg.at) / leg.takes), seen: min(left / (ink.into == nil ? 0.3 : 0.06), 1))
        }
    }

    /// How far the camera is from the person's own screen: 0 is home, 1 is where the hall is seen. Nil: there is no hall now.
    func back(at time: Double) -> Double? {
        guard time >= hall.at, time < hall.until else { return nil }
        let out = ShowEase.swing((time - hall.at) / hall.back), home = ShowEase.glide((time - hall.home) / (hall.until - hall.home - 0.4))
        let drift = min(max((time - hall.at - hall.back) / (hall.home - hall.at - hall.back), 0), 1) * hall.drifts
        return max((out + drift) * (1 - home), 0)
    }
}
