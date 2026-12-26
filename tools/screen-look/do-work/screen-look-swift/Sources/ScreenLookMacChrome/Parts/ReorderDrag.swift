import AppKit
import SwiftUI

/// How a drag through a list feels. Family `reorder`: `read-data/mac-look/reorder.json`.
public struct ReorderLook: LookRows {
    public static var key: String { "reorder" }

    /// How far the pointer goes before a press is a drag.
    public var minimumDistance: Double
    /// The share at each end of a row that means "beside it".
    public var beside: Double
    /// How long the pointer rests over a thing, and over a group, before they light up.
    public var holdSeconds: Double
    public var holdGroupSeconds: Double
    /// Near an end of what can be seen, the list goes along: how near, and how fast at most, in points a second.
    public var edge: Double
    public var speed: Double
    /// The dragged one in the air, and when it is about to go into another.
    public var liftScale: Double
    public var liftTurn: Double
    public var tuckScale: Double
    public var shadow: ShadowLook
    public var shadowColour: LookColour
    /// The place that is kept for it.
    public var place: LookColour
    public var makeRoom: AnimationLook
    public var land: AnimationLook
}

/// Something being dragged through a list. The list asks it what to show, and hears where it was dropped. Used on the main
/// thread only.
public final class ReorderDrag<ID: Hashable>: ObservableObject {
    public struct Now: Equatable {
        /// The one under the pointer, and everything that goes along with it.
        public var id: ID
        public var ids: [ID]
        /// How long it is, for the place the others keep for it.
        public var length: CGFloat
        /// The others leave their gap before this row; nil is after the last.
        public var gap: Int
        /// The one it would go onto or into now.
        public var lit: ID?
        /// It was let go and is on its way to its place.
        public var isLanding = false
        /// It isn't a row here, it only stands on one, like a face on its group. It goes into a row or back, and nobody makes room.
        public var isGuest = false
    }

    /// Where the dragged one is drawn. Apart from the rest, because it changes with every move and only one view reads it.
    public final class Place: ObservableObject {
        @Published public fileprivate(set) var start: CGFloat = 0
        /// How far across the list the pointer went.
        @Published public fileprivate(set) var across: CGFloat = 0
    }

    @Published public private(set) var now: Now?
    public let place = Place()
    /// How far the list is scrolled.
    public fileprivate(set) var scrolled: () -> CGFloat = { 0 }

    /// The rows as they rest, all of them, and the space between them.
    public private(set) var rows: [ReorderRow<ID>] = []
    private var spacing: CGFloat = 0
    /// What stands on a row without being one, by a point of the list, and where it is. Along the list first, then across it.
    public var grabs: (CGPoint) -> (id: ID, place: CGRect)? = { _ in nil }
    /// The list next to this one. Its groups and things take what is dragged over there from here; its own order stays.
    public weak var beside: ReorderDrag?
    /// A point of this list in its window, and back. Nil outside of what can be seen of it.
    fileprivate var inWindow: (CGPoint) -> CGPoint? = { _ in nil }
    fileprivate var fromWindow: (CGPoint) -> CGPoint? = { _ in nil }
    /// Which rows go along when this one is dragged. The first one is the one itself.
    public var alongWith: (ID) -> [ID] = { [$0] }
    /// Whether what is dragged may go onto or into this row.
    public var takes: (_ dragged: [ID], _ target: ReorderRow<ID>) -> Bool = { _, _ in true }
    /// The list changes here, before anything is drawn again.
    public var drop: ([ID], ReorderSpot<ID>) -> Void = { _, _ in }
    public var look: () -> ReorderLook = { MacLook.current.rows() }
    public var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var spots: ReorderSpots<ID>?
    private var isPinned = false
    /// Where on the dragged one the pointer took hold, and where it was then.
    private var grip: CGPoint = .zero
    private var home: CGPoint = .zero
    private var point: CGPoint = .zero
    private var over: ID?
    private var hold: Task<Void, Never>?

    public init() {}

    deinit { hold?.cancel() }

    public var isDragging: Bool { now.map { !$0.isLanding } ?? false }

    /// The list says what it holds, each time that changes. What is dragged stays where it is among the others.
    public func know(_ rows: [ReorderRow<ID>], spacing: CGFloat) {
        self.spacing = spacing
        guard rows != self.rows else { return }
        self.rows = rows
        guard var now, !now.isLanding, let before = spots else { return }
        if now.isGuest { return }
        guard rows.contains(where: { $0.id == now.id }) else { return DispatchQueue.main.async { [weak self] in self?.cancel() } }
        let next = Self.rest(of: rows, without: now.ids)
        let after = before.rows.suffix(from: min(now.gap, before.rows.count)).first { old in next.contains { $0.id == old.id } }
        spots?.rows = next
        now.gap = after.flatMap { old in next.firstIndex { $0.id == old.id } } ?? next.count
        // Told while the list is being drawn, when nothing may change.
        if now != self.now { DispatchQueue.main.async { [weak self] in self?.follow(now) } }
    }

    private func follow(_ next: Now) {
        guard let now, now.id == next.id, !now.isLanding else { return }
        self.now = next
    }

    /// The row at this place of the resting list, and how far along the row it is.
    public func row(at along: CGFloat) -> (id: ID, start: CGFloat)? {
        var start: CGFloat = 0
        for row in rows {
            if along < start { return nil }
            if along <= start + row.length { return row.kind == .thing || row.kind == .group ? (row.id, start) : nil }
            start += row.length + spacing
        }
        return nil
    }

    /// `point` is in the list: how far along it, and across.
    @discardableResult
    public func begin(at point: CGPoint) -> Bool {
        if now != nil { finish() }
        if let guest = grabs(point) {
            var ids = alongWith(guest.id)
            if !ids.contains(guest.id) { ids = [guest.id] }
            takeHold(at: point, of: guest.place.origin)
            spots = ReorderSpots(rows: rows, held: 0, spacing: spacing, beside: 0)
            animated(look().makeRoom) { now = Now(id: guest.id, ids: ids, length: guest.place.width, gap: rows.count, isGuest: true) }
            return true
        }
        guard let found = row(at: point.x), let row = rows.first(where: { $0.id == found.id }) else { return false }
        var ids = alongWith(row.id)
        if !ids.contains(row.id) { ids = [row.id] }
        let length = row.lengthInTheAir ?? row.length
        let look = look()
        let rest = Self.rest(of: rows, without: ids)
        let before = rows.prefix { $0.id != row.id }
        let gap = rest.prefix { one in before.contains { $0.id == one.id } }.count
        spots = ReorderSpots(rows: rest, held: length, spacing: spacing, beside: CGFloat(look.beside))
        isPinned = row.isPinned
        takeHold(at: point, of: CGPoint(x: max(found.start, point.x - length + 1), y: 0))
        animated(look.makeRoom) { now = Now(id: row.id, ids: ids, length: length, gap: gap) }
        return true
    }

    /// `start` is where the dragged one stands.
    private func takeHold(at point: CGPoint, of start: CGPoint) {
        grip = CGPoint(x: point.x - start.x, y: point.y - start.y)
        home = start
        self.point = point
        place.start = start.x
        place.across = start.y
    }

    public func move(to point: CGPoint) {
        guard var next = now, !next.isLanding, let spots else { return }
        self.point = point
        place.start = point.x - grip.x
        place.across = point.y - grip.y
        let direct = direct(next)
        let meaning = direct.counts ? (gap: next.gap, over: nil) : spots.meaning(of: point.x, gap: next.gap) { takes(next.ids, $0) }
        let target = direct.counts ? direct.row.flatMap { takes(next.ids, $0) ? $0 : nil } : meaning.over.map { spots.rows[$0] }
        if target?.id != over {
            over = target?.id
            hold?.cancel()
            // Where it can mean nothing else, it lights up at once.
            if direct.counts {
                hold = nil
                next.lit = over
            } else {
                hold = target.map { row in
                    let look = look()
                    let seconds = row.kind == .thing ? look.holdSeconds : look.holdGroupSeconds
                    return Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                        guard !Task.isCancelled, let self, over == row.id else { return }
                        light(row.id)
                    }
                }
            }
        }
        if next.lit != over { next.lit = nil }
        next.gap = meaning.gap
        if next != now { animated(look().makeRoom) { now = next } }
    }

    /// The row under the pointer where a row can only be gone into: for what is no row here, and over the list next to this one.
    private func direct(_ now: Now) -> (counts: Bool, row: ReorderRow<ID>?) {
        func row(of list: ReorderDrag, at along: CGFloat) -> ReorderRow<ID>? { list.row(at: along).flatMap { found in list.rows.first { $0.id == found.id } } }
        if let beside, let there = inWindow(point).flatMap(beside.fromWindow) { return (true, row(of: beside, at: there.x)) }
        return now.isGuest ? (true, row(of: self, at: point.x)) : (false, nil)
    }

    private func light(_ id: ID) {
        guard var next = now, !next.isLanding else { return }
        next.lit = id
        animated(look().makeRoom) { now = next }
    }

    /// Where letting go would put it now. Nil when it would only go back.
    public var landing: ReorderSpot<ID>? {
        guard let now, !now.isLanding, let spots else { return nil }
        let direct = direct(now)
        if direct.counts {
            guard let row = direct.row, now.lit == row.id else { return nil }
            return row.kind == .thing ? .onto(row.id) : .into(row.id)
        }
        if let lit = now.lit, let row = spots.rows.first(where: { $0.id == lit }) { return row.kind == .thing ? .onto(lit) : .into(lit) }
        return spots.spot(gap: now.gap, isPinned: isPinned)
    }

    /// Let go: it goes to the gap, or into the one that is lit.
    public func end() {
        guard var next = now, !next.isLanding, let spots else { return }
        hold?.cancel()
        guard let spot = landing else { return cancel() }
        let target: CGPoint
        if direct(next).counts {
            // Into the list next to this one, or from a row into another: it is gone where it was let go.
            target = CGPoint(x: place.start, y: place.across)
        } else if let lit = next.lit, let index = spots.rows.firstIndex(where: { $0.id == lit }) {
            target = CGPoint(x: spots.starts(gap: next.gap)[index] + (spots.rows[index].length - next.length) / 2, y: 0)
        } else {
            target = CGPoint(x: spots.start(ofGap: next.gap), y: 0)
        }
        next.isLanding = true
        now = next
        drop(next.ids, spot)
        land(at: target)
    }

    /// Back to where it was.
    public func cancel() {
        hold?.cancel()
        guard var next = now, !next.isLanding, let spots else { return }
        let before = rows.prefix { $0.id != next.id }
        next.gap = spots.rows.prefix { one in before.contains { $0.id == one.id } }.count
        next.lit = nil
        next.isLanding = true
        animated(look().makeRoom) { now = next }
        land(at: next.isGuest ? home : CGPoint(x: spots.start(ofGap: next.gap), y: 0))
    }

    private func land(at target: CGPoint) {
        guard !reduceMotion() else { return finish() }
        let id = now?.id
        withAnimation(look().land.animation()) {
            place.start = target.x
            place.across = target.y
        } completion: { [weak self] in
            guard let self, now?.isLanding == true, now?.id == id else { return }
            finish()
        }
    }

    private func finish() {
        hold?.cancel()
        over = nil
        spots = nil
        if now != nil { animated(look().makeRoom) { now = nil } }
    }

    /// The rows without the ones that are dragged. What is inside a dragged group goes along, however deep, and so does its end.
    public static func rest(of rows: [ReorderRow<ID>], without ids: [ID]) -> [ReorderRow<ID>] {
        var gone = Set(ids)
        return rows.filter { row in
            if gone.contains(row.id) { return false }
            guard let parent = row.parent, gone.contains(parent) else { return true }
            gone.insert(row.id)
            return false
        }
    }

    /// A list's tiles as they stand while one is dragged: the others with a place kept for it, and which ones are only places.
    /// `rows` are the same tiles as the drag knows them.
    public static func around<Tile: Identifiable>(_ now: Now?, tiles: [Tile], rows: [ReorderRow<ID>]) -> (tiles: [Tile], held: Set<ID>) where Tile.ID == ID {
        guard let now, !now.isGuest else { return (tiles, []) }
        guard !now.isLanding else { return (tiles, Set(now.ids)) }
        let there = Set(rest(of: rows, without: now.ids).map(\.id))
        var out = tiles.filter { there.contains($0.id) }
        if let held = tiles.first(where: { $0.id == now.id }) { out.insert(held, at: min(now.gap, out.count)) }
        return (out, [now.id])
    }

    private func animated(_ motion: AnimationLook, _ change: () -> Void) {
        guard !reduceMotion() else { return change() }
        withAnimation(motion.animation(), change)
    }
}

/// Lies behind a list inside its scroll view and turns presses into drags. A press that doesn't move stays a click. While
/// something is dragged near an end of what can be seen, the list goes along.
public struct ReorderSight<ID: Hashable>: NSViewRepresentable {
    private let drag: ReorderDrag<ID>
    private let axis: Axis
    private let rows: [ReorderRow<ID>]
    private let spacing: CGFloat
    private let isOn: Bool
    private let grabs: (CGPoint) -> (id: ID, place: CGRect)?
    private let onBegin: () -> Void

    public init(
        _ drag: ReorderDrag<ID>, axis: Axis, rows: [ReorderRow<ID>], spacing: CGFloat, isOn: Bool = true,
        grabs: @escaping (CGPoint) -> (id: ID, place: CGRect)? = { _ in nil }, onBegin: @escaping () -> Void = {}
    ) {
        self.drag = drag
        self.axis = axis
        self.rows = rows
        self.spacing = spacing
        self.isOn = isOn
        self.grabs = grabs
        self.onBegin = onBegin
    }

    public func makeNSView(context: Context) -> ReorderListener {
        let view = ReorderListener()
        // Since macOS 14 a view that doesn't clip counts what lies beside it as visible, and would take the presses there.
        view.clipsToBounds = true
        return view
    }

    public func updateNSView(_ view: ReorderListener, context: Context) {
        drag.know(rows, spacing: spacing)
        drag.scrolled = { [weak view] in view?.scrolled ?? 0 }
        drag.grabs = grabs
        drag.inWindow = { [weak view] in view?.inWindow($0) }
        drag.fromWindow = { [weak view] in view?.seen(at: $0) }
        view.axis = axis
        view.isOn = isOn
        view.look = drag.look
        view.isDragging = { [weak drag] in drag?.isDragging ?? false }
        view.begin = { [weak drag] in
            guard drag?.begin(at: $0) == true else { return false }
            onBegin()
            return true
        }
        view.move = { [weak drag] in drag?.move(to: $0) }
        view.end = { [weak drag] in drag?.end() }
        view.cancel = { [weak drag] in drag?.cancel() }
    }

    public static func dismantleNSView(_ view: ReorderListener, coordinator: ()) { view.stop() }
}

public final class ReorderListener: NSView {
    public fileprivate(set) var axis: Axis = .horizontal
    var isOn = true
    var look: () -> ReorderLook = { MacLook.current.rows() }
    var isDragging: () -> Bool = { false }
    /// Points are along the list first, then across it.
    var begin: (CGPoint) -> Bool = { _ in false }
    var move: (CGPoint) -> Void = { _ in }
    var end: () -> Void = {}
    var cancel: () -> Void = {}

    private var monitor: Any?
    private var pressed: CGPoint?
    /// Where the pointer is in the window, so that the list can go along while it holds still.
    private var pointer: CGPoint = .zero
    private var along: Timer?
    private var lastStep: TimeInterval = 0

    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                self.map { $0.hear(event) } ?? event
            }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pressed = nil
        along?.invalidate()
        along = nil
        if isDragging() { cancel() }
    }

    var scrolled: CGFloat { axis == .horizontal ? visibleRect.minX : visibleRect.minY }

    private func spot(_ inWindow: CGPoint) -> CGPoint {
        let here = convert(inWindow, from: nil)
        return axis == .horizontal ? here : CGPoint(x: here.y, y: here.x)
    }

    fileprivate func inWindow(_ spot: CGPoint) -> CGPoint? {
        window == nil ? nil : convert(axis == .horizontal ? spot : CGPoint(x: spot.y, y: spot.x), to: nil)
    }

    /// Nil where nothing of the list can be seen.
    fileprivate func seen(at inWindow: CGPoint) -> CGPoint? {
        window != nil && visibleRect.contains(convert(inWindow, from: nil)) ? spot(inWindow) : nil
    }

    /// What is left of an event for everybody else: nil once it belongs to the drag.
    public func hear(_ event: NSEvent) -> NSEvent? {
        guard event.window === window, let window else { return event }
        switch event.type {
        case .leftMouseDown:
            pressed = nil
            if isOn, visibleRect.contains(convert(event.locationInWindow, from: nil)), !isTyping(at: event.locationInWindow, in: window) {
                pressed = event.locationInWindow
            }
            return event
        case .leftMouseDragged:
            pointer = event.locationInWindow
            if isDragging() {
                move(spot(pointer))
                return nil
            }
            guard let from = pressed, hypot(pointer.x - from.x, pointer.y - from.y) >= CGFloat(look().minimumDistance) else { return event }
            pressed = nil
            guard begin(spot(from)) else { return event }
            goAlong()
            move(spot(pointer))
            // Whatever was pressed hears that the pointer went far away, so letting go is no click.
            return elsewhere(event, as: .leftMouseDragged)
        case .leftMouseUp:
            pressed = nil
            guard along != nil else { return event }
            along?.invalidate()
            along = nil
            if isDragging() { end() }
            return elsewhere(event, as: .leftMouseUp)
        case .keyDown:
            guard event.keyCode == 53, isDragging() else { return event }
            cancel()
            return nil
        default:
            return event
        }
    }

    private func isTyping(at point: CGPoint, in window: NSWindow) -> Bool {
        let hit = window.contentView.flatMap { $0.hitTest($0.superview?.convert(point, from: nil) ?? point) }
        return hit is NSTextField || hit is NSText
    }

    private func elsewhere(_ event: NSEvent, as type: NSEvent.EventType) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: CGPoint(x: -100_000, y: -100_000), modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                           windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: 0)
    }

    /// Runs from the start of a drag until the button is let go.
    private func goAlong() {
        lastStep = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(timer, forMode: .common)
        along = timer
    }

    private func step() {
        let time = ProcessInfo.processInfo.systemUptime
        defer { lastStep = time }
        guard isDragging(), let scroll = enclosingScrollView else { return }
        let look = look()
        let clip = scroll.contentView
        let across = axis == .horizontal
        let seen = clip.bounds
        let here = clip.convert(pointer, from: nil)
        let at = across ? here.x - seen.minX : here.y - seen.minY
        let size = across ? seen.width : seen.height
        let near = CGFloat(look.edge)
        let push = at < near ? -(near - at) / near : at > size - near ? (at - (size - near)) / near : 0
        guard push != 0 else { return }
        let whole = across ? (scroll.documentView?.frame.width ?? 0) : (scroll.documentView?.frame.height ?? 0)
        let from = across ? seen.minX : seen.minY
        let to = min(max(0, whole - size), max(0, from + min(1, max(-1, push)) * CGFloat(look.speed) * CGFloat(time - lastStep)))
        guard abs(to - from) > 0.1 else { return }
        clip.scroll(to: across ? CGPoint(x: to, y: seen.minY) : CGPoint(x: seen.minX, y: to))
        scroll.reflectScrolledClipView(clip)
        move(spot(pointer))
    }
}

/// The dragged one, in the air above its list. It lies over the scroll view, so it can leave the list's own edges.
public struct ReorderFloat<ID: Hashable, Content: View>: View {
    @ObservedObject private var drag: ReorderDrag<ID>
    private let axis: Axis
    private let content: (ID) -> Content

    public init(_ drag: ReorderDrag<ID>, axis: Axis, @ViewBuilder content: @escaping (ID) -> Content) {
        self.drag = drag
        self.axis = axis
        self.content = content
    }

    public var body: some View {
        if let now = drag.now {
            content(now.id)
                .modifier(InTheAir(place: drag.place, goesIn: now.lit != nil, isLanding: now.isLanding, axis: axis, scrolled: drag.scrolled))
        }
    }
}

/// Follows the pointer. What is in the air is made once: only its place is new with every move.
private struct InTheAir<ID: Hashable>: ViewModifier {
    @ObservedObject var place: ReorderDrag<ID>.Place
    let goesIn: Bool
    let isLanding: Bool
    let axis: Axis
    let scrolled: () -> CGFloat

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let rows = look.rows(ReorderLook.self)
        let start = place.start - scrolled()
        let isStill = reduceMotion || isLanding
        content
            .scaleEffect(goesIn ? CGFloat(isLanding ? rows.tuckScale / 2 : rows.tuckScale) : isStill ? 1 : CGFloat(rows.liftScale))
            .rotationEffect(.degrees(isStill || goesIn || axis == .vertical ? 0 : rows.liftTurn))
            .opacity(goesIn && isLanding ? 0 : 1)
            .shadow(color: look.colour(rows.shadowColour, scheme: scheme), radius: isLanding ? 0 : CGFloat(rows.shadow.radius), y: isLanding ? 0 : CGFloat(rows.shadow.y))
            .offset(x: axis == .horizontal ? start : place.across, y: axis == .horizontal ? place.across : start)
            .animation(reduceMotion ? nil : rows.land.animation(), value: goesIn)
            .animation(reduceMotion ? nil : rows.land.animation(), value: isLanding)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
