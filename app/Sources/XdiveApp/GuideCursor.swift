import AppKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

struct GuideLook: LookRows {
    static var key: String { "guide" }
    var colour: LookColour
    var x, y, beside, edge: Double
}

/// What a guide says at its cursor.
struct GuideCard: Equatable {
    struct Choice: Equatable { var title: String, isOn: Bool }

    var id: String
    var title: String
    var text, note, press, later: String?
    /// Keys to hold, and those that are down now.
    var keys: [String] = [], held: Set<String> = []
    var choice: Choice?
    var isBusy = false

    /// The keycaps of the keys that are down.
    static func down(_ flags: NSEvent.ModifierFlags) -> Set<String> {
        Set(Shortcut.modifierOnly(Set([(NSEvent.ModifierFlags.control, Shortcut.Modifier.control), (.option, .option), (.shift, .shift), (.command, .cmd)]
            .filter { flags.contains($0.0) }.map(\.1))).keyCaps)
    }
}

/// Looks again and again at what is true now. Each look says in how many seconds the next one comes.
@MainActor final class Looks {
    private var task: Task<Void, Never>?

    func begin(_ look: @escaping @MainActor () -> Double) {
        end()
        task = Task { @MainActor in while !Task.isCancelled { try? await Task.sleep(for: .seconds(look())) } }
    }

    func end() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

/// A screen: all of it, and what of it may be covered. The menu bar belongs to it and may not be.
struct GuideScreen: Equatable { var all, free: CGRect }

/// Where things are here. Places are in the points all screens share.
@MainActor protocol GuideGround: AnyObject {
    /// xdive's icon in the menu bar, the popover while it is open, and the screens, the main one first.
    var icon: CGRect? { get }
    var popover: CGRect? { get }
    var screens: [GuideScreen] { get }
    /// Where the person's pointer is.
    var hand: CGPoint? { get }
}
extension GuideGround { var hand: CGPoint? { nil } }

/// xdive's own cursor when it shows somebody something: it flies out of a lamp or its icon, stands beside what it means, and says it.
/// The first minute and every tour speak through it.
@MainActor final class GuideCursor: ObservableObject {
    /// Nil while it flies, and while you do what it asked for.
    @Published private(set) var card: GuideCard?
    @Published private(set) var isHere = false
    /// Its card hangs to the left of it.
    @Published private(set) var onLeft = false
    @Published private(set) var plays: MotionCall?
    /// How often it has pressed something: each time a ring goes out from its tip.
    @Published private(set) var clicks = 0
    /// Where it points, now and in the end.
    private(set) var glide = CursorGlideState(initialPoint: .zero)
    private(set) var isFlying = false
    /// How big its card is drawn: its view says so.
    var cardSize = CGSize.zero
    /// Its card, for the light to fall on. Nil while it says nothing.
    var lit: LitThing? {
        guard card != nil, cardSize != .zero else { return nil }
        return LitThing(rows.card(of: cardSize, onLeft: onLeft).offsetBy(dx: glide.current.x, dy: glide.current.y), corner: rows.ask.cornerRadius)
    }

    var onMove: (() -> Void)?
    /// It stands where it flew to.
    var onArrive: (() -> Void)?
    /// The one button on its card, the quiet way out beside it, and the switch.
    var onPress: (() -> Void)?
    var onLater: (() -> Void)?
    var onChoose: ((Bool) -> Void)?

    let look: GuideLook
    private let rows: CursorLook
    private weak var ground: (any GuideGround)?
    /// Where the person put it.
    private var chosen: CGPoint?
    /// The line it draws, and since when.
    private var line: (points: [CGPoint], since: Double, seconds: Double)?
    var isDrawing: Bool { line != nil }
    private var now = 0.0

    init(on ground: any GuideGround, look: GuideLook = MacLook.current.rows(), rows: CursorLook = MacLook.current.rows()) {
        (self.ground, self.look, self.rows) = (ground, look, rows)
    }

    // MARK: What it says

    func say(_ card: GuideCard?) { if self.card != card { self.card = card } }
    func show(_ isSeen: Bool) { if isHere != isSeen { isHere = isSeen } }
    func click() { clicks += 1 }
    func play(_ motion: String, much: Double = 1) { plays = MotionCall(motion, much: much, run: (plays?.run ?? 0) + 1) }

    // MARK: Where it stands

    /// It comes out of here, else out of its icon.
    func begin(from place: CGPoint? = nil, now: Double) {
        self.now = now
        glide = CursorGlideState(initialPoint: place ?? iconPoint)
    }

    /// The middle of its icon, or where it lives when there is none to see.
    var iconPoint: CGPoint { ground?.icon.map { CGPoint(x: $0.midX, y: $0.midY) } ?? home }

    /// Where it stands when it means nothing in particular: under its icon, or where the person put it.
    var home: CGPoint {
        if let chosen { return chosen }
        let screen = ground?.icon.map(screen) ?? ground?.screens.first?.free ?? .zero
        let icon = ground?.icon ?? CGRect(x: screen.maxX - 200, y: screen.minY, width: 0, height: 0)
        var tip = CGPoint(x: min(icon.midX + look.x, screen.maxX - wide), y: icon.midY + look.y)
        // Your popover comes first: it makes room for it.
        if let popover = ground?.popover, popover.intersects(CGRect(x: tip.x, y: tip.y, width: wide, height: Self.tallest)) { tip.x = popover.minX - wide }
        return CGPoint(x: max(tip.x, screen.minX + look.edge), y: tip.y)
    }

    /// Beside this thing. On its right the arrow points at it, and so it does from below. Without room for either it stands on its left.
    func spot(beside thing: CGRect) -> (tip: CGPoint, onLeft: Bool) {
        let screen = screen(of: thing), onRight = thing.maxX + look.beside + wide <= screen.maxX, below = thing.maxY + look.beside + Self.tallest <= screen.maxY
        let y = min(max(onRight || !below ? thing.midY : thing.maxY + look.beside, screen.minY + look.edge), screen.maxY - Self.tallest)
        if onRight { return (CGPoint(x: thing.maxX + look.beside, y: y), false) }
        let x = below ? thing.midX : thing.minX - look.beside - rows.arrow.width
        return (CGPoint(x: min(max(x, screen.minX + wide), screen.maxX - rows.arrow.width - look.edge), y: y), true)
    }

    /// What may be covered of the screen this is on.
    func screen(of thing: CGRect) -> CGRect {
        let screens = ground?.screens ?? []
        return (screens.first { $0.all.contains(CGPoint(x: thing.midX, y: thing.midY)) } ?? screens.first)?.free ?? .zero
    }

    /// The room its card needs beside its arrow, and the tallest one under it.
    private var wide: CGFloat { rows.card(of: CGSize(width: rows.ask.width, height: 0), onLeft: false).maxX + look.edge }
    private static let tallest = 260.0

    /// What it stands beside may move a little (a window you drag, a card that opens): then it goes along and keeps talking.
    private static let goesAlong = 140.0

    /// The person's pointer is on its card: they are about to press something there, so it doesn't fly away under them.
    var isUnderTheHand: Bool { lit.map { lit in ground?.hand.map { lit.frame.insetBy(dx: -8, dy: -8).contains($0) } ?? false } ?? false }

    func stand(at spot: (tip: CGPoint, onLeft: Bool), now: Double) {
        self.now = now
        let far = hypot(spot.tip.x - glide.target.x, spot.tip.y - glide.target.y)
        guard far > 1 || spot.onLeft != onLeft else { return }
        if far <= Self.goesAlong, spot.onLeft == onLeft, isHere {
            glide.follow(to: spot.tip, behind: rows.motion.follow.window)
        } else {
            fly(to: spot.tip, now: now)
            onLeft = spot.onLeft
        }
        onMove?()
    }

    /// It says nothing while it flies: first there, then the words.
    func fly(to tip: CGPoint, now: Double) {
        self.now = now
        say(nil)
        glide.glide(to: tip, at: now)
        isFlying = glide.isMoving
    }

    /// Its tip goes along here, as a hand does. At the end of the line it is there. Under Reduce Motion that is at once.
    func draw(along points: [CGPoint], in seconds: Double, now: Double) {
        self.now = now
        say(nil)
        (line, isFlying) = ((points, now, Theme.Motion.reduce ? 0 : seconds), true)
        onMove?()
    }

    /// It leaves its line where it is.
    func stopDrawing() { if isDrawing { (line, isFlying) = (nil, false) } }

    /// Once a frame while it moves. False: it is there. It is there as well when what it flew to still moves a little, and it goes along.
    func fly(by seconds: Double, now: Double = BuddyModel.now) -> Bool {
        self.now = now
        if let line {
            let part = line.seconds > 0 ? min(max((now - line.since) / line.seconds, 0), 1) : 1
            // It begins and ends a little slower than it goes in the middle.
            let at = part * part * (3 - 2 * part) * Double(line.points.count - 1), one = min(Int(at), line.points.count - 2), rest = at - Double(one)
            let (from, to) = (line.points[one], line.points[one + 1])
            glide = CursorGlideState(initialPoint: CGPoint(x: from.x + (to.x - from.x) * rest, y: from.y + (to.y - from.y) * rest))
            guard part >= 1 else { return true }
            (self.line, isFlying) = (nil, false)
            onArrive?()
            return isFlying || glide.isMoving
        }
        glide.advance(dt: seconds, now: now)
        guard !glide.isFlying, isFlying || !glide.isMoving else { return true }
        let flew = isFlying
        isFlying = false
        if flew { play("bounce", much: 0.5) }
        onArrive?()
        // Being there can be what sends it on.
        return glide.isMoving
    }

    /// The person carried it away: it lives there from now on.
    func moved(to tip: CGPoint) {
        glide = CursorGlideState(initialPoint: tip)
        chosen = tip
    }
}

// MARK: - What is to be seen

/// The cursor and its card, in the small window that flies with it.
struct GuideView: View {
    @ObservedObject var guide: GuideCursor

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The window, and where in it the arrow points: near the side its card doesn't hang to.
    static let size = CGSize(width: 400, height: 400)
    static func tip(onLeft: Bool) -> CGPoint { CGPoint(x: onLeft ? size.width - 48 : 32, y: 32) }

    var body: some View {
        let rows = look.rows(CursorLook.self), tip = Self.tip(onLeft: guide.onLeft), near = rows.card(of: CGSize(width: rows.ask.width, height: 0), onLeft: guide.onLeft).origin
        ZStack(alignment: .topLeading) {
            Color.clear
            if let card = guide.card {
                ask(card)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { guide.cardSize = $0 }
                    .offset(x: tip.x + near.x, y: tip.y + near.y)
                    .transition(.scale(scale: reduceMotion ? 1 : rows.motion.appearScale, anchor: UnitPoint(x: tip.x / Self.size.width, y: tip.y / Self.size.height)).combined(with: .opacity))
            }
            CursorPointer(colour: look.colour(guide.look.colour, scheme: .light), plays: guide.plays, clicks: guide.clicks)
                .scaleEffect(guide.isHere || reduceMotion ? 1 : rows.motion.appearScale, anchor: .topLeading)
                .opacity(guide.isHere ? 1 : 0)
                .offset(x: tip.x - rows.pointer.tip.x, y: tip.y - rows.pointer.tip.y)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .animation(rows.motion.open.animation(reduceMotion: reduceMotion), value: guide.card)
        .animation(rows.motion.appear.animation(reduceMotion: reduceMotion), value: guide.isHere)
        .onChange(of: guide.card?.id) {
            guard let card = guide.card else { return }
            AccessibilityNotification.Announcement([card.title, card.text].compactMap { $0 }.joined(separator: " ")).post()
        }
    }

    private func ask(_ card: GuideCard) -> some View {
        CursorAsk(title: card.title, text: card.text, note: card.note, press: card.press, later: card.later, isBusy: card.isBusy,
                  onPress: { guide.onPress?() }, onLater: { guide.onLater?() }) {
            if !card.keys.isEmpty {
                HStack(spacing: Theme.Space.s6) { ForEach(card.keys, id: \.self) { Keycap(text: $0, lit: card.held.contains($0), raised: true) } }
            }
            if let choice = card.choice {
                SettingsToggleRow(title: choice.title, isOn: choice.isOn) { guide.onChoose?($0) }
                    .padding(.horizontal, -CGFloat(look.rows(RowLook.self).horizontalPadding))  // its words start where the others do
            }
        }
        .id(card.id)
        .transition(.opacity)
    }
}

/// The small window that flies. It lies over other windows and under what macOS asks, and takes nobody's keyboard.
final class GuideWindow: KeyablePanel {
    private var guide: GuideCursor?
    private var frames: CADisplayLink?
    private var last = 0.0

    @MainActor convenience init(_ guide: GuideCursor) {
        self.init(contentRect: NSRect(origin: .zero, size: GuideView.size), floatingLevel: .floating, resizable: false)
        self.guide = guide
        (reDispatchesFirstClickWhenInactive, hasShadow, isReleasedWhenClosed, isMovableByWindowBackground) = (false, false, false, true)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        setAccessibilityLabel("xdive")
        setClickThroughContent(ScreenOpener.open("screen:xdive/first-minute") { GuideView(guide: guide) })
        NotificationCenter.default.addObserver(self, selector: #selector(hasMoved), name: NSWindow.didMoveNotification, object: self)
        guide.onMove = { [weak self] in self?.follow() }
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    /// What an AI clicks or types is never your answer.
    override func sendEvent(_ event: NSEvent) {
        if !InjectedInput.isOurs(event.cgEvent) { super.sendEvent(event) }
    }

    override func cancelOperation(_ sender: Any?) { guide?.onLater?() }

    @MainActor func begin() {
        place()
        orderFrontRegardless()
        follow()
    }

    /// You asked for it from somewhere else: here it is.
    @MainActor func wave() {
        orderFrontRegardless()
        guide?.play("wave")
    }

    @MainActor func end() {
        frames?.invalidate()
        frames = nil
        Task { @MainActor in  // it gets small and is gone
            try? await Task.sleep(for: .seconds(0.3))
            orderOut(nil)
        }
    }

    // MARK: Where it is

    enum Lies {
        case byDay, overTheDark, overThePens
        var level: NSWindow.Level {
            switch self {
            case .byDay: .floating
            case .overTheDark: NSWindow.Level(NSWindow.Level.screenSaver.rawValue - 1)
            case .overThePens: NSWindow.Level(NSWindow.Level.screenSaver.rawValue + 2)
            }
        }
    }

    /// Who has just opened xdive has Return and Escape here when it is day.
    @MainActor func lie(_ now: Lies) {
        guard level != now.level else { return }
        level = now.level
        if now == .byDay, NSApp.isActive, allowsBecomingKey { makeKeyAndOrderFront(nil) }
    }

    /// Back into its icon, where the person finds it from now on.
    @MainActor func goHome() {
        guard let guide else { return end() }
        guide.onArrive = { [weak self] in
            guide.show(false)
            self?.end()
        }
        guide.fly(to: guide.iconPoint, now: BuddyModel.now)
        follow()
    }

    @MainActor private func place() {
        guard let guide else { return }
        let tip = guide.glide.current, inside = GuideView.tip(onLeft: guide.onLeft)
        setFrameTopLeftPoint(NSPoint(x: tip.x - inside.x, y: Displays.main.heightPt - (tip.y - inside.y)))
    }

    @MainActor private func follow() {
        guard frames == nil, let view = contentView else { return }
        last = 0
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        frames = link
    }

    @MainActor @objc private func frame(_ link: CADisplayLink) {
        let goesOn = guide?.fly(by: last == 0 ? link.duration : min(0.05, link.timestamp - last)) ?? false
        last = link.timestamp
        place()
        if !goesOn {
            frames?.invalidate()
            frames = nil
        }
    }

    /// The person carried it somewhere else.
    @MainActor @objc private func hasMoved() {
        guard frames == nil, let guide, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        let inside = GuideView.tip(onLeft: guide.onLeft)
        guide.moved(to: CGPoint(x: frame.minX + inside.x, y: Displays.main.heightPt - frame.maxY + inside.y))
    }
}
