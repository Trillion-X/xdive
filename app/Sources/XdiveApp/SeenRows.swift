import AppKit
import SwiftUI

/// Where each row of a list starts along it, worked out from how long each one says it is.
struct RowPlaces<ID: Hashable>: Equatable {
    private(set) var ids: [ID] = []
    private(set) var starts: [CGFloat] = []
    private var lengths: [CGFloat] = []
    /// The whole list, end to end.
    private(set) var length: CGFloat = 0

    init(_ rows: [(id: ID, length: CGFloat)], spacing: CGFloat = 0) {
        for row in rows {
            if !ids.isEmpty { length += spacing }
            ids.append(row.id)
            starts.append(length)
            lengths.append(row.length)
            length += row.length
        }
    }

    /// The rows that reach into `span`.
    func rows(in span: ClosedRange<CGFloat>) -> Range<Int> {
        func first(_ isPast: (Int) -> Bool) -> Int {
            var low = 0, high = ids.count
            while low < high {
                let middle = (low + high) / 2
                if isPast(middle) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        let from = first { starts[$0] + lengths[$0] > span.lowerBound }
        return from ..< max(from, first { starts[$0] >= span.upperBound })
    }

    /// How far to scroll after the rows change so that what is being looked at stays where it is: as far as the first row
    /// that starts in view, and is still in the list, has moved. A list at its start stays at its start.
    func shift(to next: RowPlaces, at offset: CGFloat) -> CGFloat {
        guard offset > 0.5 else { return 0 }
        let new = Dictionary(zip(next.ids, next.starts), uniquingKeysWith: { first, _ in first })
        let inView = starts.firstIndex { $0 >= offset - 0.5 } ?? starts.count
        for i in Array(inView ..< starts.count) + (0 ..< inView).reversed() {
            if let start = new[ids[i]] { return start - starts[i] }
        }
        return 0
    }
}

/// A list that builds only the rows a person can see, as a strip or a column, inside a `ScrollView` the caller owns.
///
/// Each row says how long it is, so every place is known before a row is built and building one moves nothing. A row is
/// built again only when its value changes, so what a row does must be part of its value or be read when it is done.
/// While a person scrolls, the list holds still. When rows join, leave or change length, what is being looked at stays
/// where it is. A tree is such a list of the rows it has open. `under` lies behind the rows and knows all their places.
struct SeenRows<Row: Identifiable & Equatable, Under: View, Content: View>: View {
    private let rows: [Row]
    private let axis: Axis
    private let spacing: CGFloat
    private let length: (Row) -> CGFloat
    private let keepsPlace: Bool
    private let comes: AnyTransition
    private let onScrolling: (Bool) -> Void
    private let under: (RowPlaces<Row.ID>) -> Under
    private let content: (Row) -> Content

    /// The stretch of the list to build. Generous headroom avoids mid-scroll thrash at 60fps.
    @ViewState private var span: ClosedRange<CGFloat> = 0 ... 1080
    /// The rows as they were when a person began to scroll, until they stop.
    @ViewState private var held: [Row]? = nil
    @Environment(\.popoverShotStatic) private var shotStatic

    /// - Parameters:
    ///   - keepsPlace: False while somebody drags a row: the gap that opens for it must not scroll the list.
    ///   - comes: How a row comes and goes when the list changes with an animation. Scrolling has none.
    init(
        _ rows: [Row],
        axis: Axis = .horizontal,
        spacing: CGFloat = 0,
        length: @escaping (Row) -> CGFloat,
        keepsPlace: Bool = true,
        comes: AnyTransition = .identity,
        onScrolling: @escaping (Bool) -> Void = { _ in },
        @ViewBuilder under: @escaping (RowPlaces<Row.ID>) -> Under,
        @ViewBuilder content: @escaping (Row) -> Content
    ) {
        self.rows = rows
        self.axis = axis
        self.spacing = spacing
        self.length = length
        self.keepsPlace = keepsPlace
        self.comes = comes
        self.onScrolling = onScrolling
        self.under = under
        self.content = content
    }

    private struct Placed: Identifiable {
        let row: Row
        let start: CGFloat
        var id: Row.ID { row.id }
    }

    var body: some View {
        let shown = held ?? rows
        let places = RowPlaces(shown.map { (id: $0.id, length: length($0)) }, spacing: spacing)
        let built = places.rows(in: span).map { Placed(row: shown[$0], start: places.starts[$0]) }
        let across = axis == .horizontal
        ZStack(alignment: .topLeading) {
            under(places)
            ForEach(built) { placed in
                SeenRow(row: placed.row, content: content)
                    .equatable()
                    .padding(across ? .leading : .top, placed.start)
                    .transition(comes)
            }
        }
        .frame(width: across ? places.length : nil, height: across ? nil : places.length, alignment: .topLeading)
        .background {
            // A still picture has no scroll view, and can't draw an AppKit view.
            if !shotStatic {
                ScrollSight(axis: axis, places: places, keepsPlace: keepsPlace, onSpan: { next in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { span = next }
                }, onScrolling: { scrolling in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { held = scrolling ? rows : nil }
                    onScrolling(scrolling)
                })
            }
        }
    }
}

extension SeenRows where Under == EmptyView {
    init(
        _ rows: [Row],
        axis: Axis = .horizontal,
        spacing: CGFloat = 0,
        length: @escaping (Row) -> CGFloat,
        onScrolling: @escaping (Bool) -> Void = { _ in },
        @ViewBuilder content: @escaping (Row) -> Content
    ) {
        self.init(rows, axis: axis, spacing: spacing, length: length, onScrolling: onScrolling, under: { _ in EmptyView() }, content: content)
    }
}

private struct SeenRow<Row: Equatable, Content: View>: View, Equatable {
    let row: Row
    let content: (Row) -> Content

    static func == (lhs: SeenRow, rhs: SeenRow) -> Bool { lhs.row == rhs.row }

    var body: some View { content(row) }
}

/// Lies behind a scrolled list. It says which stretch of the list can be seen and when a person scrolls it, and it moves
/// the scroll by as much as the rows in front of the person moved.
private struct ScrollSight<ID: Hashable>: NSViewRepresentable {
    let axis: Axis
    let places: RowPlaces<ID>
    let keepsPlace: Bool
    let onSpan: (ClosedRange<CGFloat>) -> Void
    let onScrolling: (Bool) -> Void

    func makeNSView(context: Context) -> ScrollListener { ScrollListener() }

    func updateNSView(_ listener: ScrollListener, context: Context) {
        listener.axis = axis
        listener.onSpan = onSpan
        listener.onScrolling = onScrolling
        if keepsPlace, let before = listener.places as? RowPlaces<ID>, before != places, let offset = listener.offset {
            listener.move(by: before.shift(to: places, at: offset))
        }
        listener.places = places
        listener.listen()
    }
}

private final class ScrollListener: NSView {
    /// Larger quantization step & viewport overscan keeps 45–1,000+ row scrolls locked at 60fps.
    private static let step: CGFloat = 180
    private static let beyond: CGFloat = 360

    var axis: Axis = .horizontal
    var places: Any?
    var onSpan: (ClosedRange<CGFloat>) -> Void = { _ in }
    var onScrolling: (Bool) -> Void = { _ in }
    private weak var scrollView: NSScrollView?
    private var told: ClosedRange<CGFloat>?
    private var isTelling = false
    /// Where a move has to end up, in case the list is resized before it settles.
    private var wanted: NSPoint?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The views around this one may not all be in place yet.
        DispatchQueue.main.async { [weak self] in self?.listen() }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        listen()
        goWhereWanted()
        look()
    }

    private var visible: CGRect? { scrollView.map { convert($0.contentView.bounds, from: $0.contentView) } }

    /// Where the list is scrolled to.
    var offset: CGFloat? { visible.map { axis == .horizontal ? $0.minX : $0.minY } }

    func move(by distance: CGFloat) {
        guard distance != 0, let clip = scrollView?.contentView else { return }
        var to = clip.bounds.origin
        if axis == .horizontal { to.x = max(0, to.x + distance) } else { to.y = max(0, to.y + distance) }
        wanted = to
        goWhereWanted()
        DispatchQueue.main.async { [weak self] in
            self?.goWhereWanted()
            self?.wanted = nil
        }
    }

    private func goWhereWanted() {
        guard let wanted, let scrollView, scrollView.contentView.bounds.origin != wanted else { return }
        scrollView.contentView.scroll(to: wanted)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func listen() {
        guard let found = enclosingScrollView, found !== scrollView else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        scrollView = found
        found.contentView.postsBoundsChangedNotifications = true
        found.contentView.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(look), name: NSView.boundsDidChangeNotification, object: found.contentView)
        center.addObserver(self, selector: #selector(look), name: NSView.frameDidChangeNotification, object: found.contentView)
        center.addObserver(self, selector: #selector(began), name: NSScrollView.willStartLiveScrollNotification, object: found)
        center.addObserver(self, selector: #selector(ended), name: NSScrollView.didEndLiveScrollNotification, object: found)
        look()
    }

    @objc private func began() { onScrolling(true) }
    @objc private func ended() { onScrolling(false) }

    /// Says what can be seen, a moment later: this may be heard while SwiftUI is drawing, when nothing may change.
    @objc private func look() {
        guard !isTelling else { return }
        isTelling = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isTelling = false
            guard let visible else { return }
            let from = axis == .horizontal ? visible.minX : visible.minY
            let to = axis == .horizontal ? visible.maxX : visible.maxY
            let low = ((from - Self.beyond) / Self.step).rounded(.down) * Self.step
            let span = low ... max(low, ((to + Self.beyond) / Self.step).rounded(.up) * Self.step)
            guard span != told else { return }
            told = span
            onSpan(span)
        }
    }
}
