import CoreGraphics
import Foundation

/// Where each cursor stands: at what it points at; else where you put it; else in the line you put somewhere; else at the window
/// it lives in; else nowhere, because a made-up place would be a lie. Points are the screen's own, Y down. Nothing here draws, waits or remembers: the same input always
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

        /// The same for a cursor this many times as big.
        func sized(_ by: CGFloat) -> Numbers {
            guard by != 1 else { return self }
            func big(_ size: CGSize) -> CGSize { CGSize(width: size.width * by, height: size.height * by) }
            var n = self
            (n.pointer, n.card, n.cardOffset, n.toYou) = (big(pointer), big(card), big(cardOffset), big(toYou))
            // A bigger one still stands inside its window's edge and leaves room for the next.
            (n.step, n.inside) = (step * by, max(inside, inside * by))
            return n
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
        /// It says something to you, or you are asked to click it. One whose window you don't see walks over to you for that.
        public var speaks: Bool
        /// When what they do last changed. Same clock as `now`.
        public var since: Double
        public var pointsAt: CGPoint?
        /// A real input target cannot be shifted to make room for another cursor.
        public var acting = false
        /// `pointsAt` is where a person's own hand is: drawn exactly there, and nobody makes room for it. Hands and AIs are counted apart.
        public var isHand: Bool
        /// Where you put it. It is always there, whoever else is. Those with the same place stand under each other.
        public var put: CGPoint?
        /// Where you put everybody, or everybody like it: they stand there in a line.
        public var line: CGPoint?
        /// It is in your hand, or you are at it. Nobody takes its place.
        public var isHeld: Bool
        public var size: CGFloat
        public var home: Home

        public init(id: String, needsYou: Bool = false, speaks: Bool = false, since: Double, pointsAt: CGPoint? = nil, isHand: Bool = false, put: CGPoint? = nil,
                    line: CGPoint? = nil, isHeld: Bool = false, size: CGFloat = 1, home: Home = Home()) {
            self.id = id
            self.needsYou = needsYou
            self.speaks = speaks
            self.since = since
            self.pointsAt = pointsAt
            self.isHand = isHand
            self.put = put
            self.line = line
            self.isHeld = isHeld
            self.size = size
            self.home = home
        }
    }

    public enum Reason: Equatable, Sendable {
        case target
        case you
        case put
        /// Its step in the line you put somewhere.
        case line(Int)
        case edge
        /// The window's number, and how far from its top right corner, so the cursor moves with it.
        case window(Int, CGSize)
    }

    public struct Spot: Equatable, Sendable {
        public var tip: CGPoint
        public var cardOnLeft: Bool
        public var reason: Reason
        public var size: CGFloat = 1
    }

    public struct Answer: Equatable, Sendable {
        public var spots: [String: Spot] = [:]
        /// The ones shown, in the order they were given a place.
        public var order: [String] = []
        /// How many more would stand here if there were room, and where to say so.
        public var more = 0
        public var moreAt: Spot?
    }

    /// No menu bar and no Dock is thicker. What a screen leaves free ends at them.
    private static let bars: CGFloat = 130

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
    ///   - line: where you put everybody. Their number stands exactly there, and they go on from it.
    ///   - before: the last answer's spots, so nobody moves without a reason.
    public static func place(_ people: [Someone], screens: [CGRect], windows: [Window], controls: [CGRect] = [], pointer: CGPoint,
                             line everybodys: CGPoint? = nil, before: [String: Spot], now: Double, _ n: Numbers) -> Answer {
        let answer = place(people, screens, windows, controls, pointer, everybodys, isNumberThere: false, before, now, n)
        guard everybodys != nil, answer.more > 0 else { return answer }
        return place(people, screens, windows, controls, pointer, everybodys, isNumberThere: true, before, now, n)
    }

    private static func place(_ people: [Someone], _ screens: [CGRect], _ windows: [Window], _ controls: [CGRect], _ pointer: CGPoint,
                              _ everybodys: CGPoint?, isNumberThere: Bool, _ before: [String: Spot], _ now: Double, _ n: Numbers) -> Answer {
        var answer = Answer()
        var taken: [CGRect] = []
        var tips: [CGPoint] = []
        var hands = 0, put = 0
        var somebodyCame = false
        /// The steps that are taken in each line.
        var steps: [[CGFloat]: Set<Int>] = [:]

        func screen(for tip: CGPoint, _ size: CGFloat = 1) -> CGRect? {
            screens.first { $0.contains(CGRect(origin: tip, size: n.sized(size).pointer)) }
        }
        /// The card hangs on the right. On the left where the screen ends, or where it leaves free what you can press; what it
        /// points at itself does not count.
        func spot(_ tip: CGPoint, _ reason: Reason, in screen: CGRect, _ size: CGFloat) -> Spot {
            let m = n.sized(size)
            let right = Self.card(tip: tip, onLeft: false, m), left = Self.card(tip: tip, onLeft: true, m)
            func covers(_ card: CGRect) -> Bool { controls.contains { $0.intersects(card) && !$0.contains(tip) } }
            let isLeft = right.maxX > screen.maxX || left.minX >= screen.minX && covers(right) && !covers(left)
            return Spot(tip: tip, cardOnLeft: isLeft, reason: reason, size: size)
        }
        func box(_ spot: Spot) -> CGRect { Self.box(tip: spot.tip, cardOnLeft: spot.cardOnLeft, n.sized(spot.size)) }
        func isTaken(_ spot: Spot) -> Bool { taken.contains { $0.intersects(box(spot)) } }
        func isFree(_ spot: Spot) -> Bool { !isTaken(spot) && !controls.contains { $0.intersects(box(spot)) } }
        func isClear(_ tip: CGPoint) -> Bool {
            hypot(tip.x - pointer.x, tip.y - pointer.y) >= n.clear
        }
        func lowest(_ window: Window) -> CGFloat { max(n.fromTop, window.frame.height - n.fromBottom) }
        /// The spot at an offset from the window's top right corner, when it is in sight: nothing in front of it there.
        func atWindow(_ place: Int, _ offset: CGSize, _ size: CGFloat) -> Spot? {
            let window = windows[place], pointer = n.sized(size).pointer
            let tip = CGPoint(x: window.frame.maxX + offset.width, y: window.frame.minY + offset.height)
            guard let screen = screen(for: tip, size) else { return nil }
            let body = CGPoint(x: tip.x + pointer.width / 2, y: tip.y + pointer.height / 2)
            let front = windows.firstIndex { $0.frame.contains(tip) || $0.frame.contains(body) }
            guard front == nil || front == place else { return nil }
            return spot(tip, .window(window.id, offset), in: screen, size)
        }
        /// Every spot at the windows of one program, away from the pointer. The AIs of one program and size share the answer.
        struct Kind: Hashable { var home: Home, size: CGFloat }
        var known: [Kind: [Spot]] = [:]
        func inSight(_ kind: Kind) -> [Spot] {
            if let spots = known[kind] { return spots }
            let m = n.sized(kind.size)
            var spots: [Spot] = []
            for place in windows.indices where kind.home.has(windows[place]) {
                for x in [n.outside, -m.inside] {
                    for y in stride(from: n.fromTop, through: lowest(windows[place]), by: m.step) {
                        if let spot = atWindow(place, CGSize(width: x, height: y), kind.size), isClear(spot.tip) { spots.append(spot) }
                    }
                }
            }
            known[kind] = spots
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
                there = atWindow(place, offset, one.size)
            }
            return keep(there) {
                let free = inSight(Kind(home: one.home, size: one.size)).filter(isFree)
                // Nobody moves because somebody came: in a full window the newcomer gets the place of the last in line.
                return (0 ... held.count).reversed().lazy
                    .compactMap { count in free.first { spot in !held.prefix(count).contains { $0.intersects(box(spot)) } } }.first
            }
        }
        /// The screen that holds the point, or the nearest one.
        func away(_ point: CGPoint, _ r: CGRect) -> CGFloat { hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY)) }
        func nearest(_ point: CGPoint, _ size: CGFloat = 1) -> CGRect? {
            guard point.x.isFinite, point.y.isFinite else { return nil }
            let pointer = n.sized(size).pointer
            return screens.filter { $0.width >= pointer.width && $0.height >= pointer.height }.min { away(point, $0) < away(point, $1) }
        }
        func onScreen(_ point: CGPoint, _ reason: Reason, _ size: CGFloat) -> Spot? {
            guard let home = nearest(point, size) else { return nil }
            let pointer = n.sized(size).pointer
            let tip = CGPoint(x: min(max(point.x, home.minX), home.maxX - pointer.width), y: min(max(point.y, home.minY), home.maxY - pointer.height))
            return spot(tip, reason, in: home, size)
        }
        /// Two that go to one place stand side by side, or under each other.
        func besideOthers(_ first: Spot, under: Bool = false) -> Spot {
            let m = n.sized(first.size)
            var spot = first
            for _ in 0 ..< 12 where tips.contains(where: { hypot($0.x - spot.tip.x, $0.y - spot.tip.y) < m.pointer.width * 0.75 }) {
                let next = under ? CGPoint(x: spot.tip.x, y: spot.tip.y + m.step) : CGPoint(x: spot.tip.x + m.pointer.width, y: spot.tip.y)
                spot = onScreen(next, first.reason, first.size) ?? spot
            }
            return spot
        }
        /// Its own step of the line, or the first free one. The line goes down from where you put it, or up when it ends below.
        func inLine(_ one: Someone, _ start: CGPoint, others: ArraySlice<Someone>) -> Spot? {
            let line = [start.x, start.y], size = people.lazy.filter { $0.line == start }.map(\.size).max() ?? one.size
            guard let first = onScreen(start, .line(0), size), let home = nearest(start, size) else { return nil }
            let step = n.sized(size).step, isDown = first.tip.y + step * CGFloat(n.most) + n.sized(size).pointer.height <= home.maxY
            func stepBefore(_ id: String) -> Int? { if case .line(let step)? = before[id]?.reason { step } else { nil } }
            func isFree(_ step: Int) -> Bool { steps[line]?.contains(step) != true && !(step == 0 && isNumberThere && start == everybodys) }
            let theirs = others.compactMap { $0.line == start ? stepBefore($0.id) : nil }, all = 0 ... n.most * 2
            let mine = stepBefore(one.id).flatMap { isFree($0) ? $0 : nil } ?? (0 ... theirs.count).reversed().lazy
                .compactMap { count in all.first { isFree($0) && !theirs.prefix(count).contains($0) } }.first
            guard let mine else { return nil }
            steps[line, default: []].insert(mine)
            return onScreen(CGPoint(x: first.tip.x, y: first.tip.y + (isDown ? step : -step) * CGFloat(mine)), .line(mine), one.size)
        }
        func atEdge(_ one: Someone) -> Spot? {
            keep(before[one.id].flatMap { $0.reason == .edge && $0.size == one.size && screen(for: $0.tip, one.size) != nil ? $0 : nil }) {
                guard let home = onScreen(pointer, .edge, one.size).flatMap({ screen(for: $0.tip, one.size) }) else { return nil }
                let m = n.sized(one.size)
                return stride(from: home.minY + n.fromTop, through: home.maxY - n.fromBottom, by: m.step).lazy
                    .compactMap { onScreen(CGPoint(x: home.maxX - m.inside, y: $0), .edge, one.size) }
                    .first { isFree($0) && isClear($0.tip) }
            }
        }
        /// It walks over once and stands still there; it never follows the pointer around.
        func toYou(_ one: Someone) -> Spot? {
            if var there = before[one.id], there.reason == .you, screen(for: there.tip, one.size) != nil {
                there.size = one.size
                return there
            }
            let m = n.sized(one.size)
            return onScreen(CGPoint(x: pointer.x + m.toYou.width, y: pointer.y + m.toYou.height), .you, one.size).map { besideOthers($0) }
        }
        func comes(_ one: Someone) -> Bool { one.needsYou && now - one.since < n.toYouSeconds }
        func find(_ one: Someone, held: [CGRect], others: ArraySlice<Someone>) -> Spot? {
            if one.isHand || one.acting && one.pointsAt != nil { return one.pointsAt.flatMap { hand in nearest(hand).map { spot(hand, .target, in: $0, one.size) } } }
            if comes(one), !somebodyCame { return toYou(one) }
            if let target = one.pointsAt, let home = nearest(target, one.size) {
                // Exactly there, on the menu bar and the Dock too. A screen that is left alone it only comes near.
                return (away(target, home) <= bars ? spot(target, .target, in: home, one.size) : onScreen(target, .target, one.size)).map { besideOthers($0) }
            }
            if let put = one.put, let there = onScreen(put, .put, one.size) { return besideOthers(there, under: true) }
            if let line = one.line { return inLine(one, line, others: others) }
            return atHome(one, held: held) ?? (one.needsYou ? atEdge(one) : one.speaks ? toYou(one) : nil)
        }

        /// Who is in the person's hand comes first. Who is beside them already finishes; then who needs them, who points at
        /// something, who stands where the person put them, who stands somewhere.
        func rank(_ one: Someone) -> (Int, Double) {
            let isNew = now - one.since < n.yieldSeconds
            let place = one.isHeld ? 6 : comes(one) && before[one.id]?.reason == .you ? 5 : one.needsYou ? 4 : isNew && one.pointsAt != nil ? 3
                : one.put != nil ? 2 : isNew && before[one.id] != nil ? 1 : 0
            return (place, one.since)
        }
        /// One you hold or put somewhere is always there. Beside those, only so many stand somewhere by themselves.
        func hasRoom(_ one: Someone, _ rank: Int) -> Bool {
            let others = answer.order.count - hands - put
            return one.isHand ? hands < n.most : one.acting || one.isHeld || one.put != nil || others + (rank < 2 ? put : 0) < n.most
        }
        let line = people.sorted { a, b in
            let (x, y) = (rank(a), rank(b))
            return x.0 != y.0 ? x.0 > y.0 : x.1 != y.1 ? x.1 > y.1 : a.id < b.id
        }
        for (place, one) in line.enumerated() where answer.spots[one.id] == nil {
            // Where those after it in line stand now.
            let others = line[(place + 1)...], held = others.compactMap { $0.isHand ? nil : before[$0.id].map(box) }
            guard hasRoom(one, rank(one).0), let spot = find(one, held: held, others: others) else {
                if one.line != nil || windows.contains(where: one.home.has) { answer.more += 1 }
                continue
            }
            if spot.reason == .you { somebodyCame = true }
            answer.spots[one.id] = spot
            answer.order.append(one.id)
            if one.isHand {
                hands += 1
            } else {
                if one.put != nil || one.isHeld { put += 1 }
                taken.append(box(spot))
                tips.append(spot.tip)
            }
        }
        if answer.more > 0, let everybodys {
            answer.moreAt = onScreen(everybodys, .line(0), 1)
        } else if answer.more > 0, let last = answer.order.last(where: { if case .window? = answer.spots[$0]?.reason { true } else { false } }),
           case .window(let id, let offset)? = answer.spots[last]?.reason, let place = windows.firstIndex(where: { $0.id == id }) {
            // The next free step under the last one.
            answer.moreAt = (1 ... 6).lazy
                .compactMap { atWindow(place, CGSize(width: offset.width, height: offset.height + n.step * CGFloat($0)), 1) }
                .first { isFree($0) }
        }
        return answer
    }
}
