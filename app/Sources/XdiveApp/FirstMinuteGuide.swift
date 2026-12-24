import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

struct FirstMinuteLook: LookRows {
    static var key: String { "first-minute" }
    struct Words: Codable, Sendable, Equatable {
        var title: String
        var text, note, press, later: String?
    }
    struct Place: Codable, Sendable { var x, y, beside, edge: Double }
    struct Seconds: Codable, Sendable { var starts, looks, reads, stays, asks: Double }

    var colour: LookColour
    /// Said while the voice your AIs speak with is still to come.
    var voice: String
    var cards: [String: Words]
    var place: Place
    var seconds: Seconds
}

/// An AI app on this computer that xdive can join.
struct AIApp: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// Whose logo it has when it has none of its own.
    let maker: String?

    init(_ app: HarnessDefinition) { (id, name, maker) = (app.id, app.name, app.provider) }
}

/// An AI that is at work here, and its cursor.
struct AIHere: Equatable {
    var name: String
    /// The app it is in: "Claude Code".
    var app: String?
    /// What it says now, beside its cursor.
    var says: String?
    /// What its cursor covers.
    var at: CGRect
}

/// What the first minute sees and does here. The app gives the real one, tests a made-up one. Places are in the points all screens share.
@MainActor protocol FirstMinuteWorld: AnyObject {
    var facts: FirstMinute.Facts { get }
    /// The person's first name, if there is one.
    var person: String { get }
    /// What is sent and to whom, word for word: the text of the card `eyes`.
    var sent: String { get }
    /// The AI apps it hasn't joined yet.
    func apps() -> [AIApp]
    /// Nil: it is in. Else why not.
    func join(_ app: AIApp) async -> String?
    var somebody: AIHere? { get }
    /// The AI apps where a line can be pasted that calls one here. `knowMe`: they can do that right away. Else they have to be
    /// opened anew first.
    var chats: (apps: [String], knowMe: Bool) { get }
    /// That line, ready to be pasted.
    func copyTheCall()
    /// The voice your AIs speak with: how many bytes of it are still to come, and here it comes.
    var voiceToCome: Int { get }
    func bringTheVoice()
    /// You write to somebody now.
    var isWriting: Bool { get }
    /// The person agrees to what is sent.
    func agree()
    /// macOS asks, or shows its switch.
    func ask(for beat: FirstMinute.Beat)
    /// The switch, or the window it is in, while macOS shows it.
    var macSwitch: CGRect? { get }
    var hasCircled: Bool { get }
    var isInRoom: Bool { get }
    var keysToTalk: [String] { get }
    var keysToTheRoom: [String] { get }
    /// What the switch on the last card says, and what you left it at.
    var opensAtLogin: Bool { get set }
    /// Its icon in the menu bar, the popover while it is open, and what may be covered of each screen.
    var icon: CGRect? { get }
    var popover: CGRect? { get }
    var screens: [CGRect] { get }
    /// Where it stopped. Nil: it is over.
    func remember(_ beat: FirstMinute.Beat?)
}

/// xdive shows you round: its own cursor comes out of its icon, stands where something is to be seen, and says one thing at a time.
/// What it says comes from what is true now, looked at again and again, so it never waits for a click that isn't needed any more.
@MainActor final class FirstMinuteGuide: ObservableObject {
    struct Card: Equatable {
        enum Shows: Equatable { case nothing, apps, keys([String]), login }
        var id: String
        var words: FirstMinuteLook.Words
        var shows = Shows.nothing
    }

    /// Nil while it flies, and while you do what it asked for.
    @Published private(set) var card: Card?
    @Published private(set) var isHere = false
    /// Its card hangs to the left of it.
    @Published private(set) var onLeft = false
    @Published private(set) var plays: MotionCall?
    @Published private(set) var apps: [AIApp] = []
    @Published private(set) var leftOut: Set<String> = []
    @Published private(set) var joined: Set<String> = []
    @Published private(set) var isBusy = false
    /// The keys that are down, while it shows you some.
    @Published private(set) var held: Set<String> = []
    /// The switch on the last card. It counts when you press the button there.
    @Published var opensAtLogin = false

    /// Where it points, now and in the end.
    private(set) var glide: CursorGlideState
    var onMove: (() -> Void)?
    var onEnd: (() -> Void)?

    let world: any FirstMinuteWorld
    let look: FirstMinuteLook
    private let cursor: CursorLook
    private(set) var minute: FirstMinute
    /// You pressed the button of this beat: the words are copied, or macOS was asked.
    private var hasPressed = false
    private var wasInRoom = false, isFlying = false
    /// Whom you wrote to, and what stood at their cursor then: what comes after it is their answer.
    private var said: (to: String, before: String?)?
    private var trouble: String?
    /// Since when it only waits a moment before it goes on, and since when their answer is there.
    private var since: Double?, answered: Double?
    private var lastSeen: (who: AIHere, when: Double)?
    /// Where you put it.
    private var chosen: CGPoint?
    private var now = 0.0

    init(world: any FirstMinuteWorld, saved: String? = nil, look: FirstMinuteLook = MacLook.current.rows(), cursor: CursorLook = MacLook.current.rows()) {
        (self.world, self.look, self.cursor) = (world, look, cursor)
        minute = FirstMinute(saved: saved, world.facts)
        glide = CursorGlideState(initialPoint: .zero)
    }

    // MARK: What it does

    /// Out of its icon.
    func begin(now: Double = BuddyModel.now) {
        glide = CursorGlideState(initialPoint: world.icon.map { CGPoint(x: $0.midX, y: $0.midY) } ?? home)
        (apps, opensAtLogin) = (world.apps(), world.opensAtLogin)
        look(now: now)
        isHere = true
    }

    /// Whatever changed here since the last time. Nothing it says depends on more than this.
    func look(now: Double = BuddyModel.now) {
        self.now = now
        guard let before = minute.beat else { return }
        if let somebody = world.somebody {
            lastSeen = (somebody, now)
            if let said, let says = somebody.says, says != said.before { answered = answered ?? now }
        }
        let facts = self.facts
        minute.look(facts)
        if minute.beat == before, isOver(before) { minute.goOn(from: before, facts) }
        wasInRoom = world.isInRoom
        if minute.beat != before { began() }
        show()
    }

    private var facts: FirstMinute.Facts {
        var facts = world.facts
        // Somebody whose work just ended was here a moment ago, and what you do with them still counts.
        if said != nil || world.isWriting || lastSeen.map({ now - $0.when < look.seconds.stays }) ?? false { facts.somebodyIsHere = true }
        return facts
    }

    /// You did it, or it was said for long enough.
    private func isOver(_ beat: FirstMinute.Beat) -> Bool {
        switch beat {
        case .hi: said != nil && (hasWaited(look.seconds.asks) || answered.map { now - $0 >= look.seconds.reads } ?? false)
        case .circle: world.hasCircled ? hasWaited(look.seconds.asks) : since != nil
        case .room: wasInRoom && !world.isInRoom
        case .bye: hasWaited(look.seconds.asks)
        default: false
        }
    }

    private func hasWaited(_ seconds: Double) -> Bool {
        let start = since ?? now
        since = start
        return now - start >= seconds
    }

    /// This is done, or it waits for later.
    func goOn() {
        guard let beat = minute.beat else { return }
        minute.goOn(from: beat, facts)
        began()
        show()
    }

    private func began() {
        (hasPressed, said, trouble, since, answered) = (false, nil, nil, nil, nil)
        world.remember(minute.beat)
        if minute.beat == nil { end() }
    }

    private func end() {
        // Back into its icon, where you find it from now on.
        fly(to: world.icon.map { CGPoint(x: $0.midX, y: $0.midY) } ?? home)
        onMove?()
    }

    /// The one button.
    func press() {
        guard let beat = minute.beat, !isBusy else { return }
        switch beat {
        case .hello:
            world.bringTheVoice()
            if coming.isEmpty { goOn() } else { Task { await joinThem() } }
        case .call:
            world.copyTheCall()
            hasPressed = true
            show()
        case .hands, .eyes, .ears:
            if beat == .eyes {
                // You agree to the words you read. If they changed just now, you read the new ones first.
                guard card?.words.text == world.sent else { return show() }
                world.agree()
            }
            world.ask(for: beat)
            hasPressed = true
            look(now: now)
        case .bye:
            world.opensAtLogin = opensAtLogin
            goOn()
        default: goOn()
        }
    }

    /// A message of yours went out to them.
    func said(to name: String) {
        guard minute.beat == .hi else { return }
        said = (name, world.somebody?.says)
        play("cheer")
        look(now: now)
    }

    /// You asked for it from somewhere else: here it is.
    func wave() { play("wave") }

    /// One app more, or one less.
    func leave(_ app: AIApp) {
        if !isBusy { leftOut.formSymmetricDifference([app.id]) }
    }

    private var coming: [AIApp] { apps.filter { !leftOut.contains($0.id) && !joined.contains($0.id) } }

    private func joinThem() async {
        isBusy = true
        var trouble: String?
        for app in coming {
            if let why = await world.join(app) { trouble = why } else { joined.insert(app.id) }
        }
        isBusy = false
        if trouble == nil { play("jump") }
        self.trouble = trouble
        // What went wrong is said once. Pressed again, it tries those again.
        if trouble == nil { goOn() } else { show() }
    }

    // MARK: What it says, and where

    private func show() {
        guard let beat = minute.beat else { return }
        let id: String? = switch beat {
        case .hello: apps.isEmpty ? "hello-ready" : "hello"
        case .call: hasPressed ? "call-on" : world.chats.knowMe ? "call" : "call-anew"
        case .hi: said != nil ? "hi-done" : world.isWriting ? nil : "hi"
        case .hands, .eyes, .ears: macSwitch == nil ? beat.rawValue : "\(beat.rawValue)-on"
        case .circle: world.isWriting ? nil : world.hasCircled ? "circle-done" : "circle"
        case .room: world.isInRoom ? nil : "room"
        case .bye: "bye"
        }
        stand(at: spot(beat))
        let next = id.flatMap { id in look.cards[id].map { Card(id: id, words: filled($0), shows: shows(beat)) } }
        // It says nothing while it flies: first there, then the words.
        let arrives = isFlying ? nil : next
        if card != arrives { card = arrives }
    }

    /// The switch of macOS counts only after you asked for it here: its window may still be open from something else.
    private var macSwitch: CGRect? { hasPressed ? world.macSwitch : nil }

    private func shows(_ beat: FirstMinute.Beat) -> Card.Shows {
        switch beat {
        case .hello where !apps.isEmpty: .apps
        case .ears where macSwitch == nil: .keys(world.keysToTalk)
        case .circle where !world.hasCircled: .keys(world.keysToTalk)
        case .room: .keys(world.keysToTheRoom)
        case .bye: .login
        default: .nothing
        }
    }

    private func filled(_ words: FirstMinuteLook.Words) -> FirstMinuteLook.Words {
        let who = lastSeen?.who, apps = Self.either(world.chats.apps), bytes = Int64(world.voiceToCome)
        let voice = look.voice.replacingOccurrences(of: "{size}", with: bytes.formatted(.byteCount(style: .file)))
        let means: [String: String] = [
            "{person}": world.person.isEmpty ? "there" : world.person,
            "{who}": said?.to ?? who?.name ?? "",
            "{what}": who?.app.map { "your " + $0 } ?? "one of your AIs",
            "{chat}": apps.isEmpty ? "a chat with your AI" : "a chat in " + apps,
            "{apps}": apps,
            "{say}": world.facts.ears ? "say" : "write",
            "{sent}": world.sent,
            "{voice}": bytes == 0 ? "" : voice,
        ]
        func fill(_ text: String) -> String? {
            let text = means.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }.trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }
        return .init(title: fill(words.title) ?? "", text: (trouble ?? words.text).flatMap(fill), note: words.note.flatMap(fill), press: words.press, later: words.later)
    }

    /// "Claude Code, Codex or Cursor". More than three would be a list to read.
    static func either(_ names: [String]) -> String {
        let names = names.prefix(3)
        return names.count < 2 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " or " + names[names.endIndex - 1]
    }

    /// Where it stands: beside what it means, else where it lives.
    private func spot(_ beat: FirstMinute.Beat) -> (tip: CGPoint, onLeft: Bool) {
        let thing = beat == .hi ? lastSeen?.who.at : [.hands, .eyes, .ears].contains(beat) ? macSwitch : nil
        guard let thing else { return (home, false) }
        let screen = screen(of: thing), place = look.place, wide = cursor.card(of: CGSize(width: cursor.ask.width, height: 0), onLeft: false).maxX + place.edge
        // On its right the arrow points at it, and so it does from below. Without room for either it stands on its left.
        let onRight = thing.maxX + place.beside + wide <= screen.maxX, below = thing.maxY + place.beside + Self.tallest <= screen.maxY
        let y = min(max(onRight || !below ? thing.midY : thing.maxY + place.beside, screen.minY + place.edge), screen.maxY - Self.tallest)
        if onRight { return (CGPoint(x: thing.maxX + place.beside, y: y), false) }
        let x = below ? thing.midX : thing.minX - place.beside - cursor.arrow.width
        return (CGPoint(x: min(max(x, screen.minX + wide), screen.maxX - cursor.arrow.width - place.edge), y: y), true)
    }

    private var home: CGPoint {
        if let chosen { return chosen }
        let screen = world.icon.map(screen) ?? world.screens.first ?? .zero, place = look.place
        let icon = world.icon ?? CGRect(x: screen.maxX - 200, y: screen.minY, width: 0, height: 0)
        let wide = cursor.card(of: CGSize(width: cursor.ask.width, height: 0), onLeft: false).maxX + place.edge
        var tip = CGPoint(x: min(icon.midX + place.x, screen.maxX - wide), y: icon.midY + place.y)
        // Your popover comes first: it makes room for it.
        if let popover = world.popover, popover.intersects(CGRect(x: tip.x, y: tip.y, width: wide, height: Self.tallest)) { tip.x = popover.minX - wide }
        return CGPoint(x: max(tip.x, screen.minX + place.edge), y: tip.y)
    }

    private func screen(of thing: CGRect) -> CGRect {
        world.screens.first { $0.contains(CGPoint(x: thing.midX, y: thing.midY)) } ?? world.screens.first ?? .zero
    }

    /// The room its tallest card needs under its arrow.
    private static let tallest = 260.0

    /// What it stands beside may move a little (a window you drag, a card that opens): then it goes along and keeps talking.
    private static let goesAlong = 140.0

    private func stand(at spot: (tip: CGPoint, onLeft: Bool)) {
        let far = hypot(spot.tip.x - glide.target.x, spot.tip.y - glide.target.y)
        guard far > 1 || spot.onLeft != onLeft else { return }
        if far <= Self.goesAlong, spot.onLeft == onLeft, isHere {
            glide.follow(to: spot.tip, behind: cursor.motion.follow.window)
        } else {
            fly(to: spot.tip)
            onLeft = spot.onLeft
        }
        onMove?()
    }

    private func fly(to tip: CGPoint) {
        if card != nil { card = nil }
        glide.glide(to: tip, at: now)
        isFlying = glide.isMoving
    }

    /// Once a frame while it flies. False: it is there.
    func fly(by seconds: Double, now: Double = BuddyModel.now) -> Bool {
        self.now = now
        glide.advance(dt: seconds, now: now)
        guard !glide.isMoving else { return true }
        if minute.beat == nil {
            isHere = false
            onEnd?()
        } else if isFlying {
            isFlying = false
            play("bounce", much: 0.5)
            show()
        }
        return false
    }

    /// You carried it away: it lives there from now on.
    func moved(to tip: CGPoint) {
        glide = CursorGlideState(initialPoint: tip)
        chosen = tip
    }

    private func play(_ motion: String, much: Double = 1) {
        plays = MotionCall(motion, much: much, run: (plays?.run ?? 0) + 1)
    }

    /// Which keys are down, while it shows you some: they light up under your fingers.
    func keysAre(_ flags: NSEvent.ModifierFlags) {
        let down = Shortcut.modifierOnly(Set([(NSEvent.ModifierFlags.control, Shortcut.Modifier.control), (.option, .option), (.shift, .shift), (.command, .cmd)]
            .filter { flags.contains($0.0) }.map(\.1))).keyCaps
        if held != Set(down) { held = Set(down) }
    }
}
