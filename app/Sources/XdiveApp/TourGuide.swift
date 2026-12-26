import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

struct TourLook: LookRows {
    static var key: String { "tour" }
    struct Seconds: Codable, Sendable { var looks, aims, brings, reads, letter, finds, waits, key, circles, visits: Double }
    struct Words: Codable, Sendable {
        var show, go_on, done, stop, missing, by, somebody: String
    }
    var dark, beam, music, air, keys: Double
    var seconds: Seconds
    var words: Words
}

/// A tour, as the service keeps it (`crates/xdive-daemon/src/tours.rs`): what to light, what to press, and what must be true before the
/// next step.
struct Tour: Decodable, Identifiable, Equatable, Sendable {
    struct Target: Decodable, Equatable, Sendable {
        enum From: String, Decodable, Sendable { case words, cursor }
        var from: From
        /// The address of a screen, "menu-bar" or "drawing-bar".
        var screen: String?
        /// What it is called there. Nil: the whole screen.
        var query: String?
        private enum CodingKeys: String, CodingKey { case from, screen = "in", query }
    }
    struct Act: Decodable, Equatable, Sendable {
        enum Does: String, Decodable, Sendable { case press, type }
        var does: Does
        var text: String?
        private enum CodingKeys: String, CodingKey { case does = "do", text }
    }
    struct Step: Decodable, Equatable, Identifiable, Sendable {
        fileprivate struct Condition: Decodable, Equatable, Sendable { var op: String }
        var id, title: String
        var body: String?
        var target: Target?
        var act: Act?
        /// A shortcut of the person: talk, room or draw.
        var keys: String?
        fileprivate var ends: Condition
        /// Only the person says when it is over.
        var waitsForAClick: Bool { ends.op == "tap-next" }
        private enum CodingKeys: String, CodingKey { case id, title, body, target = "target_ref", act, keys, ends = "advance_condition" }
    }
    private struct Trigger: Decodable, Equatable, Sendable {
        struct Event: Decodable, Equatable, Sendable { var event_kind: String }
        var on_event: Event?
    }

    var id, title: String
    /// The AI that wrote it. Nil: it comes with xdive.
    var by: String?
    private var triggers: [Trigger]?
    /// It shows somebody round who has just come.
    var followsTheFirstMinute: Bool { triggers?.contains { $0.on_event?.event_kind == "first-minute-ended" } ?? false }

    static func read<Row: Decodable>(_ said: Any?) -> Row? {
        guard let said, JSONSerialization.isValidJSONObject(said), let data = try? JSONSerialization.data(withJSONObject: said) else { return nil }
        return try? JSONDecoder().decode(Row.self, from: data)
    }
}

/// Something that is true here now, by its name in `tour-words.json`.
enum TourFact: Equatable, Sendable {
    case number(Int), yes(Bool), screens([String])
    var said: Any { switch self { case .number(let many): many; case .yes(let isSo): isSo; case .screens(let all): all } }
}

/// What a tour sees and does here. The app gives the real one, tests a made-up one.
@MainActor protocol TourWorld: GuideGround {
    var facts: [String: TourFact] { get }
    /// A step begins: what counts since then is 0.
    func begins()
    /// Where this is now. Nil: it isn't to be seen.
    func place(of target: Tour.Target) -> CGRect?
    /// What the eye takes for it, in its own shape: a field with the box it stands in, a card with its corners. And all it belongs to, like
    /// the small window it is in: no words lie over that.
    func shape(of target: Tour.Target, at place: CGRect) -> (thing: LitThing, all: CGRect)
    /// Whose cursor a step is about.
    func name(of target: Tour.Target?) -> String?
    /// The screen a step needs opens.
    func open(_ screen: String)
    func press(_ target: Tour.Target)
    func write(_ text: String, into target: Tour.Target) async
    /// Something with a name on the screen, to go round. Nil: there is nothing, or nobody may look.
    func something() async -> HandThing?
    /// The room opens as with its keys, and closes again. It doesn't count as the person's own visit.
    func visit(_ isOpen: Bool)
    /// It is open for that, or still flies home.
    var isVisit: Bool { get }
    /// They see it: the camera has left their own screen.
    var isRoomThere: Bool { get }
    /// The keycaps of a shortcut, and which modifiers are down now.
    func keys(_ shortcut: String) -> [String]
    var held: NSEvent.ModifierFlags { get }
    /// A menu or another app is in front, and the dark would lie over it.
    var isCovered: Bool { get }
    /// They listen to their Mac: then nothing is pressed by itself.
    var isListening: Bool { get }
    /// The service. Nil: it doesn't answer.
    func ask(_ request: [String: Any]) async -> [String: Any]?
}

/// Shows somebody round in xdive. In the dark it doesn't talk about things, it does them: it presses, writes or holds the keys, the light
/// goes on to what comes of that, and a few big words say what it was. Then it is day and the person's turn, and a small card at its
/// cursor says once more what is theirs to do. Which step comes now is said by the service, from what is true here: so a press that did
/// nothing ends no step, and what is true already is left out.
@MainActor final class TourGuide: ObservableObject {
    struct Light: Equatable {
        /// Dark round `thing`. Else it is day.
        var isDark = false
        /// When it means no thing, the lamp is on what stands on the stage.
        var thing: LitThing?
    }
    /// What stands in the dark, big. Places are in the points all screens share.
    struct Stage: Equatable {
        var says: GuideCard?
        /// The keys a step is about, and those that are down.
        var keys: [String] = [], down: Set<String> = []
        var places = TourPlaces()
    }

    let pointer: GuideCursor
    let look: TourLook
    @Published private(set) var stage = Stage()
    private let world: any TourWorld
    private(set) var tour: Tour?
    private(set) var step: Tour.Step?
    /// The pens are out.
    var isDrawing: Bool { told?["drawing"] == .yes(true) }
    /// A step is done, and where it was. Its cursor presses something, or one of the big keys goes down.
    var onDone: ((CGPoint) -> Void)?
    var onPress: ((CGPoint) -> Void)?
    var onEnd: (() -> Void)?
    /// It goes round this now, this way, and draws. Nil: that may go again.
    var onCircle: (((thing: HandThing, way: [CGPoint])?) -> Void)?

    private var now = 0.0, isFirst = true, isLast = false
    /// The service is still asked for the first step.
    private var isStarting = false
    /// Where the thing is, what of it is lit, and when that was there last.
    private var thing: CGRect?, shape: (thing: LitThing, all: CGRect)?, seen = 0.0
    /// Since when its cursor is on what it presses, since when that is done, and since when its words can be read.
    private var aims: Double?, acted: Double?, reads: Double?
    private var isActing = false, hasOpened = false
    /// The screen that its press has opened, and what is true since. The service hears that when the words about it are read, and it
    /// counts then, whatever became of it.
    private var brought: Tour.Target?, came: [String: TourFact]?
    /// Before it is their turn to hold keys, it shows what they do: they go down one after another, and it goes round something that is
    /// really there, or the room opens for a moment.
    private struct Example: Equatable {
        enum At { case looks, holds, shows, done }
        var at: At, since: Double, thing: HandThing?
    }
    private var example: Example?, way: [CGPoint] = [], isCircled = false
    /// They pressed "Show me", or want to go on.
    private var isAsked = false, goesOn = false
    /// Whom the step is about. The name stays when they have just gone.
    private var who: String?
    /// What the service knows, and how often it didn't answer.
    private var told: [String: TourFact]?, isTelling = false, failed = 0

    init(world: any TourWorld, pointer: GuideCursor, look: TourLook = MacLook.current.rows()) {
        (self.world, self.pointer, self.look) = (world, pointer, look)
    }

    // MARK: How it goes

    /// Nil: it goes, or it was stopped again before it could. Else why not.
    func start(_ tour: Tour, now: Double = BuddyModel.now) async -> String? {
        isStarting = true
        let answer = await world.ask(["op": "tour", "start": tour.id, "facts": world.facts.mapValues(\.said)])
        guard isStarting else { return nil }
        isStarting = false
        guard let answer, answer["ok"] as? Bool == true else { return answer?["error"] as? String ?? "xdive’s service doesn’t answer. Try again in a moment." }
        (self.tour, self.now, isFirst) = (tour, now, true)
        pointer.onArrive = { [weak self] in self?.settle() }
        (pointer.onPress, pointer.onLater) = ({ [weak self] in self?.press() }, { [weak self] in self?.stop() })
        take(answer)
        return nil
    }

    /// Enough. Also when they press Esc.
    func stop() {
        guard step != nil || isStarting else { return }
        isStarting = false
        Task { [world] in _ = await world.ask(["op": "tour", "stop": true]) }
        end()
    }

    private func end() {
        forget()
        (step, thing, shape) = (nil, nil, nil)
        pointer.say(nil)
        stage = Stage()
        onEnd?()
    }

    private func begins(_ next: Tour.Step, isLast: Bool) {
        isFirst = step == nil
        if step != nil { onDone?(shape.map { CGPoint(x: $0.thing.frame.midX, y: $0.thing.frame.midY) } ?? pointer.glide.current) }
        forget()
        (step, self.isLast, thing, shape, seen, reads, told) = (next, isLast, nil, nil, now, nil, nil)
        (isActing, aims, acted, brought, came, hasOpened, isAsked, goesOn) = (false, nil, nil, nil, nil, false, false, false)
        (stage.says, who) = (nil, nil)  // what was said goes with what it was about
        pointer.say(nil)
        world.begins()
        pointer.show(true)
        if next.keys != nil, !world.isListening { shows(next) }
        _ = look(now: now)
    }

    private func shows(_ step: Tour.Step) {
        let isRoom = step.keys == "room"
        example = Example(at: isRoom ? .holds : .looks, since: now, thing: nil)
        guard !isRoom else { return }
        Task { [weak self, world] in
            let thing = await world.something()
            guard let self, self.step?.id == step.id, example?.at == .looks else { return }
            example = Example(at: .holds, since: self.now, thing: thing)
            way = thing.map { Self.way(round: $0.rect, air: look.air) } ?? []
        }
    }

    /// Once round it and a little further, wide and not quite even, as a hand goes.
    static func way(round thing: CGRect, air: Double) -> [CGPoint] {
        (0...72).map { one in
            let part = Double(one) / 72, angle = (0.2 + part * 2.16) * .pi, out = 1 + 0.045 * sin(angle * 2 + 0.7) - 0.05 * part
            return CGPoint(x: thing.midX + (thing.width / 2 + air) * out * cos(angle), y: thing.midY + (thing.height / 2 + air) * out * sin(angle))
        }
    }

    /// The keys go down one after another. Then it goes round what it has found, or into the room.
    private func goOn(_ example: Example, _ step: Tour.Step) {
        let passed = now - example.since, caps = world.keys(step.keys ?? "")
        switch example.at {
        case .holds:
            let many = min(Int(passed / look.seconds.key), caps.count)
            if many > stage.down.count, let place = stage.places.key(many - 1, of: caps.count) { onPress?(CGPoint(x: place.midX, y: place.midY)) }
            stage.down = Set(caps.prefix(many))
            guard passed > look.seconds.key * Double(caps.count + 1), !pointer.isFlying, !pointer.glide.isMoving else { return }
            self.example = Example(at: .shows, since: now, thing: example.thing)
            if step.keys == "room" { world.visit(true) } else if let thing = example.thing {
                isCircled = true
                onCircle?((thing, way))
                pointer.draw(along: way, in: look.seconds.circles, now: now)
            }
        case .shows:
            if step.keys == "room", world.isVisit, !world.isRoomThere {
                self.example?.since = now  // a busy Mac opens it late, and only what they see of it counts
                return
            }
            guard step.keys == "room" ? passed > look.seconds.visits : !pointer.isDrawing else { return }
            if step.keys == "room" { world.visit(false) }
            self.example?.at = .done
            stage.down = []
        case .looks, .done: break
        }
    }

    /// Its example is over, and what it drew goes.
    private func forget() {
        pointer.stopDrawing()
        // Whoever holds the keys now is in the room by themselves.
        if step?.keys == "room", example?.at == .shows, down.isEmpty { world.visit(false) }
        (example, way) = (nil, [])
        stage.down = []
        clear()
    }
    private func clear() {
        if isCircled { onCircle?(nil) }
        isCircled = false
    }

    /// Looks at what is true now, and says in how many seconds to look again.
    func look(now: Double = BuddyModel.now) -> Double {
        self.now = now
        guard let step else { return 1 }
        let facts = world.facts
        if let acted, step.act?.does == .press, brought == nil, now - acted <= look.seconds.brings { follow(facts) }
        if let came, hasRead || goesOn {
            self.came = nil
            tell(came, about: step)
        } else if came == nil { tell(facts, about: step) }
        thing = step.target.flatMap(world.place)
        shape = brought.flatMap(shown) ?? step.target.flatMap(shown)
        if shape != nil || step.target == nil { seen = now } else if !hasOpened, let screen = step.target?.screen {
            hasOpened = true
            world.open(screen)
        }
        // They are quicker than its example, or it is their turn now.
        if let example, example.at != .done, !down.isEmpty { forget() } else if isTheirTurn { clear() } else if let example { goOn(example, step) }
        sets()
        // What they are about to press stays where it is, until the step is another one or xdive presses something itself.
        let stays = pointer.isUnderTheHand && !isActing && !wantsToAct && pointer.card?.id.hasPrefix(step.id) == true
        if !stays, !pointer.isDrawing { pointer.stand(at: spot, now: now) }
        settle()
        return step.keys == nil && acted == nil ? look.seconds.looks : look.seconds.looks / 2
    }

    /// The light goes on to what its press has opened. A small window has parts with names of their own: all of it is meant, the biggest.
    private func follow(_ facts: [String: TourFact]) {
        var new: [String] = []
        if case .screens(let open) = facts["open"], case .screens(let were)? = told?["open"] { new = open.filter { !were.contains($0) } }
        // Whoever closes it again at once has had it open all the same.
        if came == nil || !new.isEmpty { came = facts }
        var most: CGFloat = 0
        for one in new {
            let screen = Tour.Target(from: .words, screen: one)
            guard let place = world.place(of: screen), place.width * place.height > most else { continue }
            (brought, most) = (screen, place.width * place.height)
        }
    }
    private func shown(_ target: Tour.Target) -> (thing: LitThing, all: CGRect)? { world.place(of: target).map { world.shape(of: target, at: $0) } }

    /// The service hears what is true whenever that changes, and says which step comes.
    private func tell(_ facts: [String: TourFact], about step: Tour.Step) {
        guard !isTelling, facts != told || goesOn else { return }
        var says: [String: Any] = ["op": "tour", "facts": facts.mapValues(\.said), "step": step.id]
        if goesOn { says["go_on"] = true }
        (isTelling, told, goesOn) = (true, facts, false)
        Task { [weak self, world] in
            let answer = await world.ask(says)
            guard let self else { return }
            isTelling = false
            if self.step != nil { take(answer) }
        }
    }

    private func take(_ answer: [String: Any]?) {
        guard let answer, answer["ok"] as? Bool == true else {
            // Nobody is left in the dark by a service that is gone.
            (failed, told) = (failed + 1, nil)
            return failed > 4 ? end() : ()
        }
        failed = 0
        guard answer["over"] as? Bool == false, let next: Tour.Step = Tour.read(answer["step"]) else { return end() }
        if next.id != step?.id { begins(next, isLast: answer["last"] as? Bool == true) }
    }

    // MARK: Where it stands, and what it says

    /// The keys that are down now, by their caps.
    private var down: Set<String> { GuideCard.down(world.held) }
    private var isMissing: Bool { step?.target != nil && shape == nil && now - seen > look.seconds.finds }
    /// Long words take longer.
    private var toRead: Double { max(look.seconds.reads, Double((step?.title.count ?? 0) + (step?.body?.count ?? 0)) * look.seconds.letter) }
    private var hasRead: Bool { reads.map { now - $0 > toRead } ?? false }
    /// It was said long ago, and still it isn't done.
    private var hasWaited: Bool { !isActing && reads.map { now - $0 > toRead + look.seconds.waits } ?? false }
    /// Then it is their turn, and they see everything again. With keys to hold that is once they have read which.
    private var isTheirTurn: Bool { hasWaited || step?.keys != nil && (!down.isEmpty || hasRead) }
    /// It presses and writes for them as soon as it is there. Who listens to their Mac says when.
    private var wantsToAct: Bool { step?.act != nil && acted == nil && thing != nil && (isAsked || !world.isListening) }

    var light: Light {
        guard step != nil, !isTheirTurn, !world.isCovered else { return Light() }
        if let round = example?.thing?.rect { return Light(isDark: true, thing: LitThing(round.insetBy(dx: -look.air / 2, dy: -look.air / 2), corner: look.air / 2)) }
        return Light(isDark: true, thing: shape?.thing)
    }

    /// What stands on the stage, and where: on the screen all this is on, and never on what is lit.
    private func sets() {
        let isDark = light.isDark, round = example?.thing?.rect, place = round ?? shape?.all ?? world.icon ?? .null
        var next = stage
        next.keys = isDark ? step?.keys.map(world.keys) ?? [] : []
        if !isDark { next.says = nil }
        if let screen = world.screens.first(where: { $0.all.contains(CGPoint(x: place.midX, y: place.midY)) }) ?? world.screens.first {
            next.places.go(on: screen.all, clearOf: round ?? shape?.all, keys: next.keys.count, size: look.keys)
        }
        if next != stage { stage = next }
    }

    private var spot: (tip: CGPoint, onLeft: Bool) {
        // On the thing it presses, and in the beginning of what it writes.
        if isActing || wantsToAct, let thing { return (CGPoint(x: min(thing.midX, thing.minX + 46), y: thing.midY), pointer.onLeft) }
        let isDark = light.isDark
        // Beside all of it: nothing of that is covered.
        if let shape { return pointer.spot(beside: step?.target?.from == .cursor ? shape.all : shape.thing.frame, hasCard: !isDark) }
        guard step?.target == nil else { return (pointer.home, false) }
        if let example {
            if example.at == .looks { return (pointer.glide.target, pointer.onLeft) }  // one moment
            if example.at != .done, let first = way.first { return (first, pointer.onLeft) }
            if let round = example.thing?.rect { return pointer.spot(beside: round.insetBy(dx: -look.air, dy: -look.air), hasCard: !isDark) }
        }
        // It means no place: at the corner of the last of its keys, so that one can read them, and by day in the middle of the screen it lives on.
        if isDark { return (stage.places.key(stage.keys.count - 1, of: stage.keys.count).map { CGPoint(x: $0.maxX - 10, y: $0.maxY - 8) } ?? stage.places.middle, false) }
        let screen = pointer.screen(of: world.icon ?? .null)
        return (CGPoint(x: screen.midX - 150, y: screen.midY - 90), false)
    }

    /// It is there: now the press, or the words.
    private func settle() {
        guard let step, !pointer.isFlying, !isActing else { return }
        if wantsToAct, let act = step.act, let target = step.target {
            guard !pointer.glide.isMoving else { return }  // on the thing first
            aims = aims ?? now
            guard now - (aims ?? now) >= look.seconds.aims else { return }
            isActing = true
            Task { await self.act(act, on: target, in: step) }
            return
        }
        guard example == nil || example?.at == .done, !world.isVisit, step.target == nil || shape != nil || isMissing else { return }
        // First what comes of its press, then the words.
        if let acted, step.act?.does == .press, brought == nil, now - acted <= look.seconds.brings { return }
        reads = reads ?? now
        let card = card(step), isDark = light.isDark
        if stage.says != (isDark ? card : nil) { stage.says = isDark ? card : nil }
        pointer.say(isDark ? nil : card)
    }

    private func act(_ act: Tour.Act, on target: Tour.Target, in step: Tour.Step) async {
        defer { isActing = false }
        pointer.click()
        onPress?(pointer.glide.current)
        try? await Task.sleep(for: .seconds(0.16))
        // They were quicker, and what was pressed twice would be closed again.
        guard self.step?.id == step.id, act.does == .type || world.facts == told else { return }
        switch act.does {
        case .press: world.press(target)
        case .type: await world.write(act.text ?? "", into: target)
        }
        (acted, reads) = (now, nil)  // what it says now is new
    }

    private func card(_ step: Tour.Step) -> GuideCard {
        let words = look.words
        guard !isMissing else { return GuideCard(id: "\(step.id)-missing", title: words.missing, press: words.go_on, later: words.stop) }
        let shows = step.act != nil && acted == nil, isEnd = isLast && step.waitsForAClick
        return GuideCard(id: step.id, title: filled(step.title), text: step.body.map(filled), note: isFirst ? tour?.by.map { words.by.replacingOccurrences(of: "{who}", with: $0) } : nil,
                         press: isEnd ? words.done : shows ? words.show : step.waitsForAClick || hasWaited ? words.go_on : nil, later: isEnd ? nil : words.stop,
                         keys: step.keys.map(world.keys) ?? [], held: step.keys == nil ? [] : down)
    }

    /// `{who}` is whoever the step is about.
    private func filled(_ words: String) -> String {
        guard words.contains("{who}") else { return words }
        who = world.name(of: step?.target) ?? who
        let words = words.replacingOccurrences(of: "{who}", with: who ?? look.words.somebody)
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// The one button there is.
    func press() {
        guard let step else { return }
        if step.act != nil, acted == nil, !isMissing { isAsked = true } else { goesOn = true }
        _ = look(now: now)
    }
}

/// Where the words and the keys stand in the dark: where they do in the steps, and never on what is lit. In the points all screens share.
struct TourPlaces: Equatable {
    /// How many times as big as in the rows everything on this stage is.
    private(set) var unit = 1.0
    private(set) var words = CGRect.zero
    private var keys = CGRect.zero, screen = CGRect.zero

    /// Where a thing stands that is about no place.
    var middle: CGPoint { CGPoint(x: screen.midX, y: screen.minY + screen.height * 0.4) }

    /// One key of so many.
    func key(_ at: Int, of many: Int) -> CGRect? {
        guard (0..<many).contains(at) else { return nil }
        let wide = keys.width / Double(many)
        return CGRect(x: keys.minX + wide * Double(at), y: keys.minY, width: wide, height: keys.height)
    }
    /// The row they all stand in.
    var row: CGRect { keys }
    /// Around the words, with room for the shadow under their letters.
    var glow: Double { 30 * unit }
    var page: CGRect { words.insetBy(dx: -glow, dy: -glow) }
    /// For the lamp, when the light is on no thing.
    var lit: CGRect { keys.isEmpty ? CGRect(x: middle.x - 150 * unit, y: middle.y - 50 * unit, width: 300 * unit, height: 100 * unit) : keys }

    /// `thing`: what is lit, with all it belongs to. The words stay where they are as long as nothing of that is under them.
    mutating func go(on screen: CGRect, clearOf thing: CGRect?, keys many: Int, size: Double) {
        let had: CGRect? = self.screen == screen && words.width > 0 ? words : nil
        (self.screen, unit, keys) = (screen, ShowStage.unit(of: screen.size), .zero)
        let air = 60 * unit, edge = 40 * unit, one = CGSize(width: 70 * size * unit, height: 46 * size * unit), wide = one.width * Double(many)
        if many > 0 {
            // Beside what they are about, else where things stand on the stage.
            let x: Double = if let thing { thing.maxX + air + wide + edge <= screen.maxX ? thing.maxX + air : thing.minX - air - wide } else { middle.x - wide / 2 }
            let y = min(max((thing?.midY ?? middle.y) - one.height / 2, screen.minY + edge * 2), screen.maxY - edge - one.height)
            keys = CGRect(x: max(x, screen.minX + edge), y: y, width: wide, height: one.height)
        }
        if let free = room(clearOf: [thing, many > 0 ? keys : nil].compactMap { $0 }, had) { return words = free }
        // No room beside all of that: the words beside the thing, and the keys over them.
        words = room(clearOf: [thing].compactMap { $0 }, had) ?? CGRect(x: screen.midX - 470 * unit, y: screen.minY + screen.height * 0.645, width: 940 * unit, height: 290 * unit)
        if many > 0 { keys.origin = CGPoint(x: words.midX - wide / 2, y: words.minY > screen.midY ? middle.y - one.height / 2 : words.maxY + air / 2) }
    }

    /// Where the words have room, with some air around everything in `things`. `had`: where they are, which is best as long as it is free.
    private func room(clearOf things: [CGRect], _ had: CGRect?) -> CGRect? {
        let air = 60 * unit, edge = 40 * unit, most: Double = min(940 * unit, screen.width - 2 * edge), high = 290 * unit
        let taken = things.map { $0.insetBy(dx: -air, dy: -air / 2) }
        func isFree(_ place: CGRect) -> Bool { taken.allSatisfy { !$0.insetBy(dx: 0.5, dy: 0.5).intersects(place) } }  // side by side is free
        if let had, isFree(had) { return had }
        let left: Double = (taken.map(\.minX).min() ?? 0) - screen.minX - edge, right: Double = screen.maxX - edge - (taken.map(\.maxX).max() ?? 0)
        /// In the middle, or in what is left beside the thing.
        func at(_ y: Double) -> [CGRect] {
            let beside: [(from: Double, room: Double)] = [(screen.minX + edge, left), (screen.maxX - edge - right, right)]
            return ([(screen.midX - most / 2, most)] + beside.filter { $0.room >= 600 * unit }).map { from, room in
                let wide = min(most, room)
                return CGRect(x: from + (room - wide) / 2, y: y, width: wide, height: high)
            }
        }
        return (at(screen.minY + screen.height * 0.645) + at(screen.minY + screen.height * 0.13)).first(where: isFree)
    }
}
