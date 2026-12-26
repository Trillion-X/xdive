import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

struct FirstMinuteLook: LookRows {
    static var key: String { "first-minute" }
    struct Words: Codable, Sendable, Equatable {
        var title: String
        var text, press, later: String?
    }
    struct Seconds: Codable, Sendable { var starts, looks, stays, opens, comes, all, flies, bye: Double }
    /// What stands on your card until you write on it: before your first words, and after they answered.
    struct Talk: Codable, Sendable { var first, back: String }
    /// What a sign says when it is touched.
    struct Sign: Codable, Sendable { var leave, take, wake, choose: String }
    /// An AI somebody can begin with who has none yet, and the page where its maker gives it to them.
    struct First: Codable, Sendable, Equatable { var id, name, page: String }
    /// `pace`: how quickly its wave goes. A deep voice is slow.
    struct Voice: Codable, Sendable, Equatable, Identifiable { var id, name: String, pace: Double }
    /// What an AI answers for you when you ask whether it may: whom, and what is said.
    struct Chat: Codable, Sendable, Equatable { var friend, picture, colour, asks, answer, glad: String }
    /// The light of a step on the stage. What it leaves out stays as the film left it.
    struct Light: Codable, Sendable, Equatable {
        var dark, beam, pool, wide: Double?
        var on: Show.Spot?
        /// Where the AI that is here stands.
        var ai: Stands?
    }
    struct Music: Codable, Sendable { var alone, voice: Double }
    struct Stands: Codable, Sendable, Equatable {
        var x, y: Double
        /// How many times as big as on your desktop.
        var size: Double
    }
    struct Call: Codable, Sendable {
        /// The AI apps it can start by itself, best first.
        var apps: [String]
        var words: String
    }

    var cards: [String: Words]
    var seconds: Seconds
    /// By beat. A beat without a light is not on the stage: it is said beside what it is about.
    var lights: [String: Light]
    var tints: [String: String]
    var sign: Sign
    var firsts: [First]
    var call: Call
    var talk: Talk
    var chat: Chat
    var voices: [Voice]
    /// What a voice says so that you hear it.
    var sample: String
    /// How loud it is under the steps.
    var music: Music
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
    init(_ first: FirstMinuteLook.First) { (id, name, maker) = (first.id, first.name, nil) }
}

/// An AI that is at work here, and its cursor.
struct AIHere: Equatable {
    var actorId, appId: String?
    var name: String
    /// The app it is in: "Claude Code".
    var app: String?
    /// What it says now, beside its cursor, and when it said that.
    var says: String?, saidAt: Double?
    /// What its cursor covers.
    var at: CGRect
    /// Its words have just come, and are heard now.
    var isSpeaking = false
    /// The colour of its cursor.
    var colour: String?

    /// It has said something since then, be it in the same words.
    func hasSpoken(since then: AIHere?) -> Bool { says != nil && (says, saidAt) != (then?.says, then?.saidAt) }
}

/// What an AI asks them: whether it may do something only they can allow. `exactly`: what would happen, word for word.
struct Asked: Equatable {
    var id, words: String
    var exactly: String?
    /// All of it can be read in big words. A longer one stands on the small card, where it scrolls.
    var fitsTheStage: Bool { words.count <= 100 && (exactly ?? "").count <= 160 && (exactly ?? "").filter(\.isNewline).count < 3 }
}

/// Which of your AIs' own cursors are to be seen on the stage.
enum OnStage: Equatable {
    case nobody
    /// Whoever is here. `at`: the middle of all that is to be seen of them. `size`: how many times as big as on your desktop.
    case them(at: CGPoint, size: CGFloat)
}

/// What the first minute sees and does here. The app gives the real one, tests a made-up one.
@MainActor protocol FirstMinuteWorld: GuideGround {
    var facts: FirstMinute.Facts { get }
    /// The person's first name, if there is one. Setting it is what their AIs call them from now on.
    var person: String { get set }
    /// What is sent and to whom, word for word: the text of the card `eyes`.
    var sent: String { get }
    /// The AI apps it found here.
    func apps() -> [AIApp]
    /// Nil: it is in. Else why not.
    func join(_ app: AIApp) async -> String?
    /// Its maker's page opens. As soon as an AI is on this computer, xdive says so and brings it over.
    func get(_ first: FirstMinuteLook.First)
    /// Those of `ids` it can start by itself, in that order.
    func callable(_ ids: [String]) -> [AIApp]
    /// Starts an AI, which comes by itself. It ends when the AI has said what it was asked to. Nil: it did. Else why not.
    func call(_ app: AIApp, _ words: String) async -> String?
    var somebody: AIHere? { get }
    /// Whoever is here stands there, and nobody else is on the stage. Nil: there is none, and everybody is where they live.
    func stand(_ who: OnStage?)
    /// The AI apps where a line can be pasted that calls one here. `knowMe`: they can do that right away. Else they have to be
    /// opened anew first.
    var chats: (apps: [AIApp], knowMe: Bool) { get }
    /// That line, ready to be pasted.
    func copyTheCall()
    /// The line that is copied then.
    var line: String { get }
    /// What an AI asks them now.
    var asks: Asked? { get }
    /// The stage asks it for the AI. Else it stands on the small card, as it does from tomorrow on.
    var asksOnStage: Bool { get set }
    func answer(_ yes: Bool, to question: String)
    /// Only the AI they wrote to may get their words.
    func write(_ words: String, to actorId: String) async -> Bool
    /// The voice your AIs speak with comes, if it isn't here yet.
    func bringTheVoice()
    /// Whoever is here says something in this voice, and has it from now on.
    func say(_ words: String, in voice: String) async
    func stopSample()
    func keep(voice: String)
    /// You write to somebody now.
    var isWriting: Bool { get }
    /// The person agrees to what is sent.
    func agree()
    /// macOS asks, or shows its switch.
    func ask(for beat: FirstMinute.Beat)
    /// The switch, or the window it is in, while macOS shows it.
    var macSwitch: CGRect? { get }
    /// From macOS 27.3 on there is no switch for `hands`: xdive is added with +, and macOS asks which apps your AIs may use.
    var asksWhichApps: Bool { get }
    /// Everything macOS has put on the screen since it was asked.
    var macWindows: [CGRect] { get }
    /// What they write goes its usual way again.
    func letGo()
    /// What macOS put there goes away again.
    func tidy()
    /// A tour shows them round with this cursor, in the dark the stage leaves. `then`: it is over.
    func showRound(with pointer: GuideCursor, in dark: [DarkScreen], then: @escaping @MainActor () -> Void)
    /// What hangs under its icon is gone.
    func clearTheIcon()
    /// Where it stopped. Nil: it is over.
    func remember(_ beat: FirstMinute.Beat?)
}

/// The steps after the film. What is asked stands on the stage in big words, under what it is about. Beside a switch of macOS, and
/// when the lights are up again, xdive's own cursor says it (`GuideCursor`). What it says comes from what is true now, looked at again
/// and again, so it never waits for a click that isn't needed any more.
@MainActor final class FirstMinuteGuide: ObservableObject {
    struct Card: Equatable {
        enum Shows: Equatable { case nothing, apps, app(String), paste, talk, hands, windows, voices, name, everybody }
        var id: String
        var words: FirstMinuteLook.Words
        var shows = Shows.nothing
        /// In big words on the stage. Else at its cursor.
        var isOnStage = false
        /// They allowed it, and macOS's window is on its way. Until it is there you see what they said yes to, and the words are gone.
        var isAllowed = false
        /// The question of an AI, when it stands for one. Each has its own, so no answer goes to the wrong one.
        var asked: String?
        var key: String { asked ?? id }
    }

    /// Nil while its cursor flies, and while you do what it asked for.
    @Published private(set) var card: Card? { didSet { tell() } }
    @Published private(set) var apps: [AIApp] = []
    @Published private(set) var leftOut: Set<String> = []
    @Published private(set) var joined: Set<String> = []
    /// There is none here yet: which of those that stand there comes first.
    @Published private(set) var first: AIApp?
    @Published private(set) var isBusy = false { didSet { tell() } }
    /// The voice you picked, and the one that speaks now.
    @Published private(set) var voice: String?
    @Published private(set) var speaks: String?
    /// What your AIs call you. It counts when you press the button there.
    @Published var name = ""
    /// What you are writing to them on the stage, and what is on its way over.
    @Published var draft = ""
    @Published private(set) var flies: String?

    /// Its cursor, for what isn't said on the stage.
    let pointer: GuideCursor
    var onEnd: (() -> Void)?
    /// A step is done, or somebody is in: something to hear and see. `at`: where, if not where the light is.
    var onDone: ((FirstMinute.Beat, _ app: String?) -> Void)?
    /// What happens to the sign of an app, which has a tone of its own.
    enum Sign { case lands, touched, pressed }
    var onSign: ((_ app: String, Sign) -> Void)?
    /// They allowed something on the stage, and see at once what that means.
    var onAllow: ((FirstMinute.Beat) -> Void)?
    /// It says its last words, and then it flies home.
    var onLast, onHome: (() -> Void)?
    /// From here on it is their desktop again.
    var onReady: (() -> Void)?
    /// The AI they were waiting for is here, and they want to see it on the stage.
    var onStart: (() -> Void)?

    /// The stage while it is there, in the points all screens share.
    var stage: CGRect? { didSet { if hasBegun, (stage == nil) != (oldValue == nil) { look(now: now) } } }
    /// The screens it leaves in the dark, for the tour that comes next.
    var dark: [DarkScreen] = []
    private var lamp: CGPoint? { stage.map { CGPoint(x: $0.midX, y: $0.minY + $0.height * StepsPlaces.lamp) } }

    let world: any FirstMinuteWorld
    let look: FirstMinuteLook
    private(set) var minute: FirstMinute
    private var hasBegun = false
    /// You pressed the button of this beat: the words are copied, or macOS was asked.
    private var hasPressed = false, askedMac = false
    /// What is still to happen on this step, if they stay for it.
    private var pending: Task<Void, Never>?
    /// Whom you wrote to, and what stood at their cursor then: what comes after it is their answer.
    private var said: (to: String, id: String, before: AIHere?)?
    private var trouble: String?
    /// The app that is being started, those that were tried, and since when it said it was done and yet nobody came.
    private var calling: AIApp?, called: Set<String> = [], cameNot: Double?
    /// Since when it only waits a moment before it goes on.
    private var since: Double?
    /// They answered what you wrote last.
    private var answered = false
    private var lastSeen: (who: AIHere, when: Double)?
    /// The AI they met here. What comes after it is shown with its cursor.
    var met: AIHere? { lastSeen?.who }
    /// They want to be shown round when the lights are up, and that has begun.
    private var wantsRound = false, isShown = false
    /// They pressed the button on the first card. One of their AIs is only started then: it uses some of what they pay for.
    private var wantsThem = false
    /// They went to get their first AI, or it is here by now: that is said by day, beside its icon.
    private var goesToGet = false
    let isHere: Bool
    static let here = "here"
    private var now = 0.0

    init(world: any FirstMinuteWorld, saved: String? = nil, look: FirstMinuteLook = MacLook.current.rows()) {
        (self.world, self.look, pointer, isHere) = (world, look, GuideCursor(on: world), saved == Self.here)
        (wantsRound, wantsThem) = (saved == FirstMinute.Beat.round.rawValue, saved == FirstMinute.Beat.call.rawValue)
        var facts = world.facts
        (facts.wantsRound, facts.wantsThem) = (wantsRound, wantsThem)
        minute = FirstMinute(saved: saved, facts)
        speak()
    }

    /// Its cursor speaks for it.
    private func speak() {
        pointer.onArrive = { [weak self] in self?.arrived() }
        (pointer.onPress, pointer.onLater) = ({ [weak self] in self?.press() }, { [weak self] in self?.later() })
    }

    // MARK: What it does

    /// Out of the lamp, or out of its icon.
    func begin(now: Double = BuddyModel.now) {
        pointer.begin(from: lamp, now: now)
        (apps, name) = (world.apps(), world.person)
        if apps.isEmpty { (apps, first) = (look.firsts.map { AIApp($0) }, look.firsts.first.map { AIApp($0) }) }
        joined = Set(apps.filter(\.isIn).map(\.id))
        (self.now, hasBegun) = (now, true)
        starts()
        look(now: now)
    }

    /// Somebody asks for the first minute anew, and nothing more comes from this one.
    func drop() {
        hasBegun = false
        stopWaiting()
        world.stand(nil)
        world.letGo()
        world.asksOnStage = false
    }

    /// Whatever changed here since the last time. Nothing it says depends on more than this.
    func look(now: Double = BuddyModel.now) {
        self.now = now
        guard let before = minute.beat else { return }
        if let somebody = world.somebody {
            lastSeen = (somebody, now)
            if let said, somebody.actorId == said.id, somebody.hasSpoken(since: said.before) { answered = true }
        }
        minute.look(facts)
        // It has said where it lives. Then it goes there by itself.
        if minute.beat == before, before == .bye, card != nil, hasWaited(look.seconds.bye * (goesToGet ? 2 : 1)) { minute.goOn(from: before, facts) }
        if minute.beat != before {
            if before == .call, minute.beat == .hi { onDone?(.call, nil) }  // whoever was called is here
            began(after: before)
        }
        // Whoever the tour is about is the tour's: it holds them still.
        if !isShown || minute.beat != .round { world.stand(onStage) }
        // The tour has a light of its own, so it waits until the stage is gone.
        if minute.beat == .round, stage == nil, !isShown {
            isShown = true
            let dark = dark
            self.dark = []
            world.showRound(with: pointer, in: dark) { [weak self] in
                self?.speak()
                if self?.minute.beat == .round { self?.goOn() }
            }
        }
        show()
    }

    private var facts: FirstMinute.Facts {
        var facts = world.facts
        // Somebody whose work just ended was here a moment ago, and what you do with them still counts.
        if hasDraft || said != nil || world.isWriting || lastSeen.map({ now - $0.when < look.seconds.stays }) ?? false { facts.somebodyIsHere = true }
        // What they allowed is seen for a moment before it goes on, also where macOS has nothing left to ask.
        if stage != nil, hasPressed, now - (since ?? now) < look.seconds.opens {
            if minute.beat == .hands { facts.hands = false }
            if minute.beat == .eyes { facts.eyes = false }
        }
        (facts.wantsRound, facts.wantsThem) = (wantsRound, wantsThem)
        return facts
    }

    /// On the stage is whoever the step is about, and nobody else.
    private var onStage: OnStage? {
        guard let stage, let light = minute.beat.flatMap({ look.lights[$0.rawValue] }) else { return nil }
        guard let ai = light.ai else { return .nobody }
        return .them(at: CGPoint(x: stage.minX + stage.width * ai.x, y: stage.minY + stage.height * ai.y), size: ai.size * ShowStage.unit(of: stage.size))
    }

    private func hasWaited(_ seconds: Double) -> Bool {
        let start = since ?? now
        since = start
        return now - start >= seconds
    }

    /// This is done, or it waits for later.
    func goOn() {
        if isHere, minute.beat == .hello { return leave() }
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
    func isLit(_ beat: FirstMinute.Beat?) -> Bool { !isHere && beat.map { look.lights[$0.rawValue] != nil } ?? false }

    /// When they go on, the next step has its own sounds and its own use for Return.
    private func stopWaiting() {
        pending?.cancel()
        pending = nil
        if speaks != nil {
            world.stopSample()
            speaks = nil
        }
        if flies != nil { flies = nil }
        if !draft.isEmpty { draft = "" }
        if isBusy, coming.isEmpty { isBusy = false }
        if askedMac {
            world.tidy()
            askedMac = false
        }
    }

    func duringStep(_ work: @escaping @MainActor () async -> Void) {
        pending?.cancel()
        pending = Task {
            guard !Task.isCancelled else { return }
            await work()
        }
    }

    private func began(after before: FirstMinute.Beat) {
        stopWaiting()
        (hasPressed, said, trouble, since, answered, calling, cameNot) = (false, nil, nil, nil, false, nil, nil)
        world.remember(minute.beat)
        world.stand(onStage)  // at once: whoever stood there would stand in front of what comes now
        if isLit(before), !isLit(minute.beat) { onReady?() }
        starts()
        if minute.beat == nil { end() }
    }

    /// What a step does without being asked.
    private func starts() {
        if minute.beat == .call { callTheNext() }
        if minute.beat == .bye { world.clearTheIcon() }  // it says that it lives there
    }

    private func end() {
        // Back into its icon, where you find it from now on.
        card = nil
        world.stand(nil)
        onHome?()
        pointer.fly(to: pointer.iconPoint, now: now)
        pointer.onMove?()
    }

    private static let asks = "hi-asks"
    /// What they say to the AI that asks. Then it's the step again.
    private func answer(_ yes: Bool) {
        if let asked = card?.asked { world.answer(yes, to: asked) }
        look(now: now)
    }

    /// The other button.
    func later() { card?.asked != nil ? answer(false) : goOn() }

    /// The one button.
    func press(returnKey: Bool = false) {
        guard let beat = minute.beat, !isBusy else { return }
        // Return may still be on its way from what they were writing. It never says yes for them.
        if card?.asked != nil { return returnKey ? () : answer(true) }
        if returnKey && hasDraft { return write() }
        switch beat {
        case .hello:
            if isHere { return onStart?() ?? () }
            if let first = look.firsts.first(where: { $0.id == first?.id }) {
                goesToGet = true
                world.get(first)
                return leave()
            }
            wantsThem = true
            world.bringTheVoice()
            if coming.isEmpty { done() } else { Task { await joinThem() } }
        case .call:
            if trouble != nil { return callTheNext() }
            world.copyTheCall()
            hasPressed = true
            show()
        case .hands, .eyes:
            if beat == .eyes {
                // You agree to the words you read. If they changed just now, you read the new ones first.
                guard card?.words.text == world.sent else { return show() }
                world.agree()
            }
            (hasPressed, since) = (true, nil)
            // Where macOS allows it already there is nothing to ask, and its settings stay closed.
            if !(beat == .hands ? world.facts.hands : world.facts.eyes) {
                askedMac = true
                world.ask(for: beat)
            }
            look(now: now)
            if card?.isAllowed == true { onAllow?(beat) }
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
        default: done()
        }
    }

    /// It really happened.
    private func done() {
        if let beat = minute.beat { onDone?(beat, nil) }
        goOn()
    }

    // MARK: Your AIs

    /// One app more, or one less. When there is none yet: this one comes first.
    func leave(_ app: AIApp) {
        guard !isBusy, !joined.contains(app.id) else { return }
        if first == nil { leftOut.formSymmetricDifference([app.id]) } else { first = app }
        onSign?(app.id, .pressed)
        show()
    }

    private var coming: [AIApp] { first != nil ? [] : apps.filter { !leftOut.contains($0.id) && !joined.contains($0.id) } }
    /// How many were to come when they pressed the button. The words stay as they were pressed, while one after another comes in.
    private var many = 0

    private func joinThem() async {
        (many, isBusy) = (coming.count, true)
        var trouble: String?
        for app in coming {
            if let why = await world.join(app) { trouble = why } else {
                joined.insert(app.id)
                onDone?(.hello, app.id)
                // One after another, so that you see each of them come in, and then all of them.
                try? await Task.sleep(for: .seconds(look.seconds.comes))
            }
        }
        guard hasBegun, minute.beat == .hello else {
            isBusy = false
            return
        }
        // What went wrong is said once. Pressed again, it tries those again.
        if let trouble {
            isBusy = false
            self.trouble = trouble
            return show()
        }
        duringStep { [weak self, look] in
            try? await Task.sleep(for: .seconds(look.seconds.all))
            if !Task.isCancelled { self?.goOn() }
        }
    }

    /// Starts the best AI that wasn't tried yet. Tried all of them, it begins again.
    private func callTheNext() {
        let able = world.callable(look.call.apps).filter { !leftOut.contains($0.id) }
        guard let app = able.first(where: { !called.contains($0.id) }) ?? able.first else { return show() }
        called = called.contains(app.id) ? [app.id] : called.union([app.id])
        (calling, trouble, cameNot) = (app, nil, nil)
        show()
        Task { [weak self, look] in
            guard let words = self?.filled(look.call.words) else { return }
            let why = await self?.world.call(app, words)
            guard let self, minute.beat == .call, calling == app else { return }
            if let why { return couldNot(why) }
            cameNot = now
            show()
        }
    }

    /// The one that was started doesn't come. A reason of one word is a machine's, and is for its log.
    func couldNot(_ why: String) {
        let isSaid = why.contains(" ")
        if !isSaid { NSLog("first minute: %@ doesn't come: %@", calling?.id ?? "somebody", why) }
        trouble = isSaid ? why : look.cards["call-silent"]?.text ?? ""
        show()
    }

    private var next: AIApp? { world.callable(look.call.apps).first { !leftOut.contains($0.id) && !called.contains($0.id) } }

    var hasDraft: Bool { minute.beat == .hi && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// What you wrote on your card flies over to them. Didn't it go out, it stands there again. Sent is sent: whoever goes on while it
    /// flies takes nothing back.
    func write() {
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard minute.beat == .hi, flies == nil, !words.isEmpty, let actor = world.somebody?.actorId else { return }
        flies = words
        // Delivery outlives this step. Keep the untrimmed draft until its recipient has accepted it.
        Task { [weak self, world, look, original = draft, cardStep = minute] in
            try? await Task.sleep(for: .seconds(look.seconds.flies))
            let went = await world.write(words, to: actor)
            guard let self, hasBegun, let current = minute.beat else { return }
            if current == .hi {
                if went && draft == original { draft = "" }
                flies = nil
            } else if !went {
                minute = cardStep
                began(after: current)
                draft = original
                show()
            }
        }
    }

    /// The middle of their face on the stage, on a cursor this many times as big as on your desktop.
    func face(size: Double) -> CGPoint? {
        guard let stage, let at = somebody else { return nil }
        return SignPose.cursor(at: CGPoint(x: at.minX - stage.minX, y: at.minY - stage.minY), size: size * ShowStage.unit(of: stage.size)).at
    }

    /// A message of yours went out to them.
    func said(to name: String, id: String) {
        guard minute.beat == .hi else { return }
        (said, answered) = ((name, id, world.somebody), false)
        pointer.play("cheer")
        onDone?(.hi, nil)
        look(now: now)
    }

    /// Whoever is here, for the light.
    var somebody: CGRect? { [.call, .hi].contains(minute.beat) ? world.somebody?.at : nil }

    /// You asked for it from somewhere else: here it is.
    func wave() { pointer.play("wave") }

    // MARK: Their voice

    /// Lets you hear a voice, and picks it.
    func hear(voice id: String) {
        guard minute.beat == .voice, let words = filled(look.sample) else { return }
        if speaks != nil { world.stopSample() }
        voice = id
        speaks = id
        show()
        duringStep { [weak self, world] in
            await world.say(words, in: id)
            if !Task.isCancelled { self?.speaks = nil }
        }
    }

    // MARK: What it says, and where

    private func show() {
        // While a tour shows them round, that one speaks.
        guard let beat = minute.beat, beat != .round || stage != nil else { return }
        let isAsking = !macWindows.isEmpty
        if isAsking { since = -.infinity }  // it came. Closed without a yes, the question is there again at once
        let isOnStage = stage != nil && isLit(beat) && !isAsking
        // An AI waits for them, so its question comes before everything else, unless it's too long to be read here.
        let asks = world.asks.flatMap { isOnStage && $0.fitsTheStage ? $0 : nil }
        let takes = isOnStage && (asks != nil || world.asks == nil)
        if world.asksOnStage != takes { world.asksOnStage = takes }
        let step: String? = switch beat {
        case .hello: isHere ? "hello-here" : first != nil ? "hello-none" : coming.isEmpty && !isBusy ? "hello-ready" : "hello"
        case .call: call
        case .hi: world.isWriting ? nil : said == nil ? "hi" : answered ? "hi-answered" : "hi-done"
        case .hands where macSwitch != nil && world.asksWhichApps: "hands-apps"
        case .hands, .eyes: macSwitch != nil ? "\(beat.rawValue)-on" : isAsking ? nil : beat.rawValue
        case .bye: goesToGet ? "bye-get" : "bye"
        case .voice, .you, .ready: beat.rawValue
        case .round: nil
        }
        let id = asks != nil ? Self.asks : step
        // What is said without the stage waits until it is day.
        let isDawn = stage != nil && !isLit(beat)
        // What they are about to press stays where it is.
        if card == nil || card?.id != id || !pointer.isUnderTheHand { pointer.stand(at: isOnStage || isDawn ? (lamp ?? pointer.home, false) : spot(beat), now: now) }
        var next: Card?
        if !isDawn, let id, let row = look.cards[id] {
            // An AI's question stands there word for word: nothing in it is filled in.
            let words = asks.map { FirstMinuteLook.Words(title: $0.words, text: $0.exactly, press: row.press, later: row.later) } ?? filled(row)
            next = Card(id: id, words: words, shows: shows(beat), isOnStage: isOnStage, isAllowed: isOnStage && isAllowed, asked: asks?.id)
        }
        // It says nothing while it flies: first there, then the words. On the stage nobody has to fly anywhere.
        let arrives = pointer.isFlying && !isOnStage ? nil : next
        if card != arrives {
            if beat == .bye, let arrives, card?.id != arrives.id { onLast?() }
            card = arrives
        }
        pointer.show(!isOnStage && !isDawn && (stage == nil || arrives != nil || pointer.isFlying))
    }

    /// The card at its cursor: what stands on the stage isn't said twice.
    private func tell() {
        guard minute.beat != .round || stage != nil else { return }
        pointer.say(card.flatMap { card in
            guard !card.isOnStage else { return nil }
            return GuideCard(id: card.id, title: card.words.title, text: card.words.text, press: card.words.press, later: card.words.later, isBusy: isBusy)
        })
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
    private var macSwitch: CGRect? { askedMac ? world.macSwitch : nil }
    /// What macOS shows now because you asked for it here. The light opens around it.
    var macWindows: [CGRect] { askedMac ? world.macWindows : [] }

    /// They pressed "Allow", and macOS has nothing on the screen yet. If nothing comes, the question stands there again.
    private var isAllowed: Bool { hasPressed && [.hands, .eyes].contains(minute.beat) && !hasWaited(look.seconds.stays) }

    private func shows(_ beat: FirstMinute.Beat) -> Card.Shows {
        switch beat {
        case .hello: .apps
        case .call: calling.map { .app($0.id) } ?? .paste
        case .hi: .talk
        case .hands where macSwitch == nil: .hands
        case .eyes where macSwitch == nil: .windows
        case .voice: .voices
        case .you: .name
        case .ready: .everybody
        default: .nothing
        }
    }

    private func filled(_ words: FirstMinuteLook.Words) -> FirstMinuteLook.Words {
        let text = switch minute.beat {
        case .hello where trouble != nil: trouble
        case .voice where voice != nil: look.cards["voice-heard"]?.text  // what they hear is there to read, too
        default: words.text
        }
        return .init(title: filled(words.title) ?? "", text: text.flatMap(filled), press: words.press.flatMap(filled), later: words.later)
    }

    private func filled(_ text: String) -> String? {
        let who = lastSeen?.who, chats = Self.either(world.chats.apps.map(\.name)), person = name.isEmpty ? world.person : name
        let called = person.isEmpty ? "there" : person
        let means: [String: String] = [
            "{person}": called,
            "{, person}": person.isEmpty ? "" : ", " + person,
            "{who}": said?.to ?? who?.name ?? "",
            "{who or your AIs}": who?.name ?? "your AIs",
            "{what}": who?.app.map { "your " + $0 } ?? "one of your AIs",
            "{app}": calling?.name ?? "",
            "{next}": next?.name ?? "",
            "{first}": (first ?? apps.first)?.name ?? "",
            "{trouble}": trouble ?? "",
            "{them}": (isBusy ? many : coming.count) == 1 ? "it" : "them",
            "{chat}": chats.isEmpty ? "a chat with your AI" : "a chat in " + chats,
            "{apps}": chats,
            "{sent}": world.sent,
            "{sample}": look.sample.replacingOccurrences(of: "{person}", with: called),
        ]
        let text = means.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// "Claude Code, Codex or Cursor". More than three would be a list to read.
    static func either(_ names: [String]) -> String {
        let names = names.prefix(3)
        return names.count < 2 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " or " + names[names.endIndex - 1]
    }

    /// Where its cursor stands: beside what it means, else where it lives.
    private func spot(_ beat: FirstMinute.Beat) -> (tip: CGPoint, onLeft: Bool) {
        let thing = switch beat {
        case .hi: lastSeen?.who.at
        case .hands, .eyes: macSwitch
        case .bye: world.icon
        case .hello where isHere: world.icon
        default: CGRect?.none
        }
        return thing.map { pointer.spot(beside: $0) } ?? (lamp ?? pointer.home, false)
    }

    /// Its cursor is there: now the words. Or it is back in its icon, and all is said.
    private func arrived() {
        if minute.beat != nil { return show() }
        pointer.show(false)
        onEnd?()
    }
}
