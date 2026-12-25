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
    struct Seconds: Codable, Sendable { var starts, looks, reads, stays, asks, tries, comes: Double }
    struct Voice: Codable, Sendable, Equatable, Identifiable { var id, name: String }
    /// The light of a step on the stage. What it leaves out stays as the film left it.
    struct Light: Codable, Sendable, Equatable {
        var dark, beam, pool, wide: Double?
        var on: Show.Spot?
        /// Where the mark is, and how big. Small, it is the lamp.
        var mark: Show.Spot?
        var size: Double?
    }
    struct Call: Codable, Sendable {
        /// The AI apps it can start by itself, best first.
        var apps: [String]
        var words: String
    }

    var colour: LookColour
    /// Said while the voice your AIs speak with is still to come.
    var voice: String
    var cards: [String: Words]
    var place: Place
    var seconds: Seconds
    /// By beat. A beat without a light is not on the stage: it is said beside what it is about.
    var lights: [String: Light]
    var tints: [String: String]
    var call: Call
    var voices: [Voice]
    /// What a voice says so that you hear it.
    var sample: String
}

/// An AI app on this computer that xdive can join.
struct AIApp: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// Whose logo it has when it has none of its own.
    let maker: String?
    /// It has xdive already.
    var isIn = false

    init(_ app: HarnessDefinition, isIn: Bool = false) { (id, name, maker, self.isIn) = (app.id, app.name, app.provider, isIn) }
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
    /// The person's first name, if there is one. Setting it is what their AIs call them from now on.
    var person: String { get set }
    /// What is sent and to whom, word for word: the text of the card `eyes`.
    var sent: String { get }
    /// The AI apps it found here.
    func apps() -> [AIApp]
    /// Nil: it is in. Else why not.
    func join(_ app: AIApp) async -> String?
    /// Those of `ids` it can start by itself, in that order.
    func callable(_ ids: [String]) -> [AIApp]
    /// Starts an AI, which comes by itself. It ends when the AI has said what it was asked to. Nil: it did. Else why not.
    func call(_ app: AIApp, _ words: String) async -> String?
    var somebody: AIHere? { get }
    /// Whoever is here comes to this place.
    func lead(to place: CGPoint)
    /// The AI apps where a line can be pasted that calls one here. `knowMe`: they can do that right away. Else they have to be
    /// opened anew first.
    var chats: (apps: [String], knowMe: Bool) { get }
    /// That line, ready to be pasted.
    func copyTheCall()
    /// The voice your AIs speak with: how many bytes of it are still to come, and here it comes.
    var voiceToCome: Int { get }
    func bringTheVoice()
    /// Whoever is here says something in this voice, and has it from now on.
    func say(_ words: String, in voice: String) async
    func keep(voice: String)
    /// You write to somebody now.
    var isWriting: Bool { get }
    /// The person agrees to what is sent.
    func agree()
    /// macOS asks, or shows its switch.
    func ask(for beat: FirstMinute.Beat)
    /// The switch, or the window it is in, while macOS shows it.
    var macSwitch: CGRect? { get }
    /// Everything macOS has put on the screen since it was asked.
    var macWindows: [CGRect] { get }
    /// What macOS put there goes away again.
    func tidy()
    /// The microphone, while they try it: how loud it is in each band. Nil: it closes.
    func listen(_ hears: (([Double]) -> Void)?)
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

/// The steps after the film. What is asked stands on the stage in big words, under what it is about. Beside a switch of macOS, and
/// when the lights are up again, xdive's own cursor says it: it flies out of the lamp or its icon and stands where something is to be
/// seen. What it says comes from what is true now, looked at again and again, so it never waits for a click that isn't needed any more.
@MainActor final class FirstMinuteGuide: ObservableObject {
    struct Card: Equatable {
        enum Shows: Equatable { case nothing, apps, app(String), hands, windows, wave, keys([String]), voices, name, login }
        var id: String
        var words: FirstMinuteLook.Words
        var shows = Shows.nothing
        /// In big words on the stage. Else at its cursor.
        var isOnStage = false
    }

    /// Nil while it flies, and while you do what it asked for.
    @Published private(set) var card: Card?
    /// Its cursor is to be seen.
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
    /// Your voice, while you try it.
    @Published private(set) var bands: [Double] = []
    /// The voice you picked, and the one that speaks now.
    @Published private(set) var voice: String?
    @Published private(set) var speaks: String?
    /// What your AIs call you. It counts when you press the button there.
    @Published var name = ""
    /// The switch on the last card. It counts when you press the button there.
    @Published var opensAtLogin = false

    /// Where it points, now and in the end.
    private(set) var glide: CursorGlideState
    var onMove: (() -> Void)?
    var onEnd: (() -> Void)?
    /// A step is done, or somebody is in: something to hear and see. `at`: where, if not where the light is.
    var onDone: ((FirstMinute.Beat, _ app: String?) -> Void)?
    /// From here on it is their desktop again.
    var onReady: (() -> Void)?

    /// The stage while it is there: where its lamp hangs, and its middle.
    var stage: (lamp: CGPoint, middle: CGPoint)? { didSet { if hasBegun, (stage == nil) != (oldValue == nil) { look(now: now) } } }

    let world: any FirstMinuteWorld
    let look: FirstMinuteLook
    private let cursor: CursorLook
    private(set) var minute: FirstMinute
    private var hasBegun = false
    /// You pressed the button of this beat: the words are copied, or macOS was asked.
    private var hasPressed = false
    private var wasInRoom = false, isFlying = false
    /// Whom you wrote to, and what stood at their cursor then: what comes after it is their answer.
    private var said: (to: String, before: String?)?
    private var trouble: String?
    /// The app that is being started, those that were tried, and since when it said it was done and yet nobody came.
    private var calling: AIApp?, called: Set<String> = [], cameNot: Double?
    /// Since when it only waits a moment before it goes on, and since when their answer is there.
    private var since: Double?, answered: Double?
    private var lastSeen: (who: AIHere, when: Double)?
    /// How long they have been heard while they try their voice. Nil: they don't.
    private var heard: Double?, lastHeard = 0.0
    /// They want to be shown round when the lights are up.
    private var wantsRound = false
    /// Where you put it.
    private var chosen: CGPoint?
    private var now = 0.0

    init(world: any FirstMinuteWorld, saved: String? = nil, look: FirstMinuteLook = MacLook.current.rows(), cursor: CursorLook = MacLook.current.rows()) {
        (self.world, self.look, self.cursor) = (world, look, cursor)
        wantsRound = [.circle, .room].contains(saved.flatMap(FirstMinute.Beat.init))
        var facts = world.facts
        facts.wantsRound = wantsRound
        minute = FirstMinute(saved: saved, facts)
        glide = CursorGlideState(initialPoint: .zero)
    }

    // MARK: What it does

    /// Out of the lamp, or out of its icon.
    func begin(now: Double = BuddyModel.now) {
        glide = CursorGlideState(initialPoint: stage?.lamp ?? world.icon.map { CGPoint(x: $0.midX, y: $0.midY) } ?? home)
        (apps, opensAtLogin, name) = (world.apps(), world.opensAtLogin, world.person)
        joined = Set(apps.filter(\.isIn).map(\.id))
        (self.now, hasBegun) = (now, true)
        starts()
        look(now: now)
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
        if before == .ears, hasPressed, heard == nil, facts.ears { tryVoice() }
        minute.look(self.facts)
        if minute.beat == before, isOver(before) { minute.goOn(from: before, self.facts) }
        wasInRoom = world.isInRoom
        if minute.beat != before { began(after: before) }
        if minute.beat == .hi, !world.isWriting, let stage { world.lead(to: stage.middle) }
        show()
    }

    private var facts: FirstMinute.Facts {
        var facts = world.facts
        // Somebody whose work just ended was here a moment ago, and what you do with them still counts.
        if said != nil || world.isWriting || lastSeen.map({ now - $0.when < look.seconds.stays }) ?? false { facts.somebodyIsHere = true }
        (facts.isTrying, facts.wantsRound) = (heard != nil, wantsRound)
        return facts
    }

    /// You did it, or it was said for long enough.
    private func isOver(_ beat: FirstMinute.Beat) -> Bool {
        switch beat {
        case .hi: said != nil && (hasWaited(look.seconds.asks) || answered.map { now - $0 >= look.seconds.reads } ?? false)
        case .ears: heard.map { $0 >= look.seconds.tries || hasWaited(look.seconds.asks) } ?? false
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
        began(after: beat)
        show()
    }

    /// Enough for now: the lights go up, and it only says where it is from now on.
    func leave() {
        guard let before = minute.beat, before != .bye else { return }
        while let beat = minute.beat, beat != .bye { minute.goOn(from: beat, facts) }
        began(after: before)
        show()
    }

    /// This one is said on the stage.
    func isLit(_ beat: FirstMinute.Beat?) -> Bool { beat.map { look.lights[$0.rawValue] != nil } ?? false }

    private func began(after before: FirstMinute.Beat) {
        if heard != nil { world.listen(nil) }
        if hasPressed, [.hands, .eyes, .ears].contains(before) { world.tidy() }
        (hasPressed, said, trouble, since, answered, heard, calling, cameNot, bands) = (false, nil, nil, nil, nil, nil, nil, nil, [])
        world.remember(minute.beat)
        if isLit(before), !isLit(minute.beat) { onReady?() }
        starts()
        if minute.beat == nil { end() }
    }

    /// What a step does without being asked.
    private func starts() {
        if minute.beat == .call { callTheNext() }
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
            if coming.isEmpty { done() } else { Task { await joinThem() } }
        case .call:
            if trouble != nil { return callTheNext() }
            world.copyTheCall()
            hasPressed = true
            show()
        case .hands, .eyes, .ears:
            if heard != nil { return done() }
            if beat == .eyes {
                // You agree to the words you read. If they changed just now, you read the new ones first.
                guard card?.words.text == world.sent else { return show() }
                world.agree()
            }
            hasPressed = true
            world.ask(for: beat)
            look(now: now)
        case .voice:
            if let voice { world.keep(voice: voice) }
            done()
        case .you:
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { world.person = name }
            done()
        case .ready:
            wantsRound = true
            done()
        case .bye:
            world.opensAtLogin = opensAtLogin
            done()
        default: done()
        }
    }

    /// It really happened.
    private func done() {
        if let beat = minute.beat { onDone?(beat, nil) }
        goOn()
    }

    // MARK: Your AIs

    /// One app more, or one less.
    func leave(_ app: AIApp) {
        if !isBusy, !joined.contains(app.id) { leftOut.formSymmetricDifference([app.id]) }
    }

    private var coming: [AIApp] { apps.filter { !leftOut.contains($0.id) && !joined.contains($0.id) } }

    private func joinThem() async {
        isBusy = true
        var trouble: String?
        for app in coming {
            if let why = await world.join(app) { trouble = why } else {
                joined.insert(app.id)
                onDone?(.hello, app.id)
                // One after another, so that you see each of them come in.
                try? await Task.sleep(for: .seconds(look.seconds.comes))
            }
        }
        isBusy = false
        self.trouble = trouble
        // What went wrong is said once. Pressed again, it tries those again.
        if trouble == nil { goOn() } else { show() }
    }

    /// Starts the best AI that wasn't tried yet. Tried all of them, it begins again.
    private func callTheNext() {
        let able = world.callable(look.call.apps).filter { !leftOut.contains($0.id) }
        guard let app = able.first(where: { !called.contains($0.id) }) ?? able.first else { return show() }
        called = called.contains(app.id) ? [app.id] : called.union([app.id])
        (calling, trouble, cameNot) = (app, nil, nil)
        show()
        Task { [weak self] in
            guard let words = self?.filled(look.call.words) else { return }
            let why = await self?.world.call(app, words)
            guard let self, minute.beat == .call, calling == app else { return }
            if let why { return couldNot(why) }
            cameNot = now
            show()
        }
    }

    /// The one that was started doesn't come.
    func couldNot(_ why: String) {
        trouble = why
        show()
    }

    private var next: AIApp? { world.callable(look.call.apps).first { !leftOut.contains($0.id) && !called.contains($0.id) } }

    /// A message of yours went out to them.
    func said(to name: String) {
        guard minute.beat == .hi else { return }
        said = (name, world.somebody?.says)
        play("cheer")
        onDone?(.hi, nil)
        look(now: now)
    }

    /// Whoever is here, for the light.
    var somebody: CGRect? { [.call, .hi, .voice].contains(minute.beat) ? world.somebody?.at : nil }

    /// You asked for it from somewhere else: here it is.
    func wave() { play("wave") }

    // MARK: Your voice, their voice

    private func tryVoice() {
        (heard, lastHeard) = (0, now)
        onDone?(.ears, nil)
        world.listen { [weak self] in self?.hear($0) }
    }

    private func hear(_ bands: [Double]) {
        guard let heard else { return }
        let at = BuddyModel.now, passed = min(max(at - lastHeard, 0), 0.2)
        (self.bands, lastHeard) = (bands, at)
        if (bands.max() ?? 0) > 0.3 { self.heard = heard + passed }
    }

    /// Lets you hear a voice, and picks it.
    func hear(voice id: String) {
        voice = id
        speaks = id
        Task { [weak self] in
            guard let words = self?.filled(look.sample) else { return }
            await self?.world.say(words, in: id)
            if let self, speaks == id { speaks = nil }
        }
    }

    // MARK: What it says, and where

    private func show() {
        guard let beat = minute.beat else { return }
        let isAsking = !macWindows.isEmpty
        let id: String? = switch beat {
        case .hello: apps.isEmpty ? "hello-none" : coming.isEmpty && !isBusy ? "hello-ready" : "hello"
        case .call: call
        case .hi: said != nil ? "hi-done" : world.isWriting ? nil : "hi"
        case .ears where heard != nil: "ears-done"
        case .hands, .eyes, .ears: macSwitch != nil ? "\(beat.rawValue)-on" : isAsking ? nil : beat.rawValue
        case .circle: world.isWriting ? nil : world.hasCircled ? "circle-done" : "circle"
        case .room: world.isInRoom ? nil : "room"
        case .voice, .you, .ready, .bye: beat.rawValue
        }
        let isOnStage = stage != nil && isLit(beat) && !isAsking
        // What is said without the stage waits until it is day.
        let isDawn = stage != nil && !isLit(beat)
        stand(at: isOnStage ? (home, false) : spot(beat))
        let next = isDawn ? nil : id.flatMap { id in look.cards[id].map { Card(id: id, words: filled($0), shows: shows(beat), isOnStage: isOnStage) } }
        // It says nothing while it flies: first there, then the words. On the stage nobody has to fly anywhere.
        let arrives = isFlying && !isOnStage ? nil : next
        if card != arrives { card = arrives }
        let isSeen = !isOnStage && !isDawn && (stage == nil || arrives != nil || isFlying)
        if isHere != isSeen { isHere = isSeen }
    }

    private var call: String {
        guard calling != nil else { return hasPressed ? "call-on" : world.chats.knowMe ? "call" : "call-anew" }
        // It said it was done, and nobody is to be seen: that is a trouble, too.
        if trouble != nil || cameNot.map({ now - $0 >= look.seconds.stays }) ?? false {
            trouble = trouble ?? look.cards["call-quiet"]?.text ?? ""
            return next == nil ? "call-failed" : "call-next"
        }
        return "call-comes"
    }

    /// The switch of macOS counts only after you asked for it here: its window may still be open from something else.
    private var macSwitch: CGRect? { hasPressed ? world.macSwitch : nil }
    /// What macOS shows now because you asked for it here. The light opens around it.
    var macWindows: [CGRect] { hasPressed && [.hands, .eyes, .ears].contains(minute.beat) && heard == nil ? world.macWindows : [] }

    private func shows(_ beat: FirstMinute.Beat) -> Card.Shows {
        switch beat {
        case .hello where !apps.isEmpty: .apps
        case .call: calling.map { .app($0.id) } ?? .nothing
        case .hands where macSwitch == nil: .hands
        case .eyes where macSwitch == nil: .windows
        case .ears where heard != nil: .wave
        case .ears where macSwitch == nil: .keys(world.keysToTalk)
        case .voice: .voices
        case .you: .name
        case .circle where !world.hasCircled: .keys(world.keysToTalk)
        case .room: .keys(world.keysToTheRoom)
        case .bye: .login
        default: .nothing
        }
    }

    private func filled(_ words: FirstMinuteLook.Words) -> FirstMinuteLook.Words {
        .init(title: filled(words.title) ?? "", text: (trouble != nil && minute.beat == .hello ? trouble : words.text).flatMap(filled), note: words.note.flatMap(filled),
              press: words.press.flatMap(filled), later: words.later)
    }

    private func filled(_ text: String) -> String? {
        let who = lastSeen?.who, apps = Self.either(world.chats.apps), bytes = Int64(world.voiceToCome), person = name.isEmpty ? world.person : name
        let voice = look.voice.replacingOccurrences(of: "{size}", with: bytes.formatted(.byteCount(style: .file)))
        let means: [String: String] = [
            "{person}": person.isEmpty ? "there" : person,
            "{, person}": person.isEmpty ? "" : ", " + person,
            "{who}": said?.to ?? who?.name ?? "",
            "{who or your AIs}": who?.name ?? "your AIs",
            "{what}": who?.app.map { "your " + $0 } ?? "one of your AIs",
            "{app}": calling?.name ?? "",
            "{next}": next?.name ?? "",
            "{trouble}": trouble ?? "",
            "{them}": coming.count == 1 ? "it" : "them",
            "{chat}": apps.isEmpty ? "a chat with your AI" : "a chat in " + apps,
            "{apps}": apps,
            "{say}": world.facts.ears ? "say" : "write",
            "{sent}": world.sent,
            "{voice}": bytes == 0 ? "" : voice,
        ]
        let text = means.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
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
        if let stage { return stage.lamp }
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
        if card?.isOnStage == false { card = nil }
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
