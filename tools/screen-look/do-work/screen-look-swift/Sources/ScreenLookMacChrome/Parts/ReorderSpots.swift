import CoreGraphics

/// One tile or line of a list that a person can put in order by hand, as the list reads from its start. It works along one
/// axis, so a strip and a column are the same to it.
public struct ReorderRow<ID: Hashable>: Equatable {
    public enum Kind: Sendable {
        /// Something in the list. Two of them make a group.
        case thing
        /// The head of a group. What is inside comes after it while the group is open.
        case group
        /// The end of an open group: before it is inside, after it is outside.
        case end
        /// A group that isn't there yet, at the end of the list. It can take something, and nothing goes beside it.
        case offer
    }

    public var id: ID
    public var kind: Kind
    /// The group it is in. For an end, the group that ends.
    public var parent: ID?
    public var isPinned: Bool
    public var length: CGFloat
    /// How long it is while it is dragged, when that is another length: an open group folds.
    public var lengthInTheAir: CGFloat?

    public init(id: ID, kind: Kind, parent: ID? = nil, isPinned: Bool = false, length: CGFloat, lengthInTheAir: CGFloat? = nil) {
        self.id = id
        self.kind = kind
        self.parent = parent
        self.isPinned = isPinned
        self.length = length
        self.lengthInTheAir = lengthInTheAir
    }
}

/// Where something was put.
public enum ReorderSpot<ID: Hashable>: Equatable {
    case before(ID)
    case after(ID)
    /// Last in this group, or last of all.
    case into(ID?)
    /// Onto another thing: the two become a group.
    case onto(ID)
}

/// What the pointer means while something is dragged through a list: which gap the others leave for it, or which of them it
/// is held over. It only counts, so it can be tried without a window.
public struct ReorderSpots<ID: Hashable> {
    /// The list without what is dragged.
    public var rows: [ReorderRow<ID>]
    /// How long the dragged one is.
    public var held: CGFloat
    public var spacing: CGFloat
    /// The share at each end of a row that means "beside it". What is between means "onto it".
    public var beside: CGFloat

    public init(rows: [ReorderRow<ID>], held: CGFloat, spacing: CGFloat, beside: CGFloat) {
        self.rows = rows
        self.held = held
        self.spacing = spacing
        self.beside = beside
    }

    /// Where each row starts while the others leave a gap before row number `gap`.
    public func starts(gap: Int) -> [CGFloat] {
        var at: CGFloat = 0
        return rows.enumerated().map { index, row in
            if index == gap { at += held + spacing }
            defer { at += row.length + spacing }
            return at
        }
    }

    /// Where the gap itself starts.
    public func start(ofGap gap: Int) -> CGFloat {
        rows.prefix(gap).reduce(0) { $0 + $1.length + spacing }
    }

    /// The last place something can be put: before what is only offered.
    private var last: Int { rows.firstIndex { $0.kind == .offer } ?? rows.count }

    /// What the pointer at `point` means while the gap is before row number `gap`. A row makes room only when the pointer has
    /// passed its middle part, so that the middle can be held. `takes` says whether a row takes what is dragged.
    public func meaning(of point: CGFloat, gap: Int, takes: (ReorderRow<ID>) -> Bool) -> (gap: Int, over: Int?) {
        let starts = starts(gap: gap)
        for (index, row) in rows.enumerated() where point < starts[index] + row.length + spacing / 2 {
            // Before the row: in the gap, or before the whole list.
            guard point >= starts[index] - spacing / 2 else { return (index == 0 ? 0 : gap, nil) }
            if row.kind == .offer { return (gap, takes(row) ? index : nil) }
            let share = (point - starts[index]) / max(1, row.length)
            let edge = takes(row) ? beside : 0.5
            if share < edge { return (index, nil) }
            if share >= 1 - edge { return (min(index + 1, last), nil) }
            return (gap, index)
        }
        return (last, nil)
    }

    /// The gap before row number `gap`, said by what is next to it. Between a pinned row and one that isn't, the dragged
    /// one stays what it was.
    public func spot(gap: Int, isPinned: Bool) -> ReorderSpot<ID> {
        let next = rows.indices.contains(gap) && rows[gap].kind != .offer ? rows[gap] : nil
        let parent = next?.parent
        let before = rows.prefix(gap).last { $0.kind != .end && $0.kind != .offer && $0.parent == parent }
        let after = next.flatMap { $0.kind == .end ? nil : $0 }
        guard let before else { return after.map { .before($0.id) } ?? .into(parent) }
        guard before.isPinned, !(after?.isPinned ?? false) else { return after.map { .before($0.id) } ?? .after(before.id) }
        if isPinned { return .after(before.id) }
        return after.map { .before($0.id) } ?? .into(parent)
    }
}
