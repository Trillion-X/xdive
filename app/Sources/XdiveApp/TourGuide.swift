import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

struct TourLook: LookRows {
    static var key: String { "tour" }
    struct Seconds: Codable, Sendable { var looks, reads, letter, finds, waits, circles: Double }
    struct Words: Codable, Sendable {
        var show, go_on, done, stop, missing, by: String
    }
    var beam, music, air: Double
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
    /// What the eye takes for it, in its own shape: a field with the box it stands in, a card with its corners. And what the light falls
    /// on: that, or the small window it is in. Half a window in the light looks torn.
    func shape(of target: Tour.Target, at place: CGRect) -> (thing: LitThing, lit: LitThing)
    /// The screen a step needs opens.
    func open(_ screen: String)
    func press(_ target: Tour.Target)
    func write(_ text: String, into target: Tour.Target) async
    /// Something with a name on the screen, to go round. Nil: there is nothing, or nobody may look.
    func something() async -> HandThing?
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

/// Shows somebody round in xdive. It lights one thing, flies there, says it, and presses it for them. Which step comes now is said by
/// the service, from what is true here: so a press that did nothing ends no step, and what is true already is left out.
@MainActor final class TourGuide {
    /// What the stage shows.
    struct Light: Equatable {
        /// Dark round `thing`. Else it is day.
        var isDark = false
        /// When it means no thing, the light falls on what is said: on its card.
        var thing: LitThing?
    }

    let pointer: GuideCursor
    let look: TourLook
    private let world: any TourWorld
    private(set) var tour: Tour?
    private(set) var step: Tour.Step?
    /// The pens are out.
    var isDrawing: Bool { told?["drawing"] == .yes(true) }
    /// A step is done, and where it was. Its cursor presses something.
    var onDone: ((CGPoint) -> Void)?
    var onPress: ((CGPoint) -> Void)?
    var onEnd: (() -> Void)?
    /// It goes round this now, this way, and draws. Nil: that may go again.
    var onCircle: (((thing: HandThing, way: [CGPoint])?) -> Void)?

    private var now = 0.0, isFirst = true, isLast = false
    /// Where the thing is, when it was there last, and since when its words can be read.
    private var thing: CGRect?, shape: (thing: LitThing, lit: LitThing)?, seen = 0.0, reads: Double?
    private var isActing = false, hasActed = false, hasOpened = false
    /// Before it is their turn to circle something, it does that itself, round something that is really there.
    private enum Example: Equatable {
        case looks, goes(HandThing), draws(HandThing), drawn(HandThing)
        var thing: HandThing? { switch self { case .looks: nil; case .goes(let thing), .draws(let thing), .drawn(let thing): thing } }
        var isDone: Bool { if case .drawn = self { true } else { false } }
    }
    private var example: Example?, way: [CGPoint] = [], isCircled = false
    /// They pressed "Show me", or want to go on.
    private var isAsked = false, goesOn = false
    /// What the service knows, and how often it didn't answer.
    private var told: [String: TourFact]?, isTelling = false, failed = 0

    init(world: any TourWorld, pointer: GuideCursor, look: TourLook = MacLook.current.rows()) {
        (self.world, self.pointer, self.look) = (world, pointer, look)
    }

    // MARK: How it goes

    /// Nil: it goes. Else why not.
    func start(_ tour: Tour, now: Double = BuddyModel.now) async -> String? {
        let answer = await world.ask(["op": "tour", "start": tour.id, "facts": world.facts.mapValues(\.said)])
        guard let answer, answer["ok"] as? Bool == true else { return answer?["error"] as? String ?? "xdive’s service doesn’t answer. Try again in a moment." }
        (self.tour, self.now, isFirst) = (tour, now, true)
        pointer.onArrive = { [weak self] in self?.settle() }
        (pointer.onPress, pointer.onLater) = ({ [weak self] in self?.press() }, { [weak self] in self?.stop() })
        take(answer)
        return nil
    }

    /// Enough. Also when they press Esc.
    func stop() {
        guard step != nil else { return }
        Task { [world] in _ = await world.ask(["op": "tour", "stop": true]) }
        end()
    }

    private func end() {
        (step, thing) = (nil, nil)
        forget()
        pointer.say(nil)
        onEnd?()
    }

    private func begins(_ next: Tour.Step, isLast: Bool) {
        isFirst = step == nil
        if step != nil { onDone?(thing.map { CGPoint(x: $0.midX, y: $0.midY) } ?? pointer.glide.current) }
        (step, self.isLast, thing, seen, reads, told) = (next, isLast, nil, now, nil, nil)
        (isActing, hasActed, hasOpened, isAsked, goesOn) = (false, false, false, false, false)
        forget()
        world.begins()
        pointer.show(true)
        if next.keys == "talk", !world.isListening { find(for: next) }
        _ = look(now: now)
    }

    private func find(for step: Tour.Step) {
        example = .looks
        Task { [weak self, world] in
            let thing = await world.something()
            guard let self, self.step?.id == step.id, example == .looks else { return }
            example = thing.map(Example.goes)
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

    /// Its example is over, and what it drew goes.
    private func forget() {
        pointer.stopDrawing()
        example = nil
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
        tell(world.facts, about: step)
        thing = step.target.flatMap(world.place)
        shape = step.target.flatMap { target in thing.map { world.shape(of: target, at: $0) } }
        if thing != nil || step.target == nil { seen = now } else if !hasOpened, let screen = step.target?.screen {
            hasOpened = true
            world.open(screen)
        }
        // They are quicker than its example, or it is their turn now.
        if example?.isDone == false, !down.isEmpty { forget() } else if isTheirTurn { clear() }
        // What they are about to press stays where it is, until the step is another one or xdive presses something itself.
        let stays = pointer.isUnderTheHand && !isActing && !wantsToAct && pointer.card?.id.hasPrefix(step.id) == true
        if !stays, !pointer.isDrawing { pointer.stand(at: spot, now: now) }
        settle()
        return step.keys == nil ? look.seconds.looks : look.seconds.looks / 2
    }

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
    private var isMissing: Bool { step?.target != nil && thing == nil && now - seen > look.seconds.finds }
    /// Long words take longer.
    private var toRead: Double { max(look.seconds.reads, Double((step?.title.count ?? 0) + (step?.body?.count ?? 0)) * look.seconds.letter) }
    /// It was said long ago, and still it isn't done.
    private var hasWaited: Bool { !isActing && reads.map { now - $0 > toRead + look.seconds.waits } ?? false }
    /// Then it is their turn, and they see everything again. With keys to hold that is once they have read which.
    private var isTheirTurn: Bool { hasWaited || step?.keys != nil && (!down.isEmpty || reads.map { now - $0 > toRead } ?? false) }
    /// What it writes for them stands there before it speaks. What it presses, it presses when they have read why.
    private var wantsToAct: Bool {
        guard let act = step?.act, !hasActed, thing != nil else { return false }
        return isAsked || !world.isListening && (act.does == .type || reads.map { now - $0 >= toRead } ?? false)
    }

    var light: Light {
        guard step != nil, !isTheirTurn, !world.isCovered else { return Light() }
        if let round = example?.thing?.rect { return Light(isDark: true, thing: LitThing(round.insetBy(dx: -look.air / 2, dy: -look.air / 2), corner: look.air / 2)) }
        return Light(isDark: true, thing: step?.target == nil ? pointer.lit : shape?.lit)
    }

    private var spot: (tip: CGPoint, onLeft: Bool) {
        guard let thing else {
            guard step?.target == nil else { return (pointer.home, false) }
            switch example {
            case .looks: return (pointer.glide.target, pointer.onLeft)  // one moment
            case .goes: return (way.first ?? pointer.glide.target, pointer.onLeft)
            case .draws(let round), .drawn(let round): return pointer.spot(beside: round.rect.insetBy(dx: -look.air, dy: -look.air))
            case nil: break
            }
            // It means no place: the middle of the screen it lives on.
            let screen = pointer.screen(of: world.icon ?? .null)
            return (CGPoint(x: screen.midX - 150, y: screen.midY - 90), false)
        }
        // On the thing it presses, and in the beginning of what it writes.
        if isActing || wantsToAct { return (CGPoint(x: min(thing.midX, thing.minX + 46), y: thing.midY), pointer.onLeft) }
        // Beside all of it: nothing of that is covered.
        return pointer.spot(beside: shape.map { thing.union($0.thing.frame) } ?? thing)
    }

    /// It is there: now the words, or the press.
    private func settle() {
        guard let step, !pointer.isFlying else { return }
        if isActing { return }
        if wantsToAct, let act = step.act, let target = step.target {
            guard !pointer.glide.isMoving else { return }  // on the thing first
            isActing = true
            pointer.say(nil)
            Task { await self.act(act, on: target, in: step) }
            return
        }
        switch example {
        case .looks: return
        case .goes(let round):
            guard !pointer.glide.isMoving else { return }  // where it begins first
            (example, isCircled) = (.draws(round), true)
            onCircle?((round, way))
            return pointer.draw(along: way, in: look.seconds.circles, now: now)
        case .draws(let round): return example = .drawn(round)  // and now beside it
        case .drawn, nil: break
        }
        reads = reads ?? now
        pointer.say(card(step))
    }

    private func act(_ act: Tour.Act, on target: Tour.Target, in step: Tour.Step) async {
        defer { isActing = false }
        pointer.click()
        onPress?(pointer.glide.current)
        try? await Task.sleep(for: .seconds(0.16))
        // They were quicker, and what was pressed twice would be closed again.
        guard self.step?.id == step.id, act.does == .type || world.facts == told else { return }
        hasActed = true
        switch act.does {
        case .press: world.press(target)
        case .type: await world.write(act.text ?? "", into: target)
        }
    }

    private func card(_ step: Tour.Step) -> GuideCard {
        let words = look.words
        guard !isMissing else { return GuideCard(id: "\(step.id)-missing", title: words.missing, press: words.go_on, later: words.stop) }
        let shows = step.act != nil && !hasActed, isEnd = isLast && step.waitsForAClick
        return GuideCard(id: step.id, title: step.title, text: step.body, note: isFirst ? tour?.by.map { words.by.replacingOccurrences(of: "{who}", with: $0) } : nil,
                         press: isEnd ? words.done : shows ? words.show : step.waitsForAClick || hasWaited ? words.go_on : nil, later: isEnd ? nil : words.stop,
                         keys: step.keys.map(world.keys) ?? [], held: step.keys == nil ? [] : down)
    }

    /// The one button on its card.
    func press() {
        guard let step else { return }
        if step.act != nil, !hasActed, !isMissing { isAsked = true } else { goesOn = true }
        _ = look(now: now)
    }
}
