import AppKit
import CoreGraphics
import Foundation
import ScreenLookMacChrome
import XdiveCore

/// Where a mark's thing is now.
public enum MarkPlace: Equatable, Sendable {
    case at(CGRect)
    case hidden
    case gone
    /// Its app didn't say in time. The mark stays where it is.
    case silent
}

/// A spot in the points all screens share, and how to look again where it is. Without `look` it stands still.
public struct MarkSpot: Sendable {
    public var rect: CGRect
    public var look: (@Sendable () -> MarkPlace)?
    /// Where its thing's app says that it is, and the app.
    var now: (@Sendable () -> SecureFieldMask.Field.Now)?
    var app: pid_t?
}

public extension MarkSpot {
    init(rect: CGRect, look: (@Sendable () -> MarkPlace)? = nil) {
        self.rect = rect
        self.look = look
        self.now = nil
        self.app = nil
    }
}

/// A mark an AI asked for, with its spots found. `at` may be empty: a note, or an arrow that only points to `to`.
public struct NewMark {
    public var id: String
    public var by: String
    public var kind: MarkKind
    public var at: [MarkSpot] = []
    public var to: MarkSpot?
    public var text: String?
    public var number: Int?
    /// The SVG path of a drawing, and the field it was drawn in.
    public var path: String?
    public var view: CGSize?
    /// How long the mark stays once it is drawn. Nil: it stays.
    public var seconds: Double?
    public var says: String
    var color: String?
    var width: Double?
    var layer: String?
    var on: String?
    var picturePose: DrawingPicturePose?
    /// What it covers is black for everybody who watches this screen, as long as the mark is there.
    var cover: SecureFieldMask.Cover?
}

public extension NewMark {
    init(
        id: String,
        by: String,
        kind: MarkKind,
        at: [MarkSpot] = [],
        to: MarkSpot? = nil,
        text: String? = nil,
        number: Int? = nil,
        path: String? = nil,
        view: CGSize? = nil,
        seconds: Double? = nil,
        says: String
    ) {
        self.id = id
        self.by = by
        self.kind = kind
        self.at = at
        self.to = to
        self.text = text
        self.number = number
        self.path = path
        self.view = view
        self.seconds = seconds
        self.says = says
        self.cover = nil
    }
}

/// What a look found for one mark: a place for each of its spots, in order. Nil: that spot stands still.
struct MarkLookAnswer: Sendable {
    var id: String
    var places: [MarkPlace?]
}

/// The spots of one mark that are looked at again.
struct MarkAsk: Sendable {
    var id: String
    var spots: [MarkSpot]
}

/// Pending pen motion or a live target. Finished drawings live only on the layer.
@MainActor
public final class LiveMark: Identifiable {
    public nonisolated let id: String
    public let by: String
    /// What the AI is called, for the words that say the mark to somebody who cannot see it.
    public let name: String
    public let kind: MarkKind
    public let path: String?
    fileprivate let view: CGSize?
    public let text: String?
    public let number: Int?
    public let says: String
    /// Which of the look's cursor colours is the AI's.
    public let colour: Int
    /// What is drawn, in the points all screens share.
    public fileprivate(set) var shape: MarkShape
    /// The part of the mark drawn so far (0...1).
    public fileprivate(set) var drawn = 0.0
    /// How much of the mark shows (0...1).
    public fileprivate(set) var opacity = 0.0
    /// Where the words go, in the points all screens share.
    public fileprivate(set) var labelAt: CGPoint?
    /// The thing it marks, in the points all screens share. For a note, its place.
    fileprivate(set) var thing: CGRect
    fileprivate(set) var toRect: CGRect?
    fileprivate(set) var wordsSize = CGSize.zero
    /// What else is there, seen from its thing: it comes along when that moves.
    fileprivate var around: [CGRect] = []
    /// The spots it is looked at by: first those of `at`, then `to`.
    fileprivate let spots: [MarkSpot]
    fileprivate let atCount: Int
    fileprivate let stay: Double?
    var color = ""
    fileprivate let pen: MarkInkRows
    fileprivate static let labelSize: CGFloat = 14
    var layer: String?
    fileprivate var on: String?
    fileprivate var picturePose: DrawingPicturePose?
    fileprivate var batch = ""
    var sent: (part: Double, alpha: Double)?
    var changed = true
    fileprivate var hidden = false
    /// A cursor takes the pen there, so the pen is drawn with it.
    fileprivate var hand = false
    fileprivate var arrivesAt: Double?
    fileprivate var startedAt: Double?
    fileprivate var seconds = 0.0
    fileprivate var finishedAt: Double?
    fileprivate var leavingSince: Double?
    fileprivate var cover: SecureFieldMask.Cover?

    fileprivate init(id: String, by: String, name: String, kind: MarkKind, path: String?, view: CGSize?, text: String?, number: Int?, says: String,
                     colour: Int, pen: MarkInkRows, shape: MarkShape, thing: CGRect, toRect: CGRect?, spots: [MarkSpot], atCount: Int, stay: Double?) {
        self.id = id
        self.by = by
        self.name = name
        self.kind = kind
        self.path = path
        self.view = view
        self.text = text
        self.number = number
        self.says = says
        self.colour = colour
        self.pen = pen
        self.shape = shape
        self.thing = thing
        self.toRect = toRect
        self.spots = spots
        self.atCount = atCount
        self.stay = stay
    }

    fileprivate var isNote: Bool { atCount == 0 }
    fileprivate var hasWords: Bool { !(text ?? "").isEmpty }
    fileprivate var isDrawing: Bool { startedAt != nil && finishedAt == nil && leavingSince == nil }
    /// Where the pen goes first: the start of the ink, or the middle of the thing when there is no ink.
    fileprivate var handTarget: CGPoint {
        shape.strokes.isEmpty && shape.areas.isEmpty ? CGPoint(x: thing.midX, y: thing.midY) : shape.pen(at: 0)
    }
    /// What the mark takes up on the screen: its ink, its thing and its words.
    fileprivate var ink: CGRect { shape.bounds == .zero ? thing : shape.bounds }

    func frame(save: Bool, gone: Bool) -> [String: Any] {
        var row: [String: Any] = ["id": id, "by": by, "batch": batch, "name": name, "part": drawn, "alpha": opacity, "save": save, "gone": gone]
        if changed || save {
            row["lines"] = shape.strokes.map { $0.map { [$0.x, $0.y] } }
            row["areas"] = shape.areas.map { [$0.minX, $0.minY, $0.width, $0.height] }
            row["cover"] = shape.covers
            row["follows"] = spots.contains { $0.look != nil }
            row["color"] = color
            row["ink"] = [
                "width": pen.width, "pressure": pen.pressure, "taper": pen.taper, "thin_ends": pen.thinEnds,
                "edge": pen.casing.light, "edge_width": pen.casingWidth,
                "shadow": ["colour": pen.shadow.colour.light, "radius": pen.shadow.radius, "y": pen.shadow.y] as [String: Any],
            ] as [String: Any]
            row["layer"] = layer
            if let on { row["on"] = on }
            if let pose = picturePose {
                row["picture_pose"] = ["ref": pose.ref, "offset": pose.offset, "scale": pose.scale, "angle": pose.angle] as [String: Any]
            }
            var labels = [[Any]]()
            if let number { labels.append([String(number), thing.minX - 12, thing.minY - 12, 13, 24, 24, "step"]) }
            if let text, let at = labelAt { labels.append([text, at.x, at.y, Self.labelSize, wordsSize.width, wordsSize.height]) }
            row["labels"] = labels
        }
        changed = false
        sent = (drawn, opacity)
        return row
    }
}

/// Moves each pen separately. Only the layer paints, picks and keeps the result.
@MainActor
public final class LiveMarks {
    public private(set) var shown: [LiveMark] = []
    var layer: (([[String: Any]]) -> Void)?
    private let colours = MacLook.current.rows(CursorLook.self).colours
    /// The AI's cursor flies to `to`; the value is how many seconds until it is there. Nil: it has none on this screen.
    public var lead: ((_ by: String, _ to: CGPoint) -> Double?)?
    /// The AI's pen: its point each frame while one of its marks is drawn, and nil once none is.
    public var pen: ((_ by: String, _ at: CGPoint?) -> Void)?
    /// What the AI is called, and which of the look's cursor colours it has.
    public var who: ((_ by: String) -> (name: String, colour: Int))?
    /// Whether you want to see what it puts on the screen.
    public var shows: ((_ by: String) -> Bool)?
    /// The visible part of each screen, in the points all screens share, and where the person's pointer is.
    public var screens: [CGRect] = []
    public var pointer = CGPoint.zero
    /// Runs a look off the main thread, and gives its answers back on the main thread. Tests run both where they are.
    var runLook: (@escaping @Sendable () -> [MarkLookAnswer], @escaping @MainActor ([MarkLookAnswer]) -> Void) -> Void = { work, back in
        DispatchQueue.global(qos: .userInitiated).async {
            let answers = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { back(answers) } }
        }
    }

    private let look: MarkLook
    private let card: CursorCardRows
    private var lastStep: Double?
    private var lastNow = 0.0
    private var looking = false
    private var nextLook = 0.0
    private var movedAt = -Double.infinity
    /// The AIs whose pen was given a point and has not been told it is done.
    private var penOn: Set<String> = []

    public init(look: MarkLook = MacLook.current.rows(), card: CursorCardRows = MacLook.current.rows(CursorLook.self).card) {
        self.look = look
        self.card = card
    }

    // MARK: What it is told

    /// Queue every stroke in order.
    /// `around`: what else is there, as far as anybody knows. Their words hide as little of it as they can.
    public func show(_ marks: [NewMark], around: [CGRect] = [], now: Double) {
        lastNow = now
        let batch = UUID().uuidString
        for mark in marks {
            let line = makeMark(mark, around: around)
            line.batch = batch
            shown.append(line)
        }
        layOutWords()
    }

    /// Takes away one AI's marks: those named by `ids`, or all of them when `ids` is empty. When `by` is empty, takes away every AI's marks.
    /// With a place, only those whose middle lies in it. Returns how many went.
    @discardableResult
    public func clear(by: String, ids: [String], in place: CGRect? = nil) -> Int {
        let gone = shown.filter { mark in
            (by.isEmpty || mark.by == by) && mark.leavingSince == nil && (ids.isEmpty || ids.contains(mark.id))
                && place.map { $0.contains(CGPoint(x: mark.ink.midX, y: mark.ink.midY)) } != false
        }
        for mark in gone { leave(mark, now: lastNow) }
        layOutWords()
        return gone.count
    }

    /// Stop following what went, and put down a pen that still had more to draw in this request.
    /// Protected covers stay active until their own ID is explicitly taken off.
    func tookOff(ids: Set<String>, batches: Set<String>) {
        let gone = shown.filter { ids.contains($0.id) || (batches.contains($0.batch) && $0.finishedAt == nil && $0.cover == nil && !$0.shape.covers) }
        for mark in gone { mark.cover = nil }
        let stopped = Set(gone.map(\.id))
        shown.removeAll { stopped.contains($0.id) }
        for by in Set(gone.map(\.by)) where penOn.contains(by) && !shown.contains(where: { $0.by == by && $0.isDrawing }) {
            penOn.remove(by)
            pen?(by, nil)
        }
        if !gone.isEmpty {
            layer?(gone.map { ["id": $0.id, "by": $0.by, "gone": true] })
            layOutWords()
        }
    }

    /// Esc leaves covers: only their own X, or whoever laid them, shows friends again what is under them.
    public func clearAll(butCovers: Bool = false) {
        for mark in shown where mark.leavingSince == nil && !(butCovers && mark.shape.covers) { leave(mark, now: lastNow) }
        layOutWords()
    }

    /// Once a frame. Costs nothing while there are no marks.
    public func step(now: Double) {
        guard !shown.isEmpty else {
            lastStep = nil
            return
        }
        let dt = min(max(now - (lastStep ?? now - 1 / 60), 0), 1 / 20)
        lastStep = now
        lastNow = now
        let reduce = Theme.Motion.reduce
        advance(now: now, reduce: reduce)
        settle(now: now, dt: dt)
        if !looking, now >= nextLook { lookAround(now: now) }
    }

    // MARK: Making a mark

    private func makeMark(_ mark: NewMark, around: [CGRect]) -> LiveMark {
        let thing = mark.at.isEmpty ? noteRect() : mark.at.map(\.rect).reduce(CGRect.null) { $0.union($1) }
        let toRect = mark.to?.rect
        let shape = build(kind: mark.kind, path: mark.path, view: mark.view, seed: mark.id, thing: thing, to: toRect), who = who?(mark.by)
        var pen = look.ink
        if let width = mark.width { pen.width = width }
        let made = LiveMark(id: mark.id, by: mark.by, name: who?.name ?? mark.by, kind: mark.kind, path: mark.path, view: mark.view, text: mark.text,
                            number: mark.number, says: mark.says, colour: who?.colour ?? 0, pen: pen, shape: shape, thing: thing,
                            toRect: toRect, spots: mark.at + (mark.to.map { [$0] } ?? []), atCount: mark.at.count, stay: mark.seconds)
        let shade = colours.indices.contains(made.colour) ? colours[made.colour].light : "#3478ea"
        made.color = mark.color ?? shade
        made.layer = mark.layer
        made.on = mark.on
        made.picturePose = mark.picturePose
        made.wordsSize = mark.text.map { MarkWords.size($0, card: card, fontSize: LiveMark.labelSize, maxLines: look.label.lines) } ?? .zero
        made.around = around.map { $0.offsetBy(dx: -thing.minX, dy: -thing.minY) }
        made.cover = mark.cover
        return made
    }

    /// The ink for a kind of mark: round `thing`, or from `thing` to `to`.
    private func build(kind: MarkKind, path: String?, view: CGSize?, seed: String, thing: CGRect, to: CGRect?) -> MarkShape {
        switch kind {
        case .circle: return MarkShape.circle(thing, seed: seed, look)
        case .box: return MarkShape.box(thing, seed: seed, look)
        case .highlight: return MarkShape.highlight(thing, look)
        case .underline: return MarkShape.underline(thing, look)
        case .cross: return MarkShape.cross(thing, look)
        case .cover: return MarkShape.cover(thing, look)
        case .arrow, .line: return MarkShape.line(from: thing, to: to ?? thing, arrow: kind == .arrow, look)
        case .draw: return path.flatMap { MarkShape.path($0, view: view, in: thing, look) } ?? .empty
        case .label, .step: return .empty
        }
    }

    /// A note's place: a square in the middle of the upper third of the screen the pointer is on.
    private func noteRect() -> CGRect {
        let screen = screens.first { $0.contains(pointer) } ?? screens.first ?? .zero
        let side = CGFloat(look.live.noteSide)
        return CGRect(x: screen.midX - side / 2, y: screen.minY + screen.height * CGFloat(look.live.noteFromTop), width: side, height: side)
    }

    /// The visible part of the screen a thing is on. The menu bar and the Dock lie beside it.
    private func screenHolding(_ rect: CGRect) -> CGRect {
        func away(_ r: CGRect) -> CGFloat { hypot(max(r.minX - rect.midX, 0, rect.midX - r.maxX), max(r.minY - rect.midY, 0, rect.midY - r.maxY)) }
        return screens.min { away($0) < away($1) } ?? .zero
    }

    // MARK: Drawing

    /// Each AI draws one mark at a time. Its next mark starts when its cursor is there (or at once without one).
    private func advance(now: Double, reduce: Bool) {
        let owners = Set(shown.filter { $0.leavingSince == nil }.map(\.by))
        for by in owners {
            let mine = shown.filter { $0.by == by && $0.leavingSince == nil }
            for mark in mine where mark.isDrawing { draw(mark, by: by, now: now) }
            guard !mine.contains(where: { $0.isDrawing }), let next = mine.first(where: { $0.startedAt == nil }) else { continue }
            if next.arrivesAt == nil {
                let seconds = lead?(by, next.handTarget)
                next.hand = !reduce && seconds != nil
                next.arrivesAt = reduce ? now : now + (seconds ?? 0)
            }
            guard now >= (next.arrivesAt ?? .infinity) else { continue }
            start(next, now: now, reduce: reduce, waiting: mine.filter { $0.startedAt == nil }.count)
            draw(next, by: by, now: now)
        }
        // The pen is put away once none of its AI's marks is drawn.
        let idle = penOn.filter { by in !shown.contains { $0.by == by && $0.isDrawing } }
        for by in idle { pen?(by, nil) }
        penOn.subtract(idle)
    }

    /// A mark waited for by more than `manyAbove` others takes `manyShare` of its time, so a long list is there soon.
    private func start(_ mark: LiveMark, now: Double, reduce: Bool, waiting: Int) {
        mark.startedAt = now
        let cover = mark.shape.covers
        let share = waiting > look.live.manyAbove ? look.live.manyShare : 1
        mark.seconds = reduce || cover ? 0 : look.seconds(for: mark.shape) * share
        // A cover is opaque from its first moment. Under Reduce Motion the whole mark fades in.
        let opacity = reduce && !cover ? 0.0 : 1.0
        if mark.opacity != opacity { mark.opacity = opacity }
    }

    private func draw(_ mark: LiveMark, by: String, now: Double) {
        guard let started = mark.startedAt else { return }
        let part = mark.seconds > 0 ? LiveMarks.ease(min(max((now - started) / mark.seconds, 0), 1)) : 1
        if mark.drawn != part { mark.drawn = part }
        if mark.hand {
            pen?(by, mark.shape.pen(at: part))
            penOn.insert(by)
        }
        if part >= 1 {
            mark.finishedAt = now
            Announcer.shared.announce("\(mark.name): \(mark.says)")
        }
    }

    /// The pen starts and ends a little slower than it goes in the middle.
    private static func ease(_ part: Double) -> Double { part * part * (3 - 2 * part) }

    /// Fades marks in and out, and takes them away when they have stayed for their seconds and faded.
    private func settle(now: Double, dt: Double) {
        for mark in shown where mark.leavingSince == nil {
            if let finished = mark.finishedAt, let stay = mark.stay, now - finished >= stay { leave(mark, now: now) }
        }
        let fade = look.live.fadeSeconds, unseen = Set(shown.map(\.by)).filter { shows?($0) == false }
        for mark in shown {
            if let since = mark.leavingSince {
                let next = max(0, min(mark.opacity, 1 - (now - since) / look.leaveSeconds))
                if mark.opacity != next { mark.opacity = next }
            } else {
                let target = mark.hidden || mark.startedAt == nil || unseen.contains(mark.by) ? 0.0 : 1.0
                let next = mark.opacity < target ? min(target, mark.opacity + dt / fade) : max(target, mark.opacity - dt / fade)
                if mark.opacity != next { mark.opacity = next }
            }
        }
        var rows = [[String: Any]]()
        shown.removeAll { mark in
            let gone = mark.leavingSince.map { now - $0 >= look.leaveSeconds } ?? false
            // What covers something stays with whoever keeps it black for others.
            let save = layer != nil && mark.cover == nil && !mark.shape.covers && mark.finishedAt != nil && mark.stay == nil && mark.leavingSince == nil
                && mark.opacity == 1 && !mark.spots.contains { $0.look != nil }
            if layer != nil, mark.startedAt != nil, gone || save || mark.changed || mark.sent?.part != mark.drawn || mark.sent?.alpha != mark.opacity {
                rows.append(mark.frame(save: save, gone: gone))
            }
            if gone { mark.cover = nil }
            return gone || save
        }
        if !rows.isEmpty { layer?(rows) }
    }

    private func leave(_ mark: LiveMark, now: Double) {
        if mark.leavingSince == nil { mark.leavingSince = now }
    }

    // MARK: Staying on the thing

    /// Asks where every mark's thing is, off the main thread, and only when there is one to ask. More often while something moves.
    private func lookAround(now: Double) {
        let moving = now - movedAt < look.live.movingSeconds
        nextLook = now + (moving ? look.live.lookWhileMovingSeconds : look.live.lookEverySeconds)
        let asks = shown.filter { $0.leavingSince == nil && $0.spots.contains { $0.look != nil } }.map { MarkAsk(id: $0.id, spots: $0.spots) }
        guard !asks.isEmpty else { return }
        looking = true
        runLook({ asks.map { ask in MarkLookAnswer(id: ask.id, places: ask.spots.map { $0.look?() }) } }) { [weak self] answers in
            self?.apply(answers, now: now)
        }
    }

    private func apply(_ answers: [MarkLookAnswer], now: Double) {
        looking = false
        var changed = false
        for answer in answers {
            guard let mark = shown.first(where: { $0.id == answer.id && $0.leavingSince == nil }) else { continue }
            let places = zip(mark.spots, answer.places).map { spot, place in place ?? .at(spot.rect) }
            guard !places.contains(.silent) else { continue }
            let atPlaces = Array(places.prefix(mark.atCount))
            let to: MarkPlace? = places.count > mark.atCount ? places[mark.atCount] : nil
            let visible = atPlaces.compactMap { place -> CGRect? in
                if case .at(let rect) = place { return rect }
                return nil
            }
            let allGone = !atPlaces.isEmpty && atPlaces.allSatisfy { $0 == .gone }
            if allGone || to == .gone {
                leave(mark, now: now)
                changed = true
            } else if to == .hidden || (!mark.isNote && visible.isEmpty) {
                mark.hidden = true
            } else {
                mark.hidden = false
                var toRect = mark.toRect
                if case .at(let rect)? = to { toRect = rect }
                let thing = mark.isNote ? mark.thing : visible.dropFirst().reduce(visible[0]) { $0.union($1) }
                if place(mark, thing: thing, to: toRect, now: now) { changed = true }
            }
        }
        if changed { layOutWords() }
    }

    /// Moves a mark to where its thing is. Its ink moves along, and is made new only when the thing changed size.
    private func place(_ mark: LiveMark, thing: CGRect, to: CGRect?, now: Double) -> Bool {
        guard thing != mark.thing || to != mark.toRect else { return false }
        movedAt = now
        let resize = CGFloat(look.live.resizeMoreThan)
        let resized = abs(thing.width - mark.thing.width) > resize || abs(thing.height - mark.thing.height) > resize
        let isLine = mark.kind == .arrow || mark.kind == .line
        if resized || isLine {
            mark.shape = build(kind: mark.kind, path: mark.path, view: mark.view, seed: mark.id, thing: thing, to: to)
        } else {
            mark.shape = mark.shape.moved(by: CGPoint(x: thing.minX - mark.thing.minX, y: thing.minY - mark.thing.minY))
        }
        mark.changed = true
        mark.thing = thing
        mark.toRect = to
        return true
    }

    // MARK: Words

    /// Where each mark's words go: beside its ink, or for a note, at its place. Words never cover another mark or another label.
    private func layOutWords() {
        let live = shown.filter { $0.leavingSince == nil }
        var taken: [CGRect] = []
        for mark in live where mark.hasWords {
            let origin: CGPoint
            if mark.isNote && taken.isEmpty {
                origin = CGPoint(x: mark.thing.midX - mark.wordsSize.width / 2, y: mark.thing.minY)
            } else {
                let others = live.filter { $0 !== mark }.map { $0.ink }
                origin = MarkWords.place(size: mark.wordsSize, beside: mark.ink, of: mark.thing, avoiding: others + taken,
                                         hiding: mark.around.map { $0.offsetBy(dx: mark.thing.minX, dy: mark.thing.minY) },
                                         within: screenHolding(mark.thing), gap: CGFloat(look.live.wordGap))
            }
            taken.append(CGRect(origin: origin, size: mark.wordsSize))
            if mark.labelAt != origin {
                mark.labelAt = origin
                mark.changed = true
            }
        }

    }
}

extension MarkShape {
    /// The same ink, moved by `offset` points.
    func moved(by offset: CGPoint) -> MarkShape {
        guard offset != .zero else { return self }
        func shift(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + offset.x, y: point.y + offset.y) }
        let moved = areas.map { $0.offsetBy(dx: offset.x, dy: offset.y) }
        var copy = MarkShape(strokes: strokes.map { $0.map(shift) }, areas: moved, inflate: 0, covers: covers)
        copy.length = length
        copy.bounds = bounds.offsetBy(dx: offset.x, dy: offset.y)
        return copy
    }
}

/// Where the words of a mark go, and how large they are.
enum MarkWords {
    /// The box the words take, as a cursor's card draws its words: one line while they fit, more lines up to the card's width.
    static func size(_ text: String, card: CursorCardRows, fontSize: CGFloat? = nil, maxLines: Int? = nil) -> CGSize {
        let sides = CGFloat(card.padding + card.wordsLeading)
        let most = CGFloat(card.maxWidth) - sides * 2
        let font = NSFont.systemFont(ofSize: fontSize ?? CGFloat(card.name.size), weight: weight(card.word.weight))
        let box = (text as NSString).boundingRect(with: CGSize(width: most, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
                                                  attributes: [.font: font])
        let limit = maxLines.map { CGFloat($0) * ceil(font.ascender - font.descender + font.leading) } ?? .greatestFiniteMagnitude
        let lines = min(ceil(box.height), limit) + CGFloat(card.wordsLeading) * 2
        return CGSize(width: ceil(min(box.width, most)) + sides * 2, height: max(CGFloat(card.height), lines))
    }

    /// Of the places that fit, the one that hides the least of `things`, in the order: right of the ink, left, under, above.
    /// Fitting means on the screen, not on the ink and not on any of `taken`. When none fits, the first place, moved onto the
    /// screen. A small button that disappears counts as much as a page that does, so words rather lie on a page than on a button.
    static func place(size: CGSize, beside ink: CGRect, of thing: CGRect? = nil, avoiding taken: [CGRect], hiding things: [CGRect] = [],
                      within screen: CGRect, gap: CGFloat) -> CGPoint {
        let width = size.width, height = size.height
        let places = [
            CGPoint(x: ink.maxX + gap, y: ink.midY - height / 2),
            CGPoint(x: ink.minX - gap - width, y: ink.midY - height / 2),
            CGPoint(x: ink.midX - width / 2, y: ink.maxY + gap),
            CGPoint(x: ink.midX - width / 2, y: ink.minY - gap - height),
        ]
        func fits(_ origin: CGPoint) -> Bool {
            let rect = CGRect(origin: origin, size: size)
            return screen.contains(rect) && !rect.intersects(ink) && !taken.contains { $0.intersects(rect) }
        }
        // What the thing itself lies in is hidden wherever the words go.
        let others = things.filter { !$0.isEmpty && !$0.contains(thing ?? ink) }
        func hides(_ origin: CGPoint) -> CGFloat {
            others.reduce(0) { sum, other in
                let part = other.intersection(CGRect(origin: origin, size: size))
                return part.isEmpty ? sum : sum + part.width * part.height / (other.width * other.height)
            }
        }
        if let origin = places.filter(fits).min(by: { hides($0) < hides($1) }) { return origin }  // of equals the first
        let first = places[0]
        return CGPoint(x: min(max(first.x, screen.minX), max(screen.minX, screen.maxX - width)),
                       y: min(max(first.y, screen.minY), max(screen.minY, screen.maxY - height)))
    }

    private static func weight(_ name: String) -> NSFont.Weight {
        switch name {
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return .regular
        }
    }
}
