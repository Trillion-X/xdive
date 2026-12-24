import CoreGraphics
import Foundation

/// Where each cursor stands: at what it points at; else at the window it lives in; else nowhere, because a made-up place
/// would be a lie. Points are the screen's own, Y down. Nothing here draws, waits or remembers: the same input always
/// gives the same answer.
public enum CursorPlaces {
    /// The sizes and distances. They come from the look's rows (`cursor`), never from here.
    public struct Numbers: Equatable, Sendable {
        /// How many AIs are drawn at once, and how many people. The rest are a number.
        public var most: Int
        /// The pointer's own box, from its tip, and the card beside it.
        public var pointer: CGSize
        public var card: CGSize
        /// From the tip to the card's near corner.
        public var cardOffset: CGSize
        /// Down a window's right edge: where the first one stands, and how far below it the next.
        public var fromTop: CGFloat
        public var step: CGFloat
        public var fromBottom: CGFloat
        /// How far inside the window's right edge, and how far outside it when there is room beside the window.
        public var inside: CGFloat
        public var outside: CGFloat
        /// A cursor never settles nearer than this to the person's own pointer.
        public var clear: CGFloat
        /// One that needs the person comes this close, once, for this long.
        public var toYou: CGSize
        public var toYouSeconds: Double
        /// One that has not changed for this long gives its place to one that has.
        public var yieldSeconds: Double

        public init(most: Int, pointer: CGSize, card: CGSize, cardOffset: CGSize, fromTop: CGFloat, step: CGFloat, fromBottom: CGFloat,
                    inside: CGFloat, outside: CGFloat, clear: CGFloat, toYou: CGSize, toYouSeconds: Double, yieldSeconds: Double) {
            self.most = most
            self.pointer = pointer
            self.card = card
            self.cardOffset = cardOffset
            self.fromTop = fromTop
            self.step = max(step, 1)
            self.fromBottom = fromBottom
            self.inside = inside
            self.outside = outside
            self.clear = clear
            self.toYou = toYou
            self.toYouSeconds = toYouSeconds
            self.yieldSeconds = yieldSeconds
        }
    }

    /// A window on screen now. Lists of them go front to back.
    public struct Window: Equatable, Sendable {
        public var id: Int
        public var pid: Int32
        public var owner: String
        public var frame: CGRect

        public init(id: Int, pid: Int32, owner: String, frame: CGRect) {
            self.id = id
            self.pid = pid
            self.owner = owner
            self.frame = frame
        }
    }

    /// The program somebody lives in, by its process or by the name its windows carry.
    public struct Home: Hashable, Sendable {
        public var pid: Int32?
        public var owners: [String]

        public init(pid: Int32? = nil, owners: [String] = []) {
            self.pid = pid
            self.owners = owners
        }

        /// "Chat" is also at home in "Chat (Nightly)".
        public func has(_ window: Window) -> Bool {
            window.pid == pid || owners.contains { window.owner == $0 || window.owner.hasPrefix($0 + " ") }
        }
    }

    /// Somebody with a cursor: an AI, or a person who shares theirs.
    public struct Someone: Equatable, Sendable {
        public var id: String
        public var needsYou: Bool
        /// When what they do last changed. Same clock as `now`.
        public var since: Double
        public var pointsAt: CGPoint?
        /// `pointsAt` is where a person's own hand is: drawn exactly there, and nobody makes room for it. Hands and AIs are counted apart.
        public var isHand: Bool
        public var home: Home

        public init(id: String, needsYou: Bool = false, since: Double, pointsAt: CGPoint? = nil, isHand: Bool = false, home: Home = Home()) {
            self.id = id
            self.needsYou = needsYou
            self.since = since
            self.pointsAt = pointsAt
            self.isHand = isHand
            self.home = home
        }
    }

    public enum Reason: Equatable, Sendable {
        case target
        case you
        case edge
        /// The window's number, and how far from its top right corner, so the cursor moves with it.
        case window(Int, CGSize)
    }

    public struct Spot: Equatable, Sendable {
        public var tip: CGPoint
        public var cardOnLeft: Bool
        public var reason: Reason
    }

    public struct Answer: Equatable, Sendable {
        public var spots: [String: Spot] = [:]
        /// The ones shown, in the order they were given a place.
        public var order: [String] = []
        /// How many more would stand here if there were room, and where to say so.
        public var more = 0
        public var moreAt: Spot?
    }

    /// The pointer and its card together, for one tip.
    public static func box(tip: CGPoint, cardOnLeft: Bool, _ n: Numbers) -> CGRect {
        CGRect(origin: tip, size: n.pointer).union(card(tip: tip, onLeft: cardOnLeft, n))
    }

    private static func card(tip: CGPoint, onLeft: Bool, _ n: Numbers) -> CGRect {
        let x = onLeft ? tip.x + n.pointer.width - n.cardOffset.width - n.card.width : tip.x + n.cardOffset.width
        return CGRect(x: x, y: tip.y + n.cardOffset.height, width: n.card.width, height: n.card.height)
    }

    /// - Parameters:
    ///   - screens: what each screen leaves free (without the menu bar and the Dock).
    ///   - windows: front to back.
    ///   - controls: what a click can press in those windows, as far as it is known. Nobody stands on it who can stand elsewhere.
    ///   - before: the last answer's spots, so nobody moves without a reason.
    public static func place(_ people: [Someone], screens: [CGRect], windows: [Window], controls: [CGRect] = [], pointer: CGPoint,
                             before: [String: Spot], now: Double, _ n: Numbers) -> Answer {
        var answer = Answer()
        var taken: [CGRect] = []
        var tips: [CGPoint] = []
        var hands = 0
        var somebodyCame = false

        func screen(for tip: CGPoint) -> CGRect? {
            screens.first { $0.contains(CGRect(origin: tip, size: n.pointer)) }
        }
        /// The card hangs on the right. On the left where the screen ends, or where it leaves free what you can press; what it
        /// points at itself does not count.
        func spot(_ tip: CGPoint, _ reason: Reason, in screen: CGRect) -> Spot {
            let right = Self.card(tip: tip, onLeft: false, n), left = Self.card(tip: tip, onLeft: true, n)
            func covers(_ card: CGRect) -> Bool { controls.contains { $0.intersects(card) && !$0.contains(tip) } }
            let isLeft = right.maxX > screen.maxX || left.minX >= screen.minX && covers(right) && !covers(left)
            return Spot(tip: tip, cardOnLeft: isLeft, reason: reason)
        }
        func box(_ spot: Spot) -> CGRect { Self.box(tip: spot.tip, cardOnLeft: spot.cardOnLeft, n) }
        func isTaken(_ spot: Spot) -> Bool { taken.contains { $0.intersects(box(spot)) } }
        func isFree(_ spot: Spot) -> Bool { !isTaken(spot) && !controls.contains { $0.intersects(box(spot)) } }
        func isClear(_ tip: CGPoint) -> Bool {
            hypot(tip.x - pointer.x, tip.y - pointer.y) >= n.clear
        }
        func lowest(_ window: Window) -> CGFloat { max(n.fromTop, window.frame.height - n.fromBottom) }
        /// The spot at an offset from the window's top right corner, when it is in sight: nothing in front of it there.
        func atWindow(_ place: Int, _ offset: CGSize) -> Spot? {
            let window = windows[place]
            let tip = CGPoint(x: window.frame.maxX + offset.width, y: window.frame.minY + offset.height)
            guard let screen = screen(for: tip) else { return nil }
            let body = CGPoint(x: tip.x + n.pointer.width / 2, y: tip.y + n.pointer.height / 2)
            let front = windows.firstIndex { $0.frame.contains(tip) || $0.frame.contains(body) }
            guard front == nil || front == place else { return nil }
            return spot(tip, .window(window.id, offset), in: screen)
        }
        /// Every spot at the windows of one program, away from the pointer. The AIs of one program share the answer.
        var known: [Home: [Spot]] = [:]
        func inSight(_ home: Home) -> [Spot] {
            if let spots = known[home] { return spots }
            var spots: [Spot] = []
            for place in windows.indices where home.has(windows[place]) {
                for x in [n.outside, -n.inside] {
                    for y in stride(from: n.fromTop, through: lowest(windows[place]), by: n.step) {
                        if let spot = atWindow(place, CGSize(width: x, height: y)), isClear(spot.tip) { spots.append(spot) }
                    }
                }
            }
            known[home] = spots
            return spots
        }
        /// It keeps its place while nobody else has it. It steps aside from what you can press, if there is another.
        func keep(_ place: Spot?, or another: () -> Spot?) -> Spot? {
            guard let place, !isTaken(place) else { return another() }
            return isFree(place) ? place : another() ?? place
        }
        func atHome(_ one: Someone, held: [CGRect]) -> Spot? {
            var there: Spot?
            if case .window(let id, let offset)? = before[one.id]?.reason,
               let place = windows.firstIndex(where: { $0.id == id }), offset.height <= lowest(windows[place]) {
                there = atWindow(place, offset)
            }
            return keep(there) {
                let free = inSight(one.home).filter(isFree)
                // Nobody moves because somebody came: in a full window the newcomer gets the place of the last in line.
                return (0 ... held.count).reversed().lazy
                    .compactMap { count in free.first { spot in !held.prefix(count).contains { $0.intersects(box(spot)) } } }.first
            }
        }
        /// The screen that holds the point, or the nearest one.
        func nearest(_ point: CGPoint) -> CGRect? {
            func away(_ r: CGRect) -> CGFloat { hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY)) }
            guard point.x.isFinite, point.y.isFinite else { return nil }
            return screens.filter { $0.width >= n.pointer.width && $0.height >= n.pointer.height }.min { away($0) < away($1) }
        }
        func onScreen(_ point: CGPoint, _ reason: Reason) -> Spot? {
            guard let home = nearest(point) else { return nil }
            let tip = CGPoint(x: min(max(point.x, home.minX), home.maxX - n.pointer.width), y: min(max(point.y, home.minY), home.maxY - n.pointer.height))
            return spot(tip, reason, in: home)
        }
        /// Two that go to one place stand side by side.
        func besideOthers(_ first: Spot) -> Spot {
            var spot = first
            for _ in 0 ..< 12 where tips.contains(where: { hypot($0.x - spot.tip.x, $0.y - spot.tip.y) < n.pointer.width * 0.75 }) {
                spot = onScreen(CGPoint(x: spot.tip.x + n.pointer.width, y: spot.tip.y), first.reason) ?? spot
            }
            return spot
        }
        func atEdge(_ one: Someone) -> Spot? {
            keep(before[one.id].flatMap { $0.reason == .edge && screen(for: $0.tip) != nil ? $0 : nil }) {
                guard let home = onScreen(pointer, .edge).flatMap({ screen(for: $0.tip) }) else { return nil }
                return stride(from: home.minY + n.fromTop, through: home.maxY - n.fromBottom, by: n.step).lazy
                    .compactMap { onScreen(CGPoint(x: home.maxX - n.inside, y: $0), .edge) }
                    .first { isFree($0) && isClear($0.tip) }
            }
        }
        func comes(_ one: Someone) -> Bool { one.needsYou && now - one.since < n.toYouSeconds }
        func find(_ one: Someone, held: [CGRect]) -> Spot? {
            if one.isHand { return one.pointsAt.flatMap { hand in nearest(hand).map { spot(hand, .target, in: $0) } } }
            if comes(one), !somebodyCame {
                // It walks over once and stands still there; it never follows the pointer around.
                if let there = before[one.id], there.reason == .you, screen(for: there.tip) != nil { return there }
                return onScreen(CGPoint(x: pointer.x + n.toYou.width, y: pointer.y + n.toYou.height), .you).map(besideOthers)
            }
            if let target = one.pointsAt, let there = onScreen(target, .target) { return besideOthers(there) }
            return atHome(one, held: held) ?? (one.needsYou ? atEdge(one) : nil)
        }

        /// Who is beside the person already finishes first; then who needs them, who points at something, who stands somewhere.
        func rank(_ one: Someone) -> (Int, Double) {
            let isNew = now - one.since < n.yieldSeconds
            return (comes(one) && before[one.id]?.reason == .you ? 4 : one.needsYou ? 3 : !isNew ? 0 : one.pointsAt != nil ? 2 : before[one.id] != nil ? 1 : 0, one.since)
        }
        let line = people.sorted { a, b in
            let (x, y) = (rank(a), rank(b))
            return x.0 != y.0 ? x.0 > y.0 : x.1 != y.1 ? x.1 > y.1 : a.id < b.id
        }
        for (place, one) in line.enumerated() where answer.spots[one.id] == nil {
            // Where those after it in line stand now.
            let held = line[(place + 1)...].compactMap { $0.isHand ? nil : before[$0.id].map(box) }
            guard (one.isHand ? hands : answer.order.count - hands) < n.most, let spot = find(one, held: held) else {
                if windows.contains(where: one.home.has) { answer.more += 1 }
                continue
            }
            if spot.reason == .you { somebodyCame = true }
            answer.spots[one.id] = spot
            answer.order.append(one.id)
            if one.isHand {
                hands += 1
            } else {
                taken.append(box(spot))
                tips.append(spot.tip)
            }
        }
        if answer.more > 0, let last = answer.order.last(where: { if case .window? = answer.spots[$0]?.reason { true } else { false } }),
           case .window(let id, let offset)? = answer.spots[last]?.reason, let place = windows.firstIndex(where: { $0.id == id }) {
            // The next free step under the last one.
            answer.moreAt = (1 ... 6).lazy
                .compactMap { atWindow(place, CGSize(width: offset.width, height: offset.height + n.step * CGFloat($0))) }
                .first { isFree($0) }
        }
        return answer
    }
}
