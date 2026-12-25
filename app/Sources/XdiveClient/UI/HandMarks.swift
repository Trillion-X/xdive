import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

extension HandLoops.Numbers: LookRows {
    public static var key: String { "hand-loops" }
}

/// What somebody drew on the screen layer and gives to an AI.
public struct Drawing: Equatable, Sendable {
    public var id: String
    public var place: CGRect
    public var isOnPaper: Bool
    public var picture: Data
    public var clear: Data?
    public var words: [String]
    public var under: Data?
    public var page: String?

    public init(id: String, place: CGRect, isOnPaper: Bool, picture: Data, clear: Data? = nil,
                words: [String], under: Data? = nil, page: String? = nil) {
        (self.id, self.place, self.isOnPaper, self.picture) = (id, place, isOnPaper, picture)
        (self.clear, self.words, self.under, self.page) = (clear, words, under, page)
    }
}

/// What you circle with your hand while you hold the talk key. Ink follows your pointer once you go round something, closes round
/// the thing you mean and says its name. It stays until you asked about it.
@MainActor
public final class HandMarks: ObservableObject {
    /// One loop you closed.
    public struct Ring: Identifiable {
        public let id: Int
        public fileprivate(set) var thing: HandThing
        /// As your hand drew it, and what is seen of it now.
        fileprivate let drawn: [CGPoint]
        fileprivate(set) var ink: MarkShape
        /// Where its name goes.
        fileprivate(set) var words: CGPoint?
        fileprivate var picture: HandSight.Picture?
        /// You waved at it, and didn't circle it.
        fileprivate var isWaved = false
        /// The way from your loop to the ring round the thing.
        fileprivate var settling: (from: [CGPoint], to: MarkShape, since: Double)?
    }

    @Published public private(set) var rings: [Ring] = []
    public private(set) var drawing: Drawing?
    public var layer: (isNew: () -> Bool, drawing: () async -> Drawing?)?
    public var gave: ((_ drawing: String, _ to: String) -> Void)?
    var place: CGRect? { rings.last?.thing.rect ?? drawing?.place }
    /// All screens, and first the main one, which is the one an AI sees.
    var drawingScreens = { Displays.all().map(OverlayGeometry.frame(of:)) }
    /// How long your words wait for the drawing, in seconds. A busy Mac needs a while to paint it.
    var drawingComesWithin = 8.0
    private(set) var drawings = 0

    /// What you ask once the key is up. It's about the drawing you made for it, whatever you give away before your words are here.
    @MainActor private final class Question {
        private var drawing: Drawing?
        private(set) var isComing: Bool
        private var then: ((Drawing?) -> Void)?

        init(about drawing: Drawing?, isComing: Bool = false) { (self.drawing, self.isComing) = (drawing, isComing) }

        func comes(_ drawing: Drawing?) {
            guard isComing else { return }
            (self.drawing, isComing) = (drawing, false)
            then?(drawing)
        }

        func whenHere(_ then: @escaping (Drawing?) -> Void) {
            if isComing { self.then = then } else { then(drawing) }
        }
    }
    private var question: Question?
    /// What lies under each drawing, by its name.
    private var below: [String: Data] = [:]
    private var looking: [String: Task<Void, Never>] = [:]

    public func give(_ drawing: Drawing) {
        drawings += 1
        self.drawing = drawing
        goesAt = .infinity
        below[drawing.id] = nil
        guard !drawing.isOnPaper, drawing.under == nil else { return }
        looking[drawing.id] = Task.detached(priority: .userInitiated) { [weak self, look] in
            await look(drawing.place, nil) { _, picture in
                if !Task.isCancelled, let picture { self?.below[drawing.id] = ScreenCapturer.jpeg(picture.image, quality: 0.85) }
            }
        }
    }

    /// Your words are here. They wait for the drawing you made with them.
    func whenHere(_ then: @escaping (Drawing?) -> Void) {
        let mine = question ?? Question(about: drawing)
        question = nil
        mine.whenHere(then)
    }

    /// The card that opens now is about this one, also when you gave another one away meanwhile.
    func isAbout(_ drawing: Drawing?) { self.drawing = drawing }

    /// A page that stopped answering mustn't keep your words.
    private func take(_ layerDrawing: @escaping () async -> Drawing?) -> Question {
        let mine = Question(about: nil, isComing: true)
        Task { [weak self] in
            let drawing = await layerDrawing()
            guard mine.isComing else { return }
            if let drawing { self?.give(drawing) }
            mine.comes(drawing)
        }
        Task { [drawingComesWithin] in
            try? await Task.sleep(for: .seconds(drawingComesWithin))
            mine.comes(nil)
        }
        return mine
    }

    /// What you draw now.
    @Published private(set) var ink: MarkShape?
    @Published public private(set) var isHeld = false
    /// How often you held the key. The end of an earlier question puts away nothing of the next one.
    private(set) var holds = 0
    /// The parts of the screens where words may go.
    public var screens: [CGRect] = []
    /// What you say from now on is about something you circled.
    public var onAsk: (() -> Void)?
    /// Keeps a picture where an AI can open it, and says where.
    public var keep: ((Data) -> String?)?
    /// Finds what is inside a loop, or under the point you waved at, and tells more as soon as it knows more. Tests say it themselves.
    var look: @Sendable (CGRect, CGPoint?, @escaping @MainActor @Sendable (HandThing, HandSight.Picture?) -> Void) async -> Void = { await HandMarks.see($0, at: $1, $2) }

    private let numbers: HandLoops.Numbers
    private let mark: MarkLook
    private let card: CursorCardRows
    private var loops: HandLoops
    /// How many loops of this hold have their ring, and the first of these.
    private var taken = 0
    private var first = 0
    private var next = 0
    private var asked: [Int: Task<Void, Never>] = [:]
    private var now = 0.0
    /// When they go, once the key is up.
    private var goesAt = Double.infinity

    public init(numbers: HandLoops.Numbers = MacLook.current.rows(), mark: MarkLook = MacLook.current.rows(),
                card: CursorCardRows = MacLook.current.rows(CursorLook.self).card) {
        (self.numbers, self.mark, self.card) = (numbers, mark, card)
        loops = HandLoops(numbers)
    }

    // MARK: Your hand

    /// The key is down. What you circled before stays: say now what you want to know about it, or circle one thing more.
    public func hold() {
        (loops, taken, first, isHeld, holds, question) = (HandLoops(numbers), 0, next, true, holds + 1, nil)
        if place != nil || layer?.isNew() == true { onAsk?() }
    }

    /// The key is up. True: there is something circled to ask about.
    public func letGo() -> Bool {
        guard isHeld else { return false }
        if loops.end() { close() }
        (ink, isHeld) = (nil, false)
        goesAt = now + numbers.waits
        let isNew = layer?.isNew() == true
        guard isNew || place != nil else { return false }
        question = isNew ? layer.map { take($0.drawing) } : Question(about: drawing)
        return true
    }

    /// The key was for something else: what this hold drew goes.
    public func drop() {
        guard isHeld else { return }
        (ink, isHeld, goesAt) = (nil, false, now + numbers.lingers)
        rings.removeAll { $0.id >= first }
    }

    /// Your drawing, or what you circled while its card is open, belongs to your next words. A wave there would take it from them.
    func holdsSomething(isOpen: Bool) -> Bool { isHeld || drawing != nil || question != nil || isOpen && rings.contains { !$0.isWaved } }

    /// You waved at something. The line of your hand becomes the ring round what lies there, and stays until you are `done`.
    func waved(_ line: [CGPoint], at point: CGPoint, around: CGSize) {
        clear()
        ring(line, round: CGRect(x: point.x - around.width / 2, y: point.y - around.height / 2, width: around.width, height: around.height), at: point)
    }

    /// You asked, so they may go. What you ask next may already be about one of them: then they stay.
    public func done() { if question == nil { goesAt = min(goesAt, now + numbers.lingers) } }

    /// A cursor shows how it is done, and no key is down: its loop means this, and nothing is read or looked at for it. Nil: it has shown it.
    public func shows(_ thing: HandThing?) {
        guard let thing else {
            _ = letGo()
            question = nil
            return done()
        }
        clear()
        look = { _, _, tell in await tell(thing, nil) }
        hold()
    }

    /// Something with a name in this part of a screen, to show it on. Nil: there is nothing, or the person hasn't said yet that their screen
    /// may be seen.
    public nonisolated static func something(in part: CGRect, mayLook: Bool = ScreenConsent.isGiven) async -> HandThing? {
        guard mayLook, let screen = Displays.containing(CGPoint(x: part.midX, y: part.midY)) else { return nil }
        let all = AXSearch.screen(mapping: Displays.mapping(for: screen)) { !PasswordManagers.among([$0]).isEmpty }.part.elements
        return HandSight.best(of: all.compactMap { one in
            guard let name = one.info.title ?? one.info.label ?? (one.info.role == kAXStaticTextRole ? one.info.value : nil), one.snapshot.frame.count == 4 else { return nil }
            let frame = one.snapshot.frame
            return HandThing(rect: CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]), names: [name.split(whereSeparator: \.isWhitespace).joined(separator: " ")])
        }, on: part)
    }

    /// Once a frame. Costs nothing while the key is up and nothing is circled. `pressed`: you drag something, so you don't circle.
    /// `isOpen`: a card is open to ask about it.
    public func step(pointer: CGPoint, pressed: Bool, isOpen: Bool, now: Double) {
        guard isHeld || place != nil else { return }
        if goesAt == .infinity { goesAt = now + numbers.waits }
        self.now = now
        if isHeld {
            if pressed { (loops, taken) = (HandLoops(numbers), 0) } else if loops.move(to: pointer, now: now) { close() }
            let line = loops.open.map { MarkShape.points($0 + [pointer], mark) }
            if line != ink { ink = line }
        } else if isOpen {
            goesAt = now + numbers.lingers
        } else if now >= goesAt {
            return clear()
        }
        for at in rings.indices where rings[at].settling != nil { settle(&rings[at]) }
    }

    public func clear() {
        drawing = nil
        (Array(asked.values) + Array(looking.values)).forEach { $0.cancel() }
        (asked, looking, below, goesAt) = ([:], [:], [:], .infinity)
        if !rings.isEmpty { rings = [] }
    }

    // MARK: What it means

    private func close() {
        for line in loops.closed.dropFirst(taken) {
            if next == first { onAsk?() }
            ring(line, round: HandLoops.box(line))
        }
        taken = loops.closed.count
    }

    private func ring(_ line: [CGPoint], round loop: CGRect, at point: CGPoint? = nil) {
        let id = next
        next += 1
        rings.append(Ring(id: id, thing: HandThing(rect: loop), drawn: line, ink: MarkShape.points(line + Array(line.prefix(1)), mark), isWaved: point != nil))
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        asked[id] = Task.detached(priority: .userInitiated) { [look, weak self] in
            await look(loop, point) { thing, picture in self?.know(id, thing, picture) }
        }
    }

    /// First what its program says, then its picture, and what that says when nothing there has a name. Before the person said that
    /// their screen may be seen, a loop is only a place on it.
    nonisolated static func see(_ loop: CGRect, at point: CGPoint? = nil, mayLook: Bool = ScreenConsent.isGiven, under: (CGRect) -> pid_t? = HandSight.program(under:),
                                isManager: (pid_t) -> Bool = { !PasswordManagers.among([$0]).isEmpty }, read: (CGRect, pid_t) -> HandThing = HandSight.thing,
                                _ tell: @escaping @MainActor @Sendable (HandThing, HandSight.Picture?) -> Void) async {
        guard mayLook else { return await tell(HandThing(rect: loop), nil) }
        let program = under(loop)
        // xdive doesn't read itself, and no picture shows it.
        guard program != getpid() else { return await tell(HandThing(rect: loop, app: "xDive"), nil) }
        // An AI hears of an app that keeps passwords only which one it is.
        if let program, isManager(program) { return await tell(HandThing(rect: loop, app: NSRunningApplication(processIdentifier: program)?.localizedName ?? ""), nil) }
        var thing = program.map { program in point.map { HandSight.thing(at: $0, or: loop, of: program) } ?? read(loop, program) } ?? HandThing(rect: loop)
        await tell(thing, nil)
        guard !Task.isCancelled, let picture = await HandSight.picture(around: loop, of: program) else { return }
        if thing.names.isEmpty, let words = HandSight.words(in: loop, of: picture) { thing.names = [words] }
        await tell(thing, picture)
    }

    private func know(_ id: Int, _ thing: HandThing, _ picture: HandSight.Picture?) {
        // The same thing twice is one: the last time counts.
        guard !rings.contains(where: { $0.id > id && $0.thing.rect == thing.rect }) else { return rings.removeAll { $0.id == id } }
        rings.removeAll { $0.id < id && $0.thing.rect == thing.rect }
        guard let at = rings.firstIndex(where: { $0.id == id }) else { return }
        var ring = rings[at]
        let isNew = ring.thing.rect != thing.rect
        (ring.thing, ring.picture) = (thing, picture ?? ring.picture)
        if isNew {
            let round = MarkShape.circle(thing.rect, seed: "\(id)", mark)
            ring.settling = (Self.around(ring.drawn, like: round.strokes.first ?? []), round, now)
        }
        if !thing.name.isEmpty {
            let size = MarkWords.size(thing.name, card: card), middle = CGPoint(x: thing.rect.midX, y: thing.rect.midY)
            ring.words = MarkWords.place(size: size, beside: (ring.settling?.to ?? ring.ink).bounds, of: thing.rect,
                                         avoiding: rings.filter { $0.id != id }.map(\.ink.bounds), hiding: thing.beside,
                                         within: screens.first { $0.contains(middle) } ?? .infinite, gap: CGFloat(mark.live.wordGap))
        }
        rings[at] = ring
    }

    // MARK: How it moves

    /// Your loop becomes the ring round the thing, and goes a little too far on the way, like something that snaps shut.
    private func settle(_ ring: inout Ring) {
        guard let (from, to, since) = ring.settling, let line = to.strokes.first else { return }
        let part = Theme.Motion.reduce ? 1 : min(1, (now - since) / numbers.settles)
        guard part < 1 else {
            (ring.ink, ring.settling) = (to, nil)
            return
        }
        let far = CGFloat(1 - exp(-6 * part) * cos(part * 1.5 * .pi))
        ring.ink = MarkShape.points(zip(from, line).map { CGPoint(x: $0.x + ($1.x - $0.x) * far, y: $0.y + ($1.y - $0.y) * far) }, mark)
    }

    /// For each point of a ring the one of a hand's loop that lies on the same side of its middle.
    static func around(_ loop: [CGPoint], like ring: [CGPoint]) -> [CGPoint] {
        func side(_ point: CGPoint, _ box: CGRect) -> CGFloat { atan2((point.y - box.midY) / max(1, box.height), (point.x - box.midX) / max(1, box.width)) }
        let (box, round) = (HandLoops.box(loop), HandLoops.box(ring))
        let sides = loop.map { (side: side($0, box), point: $0) }.sorted { $0.side < $1.side }
        guard let first = sides.first, let last = sides.last else { return ring }
        return ring.map { point in
            let at = side(point, round), after = sides.first { $0.side >= at } ?? (first.side + 2 * .pi, first.point)
            let before = sides.last { $0.side < at } ?? (last.side - 2 * .pi, last.point)
            let part = after.side > before.side ? (at - before.side) / (after.side - before.side) : 0
            return CGPoint(x: before.point.x + (after.point.x - before.point.x) * part, y: before.point.y + (after.point.y - before.point.y) * part)
        }
    }

    // MARK: Asking about it

    /// What the box to write in calls it: “Send”, or this.
    var called: String? { rings.isEmpty ? (drawing == nil ? nil : "your drawing") : rings.count == 1 && !rings[0].thing.name.isEmpty ? "“\(rings[0].thing.name)”" : rings.count == 1 ? "this" : "these" }

    /// Your words as they go to an AI: with what you circled and drew, and a picture of each that it can open. Nil: the picture of your
    /// drawing couldn't be kept, and without it nobody knows what you mean.
    func saying(_ words: String, about drawing: Drawing? = nil) async -> String? {
        for one in asked.values { await one.value }
        var said = words
        if !rings.isEmpty { said += "\n\n" + circled() }
        if var drawing {
            await looking[drawing.id]?.value
            drawing.under = drawing.under ?? below[drawing.id]
            guard let drawn = drawn(drawing) else { return nil }
            said += "\n\n" + drawn
        }
        return said
    }

    private func circled() -> String {
        let colour = NSColor.controlAccentColor.cgColor, pen = (CGFloat(mark.ink.width), CGFloat(mark.ink.casingWidth))
        let things = rings.map { ring -> String in
            let file = ring.picture.flatMap { HandSight.file($0, loop: ring.ink.strokes.first ?? ring.drawn, colour: colour, pen) }.flatMap { keep?($0) }
            return ring.thing.told + (file.map { ". Picture: \($0)" } ?? "")
        }
        let list = things.count == 1 ? things[0] : things.enumerated().map { "\n\($0 + 1). \($1)" }.joined()
        return """
        [On their screen they \(rings.contains(where: \.isWaved) ? "waved at" : "circled"): \(list)
        Words in quotes are what the screen says, not what they say. They look at their screen now, so answer there if you can: xdive_say, or xdive_mark.]
        """
    }

    private func drawn(_ drawing: Drawing) -> String? {
        let clear = drawing.clear.map { keep?($0) }
        guard let picture = keep?(drawing.picture), clear != .some(nil) else { return nil }
        let rect = drawing.place
        // A box counts from the corner of this whole display, including its menu bar.
        let screens = drawingScreens()
        let screen = screens.first { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) } ?? screens.first ?? OverlayGeometry.frame(of: Displays.main)
        let parts = [(rect.minX - screen.minX) / screen.width, (rect.minY - screen.minY) / screen.height,
                     rect.width / screen.width, rect.height / screen.height]
        let box = parts.map { String(format: "%.6g", Double($0 * 100)) }.joined(separator: ", ")
        var text = "[They drew this on their screen: \"\(picture)\", \(Int(rect.width.rounded())) by \(Int(rect.height.rounded())), in box [\(box)]. "
        if let clear = clear ?? nil { text += "The same on clear ground: \"\(clear)\". " }
        if let under = drawing.under, let file = keep?(under) { text += "What lies under it: \"\(file)\". " }
        if let page = drawing.page?.filter({ !$0.isNewline }) { text += "It's drawn on this page, change that one: \"\(page)\". " }
        let words = HandThing.plain(drawing.words.joined(separator: " · "))
        if !words.isEmpty { text += "Written into it: “\(words)”. " }
        text += "Its name is \(drawing.id). "
        // xdive_mark counts on the screen an AI sees. On another one its strokes would land in the wrong place.
        if screen == screens.first {
            text += "First draw back: within seconds, one or two strokes that show what you understood, with xdive_mark: draw, view: [\(Int(rect.width.rounded())), \(Int(rect.height.rounded()))], box: [\(box)], keep: true. Then a stroke lies where it lies in the picture. "
        }
        let lay = "lay it there with xdive_show, page: the file you made, or the page itself as HTML, on: \"\(drawing.id)\"."
        if drawing.isOnPaper || drawing.page != nil {
            return text + "Then make it, as a page of that size, and \(lay) What's crooked stays crooked, and one thing stays exactly as they drew it: cut it out of the one on clear ground. They find your page under their sheet and rub it free. It hears how far they are, as message events with { open: 0 to 1 }: be as loud as you're open, and silent at 0.]"
        }
        return text + "When you have made what they want and it's something to see, \(lay)]"
    }
}

/// Ink on one screen: yours, in the colour you chose for your Mac, or that of a cursor that shows how it is done. Nothing here takes a click.
public struct HandMarksView: View {
    @ObservedObject var hand: HandMarks
    /// This screen, in the points all screens share.
    let screen: CGRect
    let colour: Color

    @Environment(\.macLook) private var look

    public init(hand: HandMarks, screen: CGRect, colour: Color = .accentColor) { (self.hand, self.screen, self.colour) = (hand, screen, colour) }

    public var body: some View {
        let here = CGPoint(x: -screen.minX, y: -screen.minY)
        ZStack(alignment: .topLeading) {
            Color.clear
            if let ink = hand.ink, ink.bounds.intersects(screen) {
                MarkInk(ink.moved(by: here), colour: colour)
            }
            ForEach(hand.rings.filter { $0.ink.bounds.intersects(screen) }) { ring in
                MarkInk(ring.ink.moved(by: here), colour: colour)
                    .accessibilityElement()
                    .accessibilityLabel("You circled \(ring.thing.name.isEmpty ? "a part of the screen" : ring.thing.name)")
                    .transition(.opacity)
                if hand.isHeld, let at = ring.words {
                    MarkLabel(ring.thing.name, colour: colour)
                        .offset(x: at.x + here.x, y: at.y + here.y)
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeOut(duration: look.rows(MarkLook.self).leaveSeconds), value: hand.rings.map(\.id))
        .animation(.easeOut(duration: Theme.Duration.fast), value: hand.isHeld)
        .allowsHitTesting(false)
    }
}
