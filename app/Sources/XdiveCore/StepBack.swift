import CoreGraphics
import Foundation

/// What holding ⌃⌥⌘ means: you step back from your screen and see everybody, and when you let go you are home again. A short press
/// stays there, until you press again or go home yourself. With any other key in it, it was a shortcut of another program.
public struct StepBackKey: Equatable, Sendable {
    public enum Act: Equatable, Sendable {
        /// Get the room ready. Nothing shows yet.
        case ready
        case back
        case home
        /// It was something else: what was made ready goes.
        case forget
    }

    /// How long the keys are down until it is clear that they mean this, and until letting go means home. In seconds.
    public var settles: Double
    public var peeks: Double

    private enum At: Equatable { case home, pressed(Double), held(Double), away }
    private var at = At.home

    public init(settles: Double, peeks: Double) { (self.settles, self.peeks) = (settles, peeks) }

    /// The keys went down.
    public mutating func press(now: Double) -> Act? {
        switch at {
        case .home:
            at = .pressed(now)
            return .ready
        case .away:
            at = .home
            return .home
        case .pressed, .held: return nil
        }
    }

    /// Time went by with the keys down.
    public mutating func wait(now: Double) -> Act? {
        guard case .pressed(let since) = at, now - since >= settles else { return nil }
        at = .held(since)
        return .back
    }

    public mutating func letGo(now: Double) -> Act? {
        switch at {
        case .pressed:
            at = .away
            return .back
        case .held(let since):
            at = now - since < peeks ? .away : .home
            return at == .home ? .home : nil
        case .home, .away: return nil
        }
    }

    /// Another key came while they were down.
    public mutating func other() -> Act? {
        switch at {
        case .pressed:
            at = .home
            return .forget
        case .held:
            at = .home
            return .home
        case .home, .away: return nil
        }
    }

    /// You came or went another way: a click, Escape.
    public mutating func went(home: Bool) { at = home ? .home : .away }
}

/// Where everybody stands in the room you step back into: your own screens in the middle, as they stand to each other on your desk,
/// and everybody else's at their sides, the first ones nearest. The same people always stand in the same places.
public struct RoomPlan: Equatable, Sendable {
    public struct Numbers: Codable, Equatable, Sendable {
        /// The room's own edge, and the space between two pictures.
        public var edge: Double
        public var gap: Double
        /// The line of words under each picture.
        public var words: Double
        /// How much of the room your own screens take: with nobody else there, and with others.
        public var alone: Double
        public var together: Double
        /// A picture is at least this wide. Who doesn't fit is counted.
        public var least: Double
        /// And at most this part of yours.
        public var most: Double

        public init(edge: Double, gap: Double, words: Double, alone: Double, together: Double, least: Double, most: Double) {
            (self.edge, self.gap, self.words, self.alone, self.together, self.least, self.most) = (edge, gap, words, alone, together, least, most)
        }
    }

    /// Your screens, in the order they were given.
    public private(set) var mine: [CGRect] = []
    /// The others that fit, the first ones first.
    public private(set) var others: [CGRect] = []
    /// How many don't.
    public private(set) var more = 0

    /// `mine`: your screens as they stand on your desk. `others`: how wide each picture is for its height.
    public init(room: CGSize, mine: [CGRect], others: [CGFloat], _ numbers: Numbers) {
        let space = CGRect(origin: .zero, size: room).insetBy(dx: numbers.edge, dy: numbers.edge), gap = CGFloat(numbers.gap), words = CGFloat(numbers.words)
        let desk = mine.reduce(CGRect.null) { $0.union($1) }
        guard space.width > 0, space.height > words, !desk.isNull, desk.width > 0, desk.height > 0 else {
            more = others.count
            return
        }
        let part = CGFloat(others.isEmpty ? numbers.alone : numbers.together)
        let scale = min(space.width * part / desk.width, (space.height - words) / desk.height)
        let middle = CGSize(width: desk.width * scale, height: desk.height * scale)

        // Right, left, right: so the first ones stand next to you.
        let most = middle.width * CGFloat(numbers.most), side = max(0, (space.width - middle.width) / 2 - gap)
        let right = Self.block(others.count - others.count / 2, width: side, height: space.height, most: most, gap: gap, words: words, least: CGFloat(numbers.least))
        let left = Self.block(others.count / 2, width: side, height: space.height, most: most, gap: gap, words: words, least: CGFloat(numbers.least))
        let shown = (right: min(right.fits, others.count - others.count / 2), left: min(left.fits, others.count / 2))
        more = others.count - shown.right - shown.left

        // All of it together stands in the middle of the room.
        let width = middle.width + (shown.left > 0 ? left.size.width + gap : 0) + (shown.right > 0 ? right.size.width + gap : 0)
        let from = room.width / 2 - width / 2, home = CGPoint(x: from + (shown.left > 0 ? left.size.width + gap : 0), y: (room.height - middle.height - words) / 2)
        self.mine = mine.map { CGRect(x: home.x + ($0.minX - desk.minX) * scale, y: home.y + ($0.minY - desk.minY) * scale, width: $0.width * scale, height: $0.height * scale) }

        var places = [CGRect?](repeating: nil, count: others.count)
        func put(_ block: Block, _ count: Int, at x: CGFloat, first: Int, towardsRight: Bool) {
            let rows = (count + block.columns - 1) / max(1, block.columns), top = (room.height - CGFloat(rows) * (block.cell.height + words + gap) + gap) / 2
            for n in 0 ..< count {
                let column = n % block.columns, row = n / block.columns, across = towardsRight ? column : block.columns - 1 - column
                let cell = CGRect(x: x + CGFloat(across) * (block.cell.width + gap), y: top + CGFloat(row) * (block.cell.height + words + gap), width: block.cell.width, height: block.cell.height)
                places[first + n * 2] = Self.fit(others[first + n * 2], in: cell)
            }
        }
        if shown.right > 0 { put(right, shown.right, at: home.x + middle.width + gap, first: 0, towardsRight: true) }
        if shown.left > 0 { put(left, shown.left, at: from, first: 1, towardsRight: false) }
        self.others = places.compactMap { $0 }
        order = places.indices.filter { places[$0] != nil }
    }

    /// Which of the others each place in `others` belongs to.
    public private(set) var order: [Int] = []

    private struct Block {
        var columns = 1
        var cell = CGSize.zero
        var size = CGSize.zero
        var fits = 0
    }

    /// So many pictures at one side, as big as they can be.
    private static func block(_ count: Int, width: CGFloat, height: CGFloat, most: CGFloat, gap: CGFloat, words: CGFloat, least: CGFloat) -> Block {
        var best = Block()
        guard count > 0, width >= least else { return best }
        let widest = max(1, Int((width + gap) / (least + gap)))
        for columns in 1 ... min(widest, count) {
            let rows = CGFloat((count + columns - 1) / columns), across = (width + gap) / CGFloat(columns) - gap
            let down = (height + gap) / rows - gap - words, wide = min(most, across, down * usual)
            if wide > best.cell.width {
                best = Block(columns: columns, cell: CGSize(width: wide, height: wide / usual), size: CGSize(width: CGFloat(columns) * (wide + gap) - gap, height: 0), fits: count)
            }
        }
        if best.cell.width < least {
            let rows = max(0, Int((height + gap) / (least / usual + words + gap)))
            best = Block(columns: widest, cell: CGSize(width: least, height: least / usual), size: CGSize(width: CGFloat(widest) * (least + gap) - gap, height: 0), fits: rows * widest)
        }
        return best
    }

    /// The picture as big as it can be in its cell, standing on the cell's lower edge, where its words are.
    private static func fit(_ aspect: CGFloat, in cell: CGRect) -> CGRect {
        let aspect = aspect.isFinite && aspect > 0 ? min(6, max(1 / 6, aspect)) : usual
        let width = min(cell.width, cell.height * aspect), height = width / aspect
        return CGRect(x: cell.midX - width / 2, y: cell.maxY - height, width: width, height: height)
    }

    /// How wide most screens are for their height.
    private static let usual: CGFloat = 1.6
}

/// From where you look at the room. A point of the room is seen at `point * scale + offset`.
public struct RoomCamera: Equatable, Sendable {
    public var scale: CGFloat = 1
    public var offset = CGPoint.zero

    /// The whole room.
    public init() {}

    /// So near that one picture fills this part of what you see. One that is as wide for its height fills it to the last pixel.
    public init(on picture: CGRect, within frame: CGRect) {
        guard picture.width > 0, picture.height > 0, frame.width > 0, frame.height > 0 else { return }
        scale = min(frame.width / picture.width, frame.height / picture.height)
        offset = CGPoint(x: frame.midX - picture.midX * scale, y: frame.midY - picture.midY * scale)
    }

    /// Where you see it.
    public func sees(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * scale + offset.x, y: rect.minY * scale + offset.y, width: rect.width * scale, height: rect.height * scale)
    }

    /// What you point at.
    public func finds(_ seen: CGPoint) -> CGPoint { CGPoint(x: (seen.x - offset.x) / scale, y: (seen.y - offset.y) / scale) }
}
