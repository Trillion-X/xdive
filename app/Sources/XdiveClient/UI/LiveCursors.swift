import Combine
import CoreGraphics
import Foundation
import ScreenLookMacChrome
import XdiveCore

/// A cursor as it goes between computers that share a screen: only what anybody who looks at that screen may know. Never a
/// file, a command, a chat's title or a reason.
public struct SharedCursor: Equatable, Sendable {
    /// The same for as long as the cursor is there.
    public var id: String
    public var name: String
    /// The friend whose computer it comes from. None for one of this computer.
    public var whose: String?
    /// A person's own pointer. Otherwise it is an AI's.
    public var isPerson: Bool
    /// "#RRGGBB".
    public var colour: String
    /// In the points all screens of this computer share.
    public var tip: CGPoint
    public var state: ActorAvatarStatus
    /// What it does, in our own few words. May be empty.
    public var say: String
    /// It went away.
    public var gone: Bool

    public init(id: String, name: String, whose: String? = nil, isPerson: Bool = false, colour: String = "", tip: CGPoint,
                state: ActorAvatarStatus = .idle, say: String = "", gone: Bool = false) {
        self.id = id
        self.name = name
        self.whose = whose
        self.isPerson = isPerson
        self.colour = colour
        self.tip = tip
        self.state = state
        self.say = say
        self.gone = gone
    }
}

/// One cursor on the screen. The view of a cursor watches this alone, so nothing else is drawn again when it changes.
@MainActor
public final class LiveCursor: ObservableObject, Identifiable {
    /// Where it is now. Apart from the rest, because it changes with every frame of a flight.
    @MainActor
    public final class Place: ObservableObject {
        @Published public fileprivate(set) var tip: CGPoint
        @Published public fileprivate(set) var arm: StretchyArmGeometry?
        fileprivate var glide: CursorGlideState
        fileprivate var spring = StretchyArmSpringState()

        fileprivate init(_ tip: CGPoint) {
            self.tip = tip
            glide = CursorGlideState(initialPoint: tip)
        }
    }

    public nonisolated let id: String
    /// Which of the look's colours is theirs.
    public let colour: Int
    /// The friend whose computer it comes from. None for one of this computer.
    public let whose: String?
    /// A friend's own pointer. Otherwise it is an AI's.
    public let isPerson: Bool
    public let place: Place
    @Published public fileprivate(set) var actor: ActorSeen
    @Published public fileprivate(set) var status = ActorAvatarStatus.working
    @Published public fileprivate(set) var word: String
    /// Under the word: who works on the same file, or, while you rest on it, what exactly it does.
    @Published public fileprivate(set) var lines: [String] = []
    @Published public fileprivate(set) var open = false
    /// Its face lives: its eyes follow you and blink. Only for a moment after it said something new, and while you rest on it.
    @Published public fileprivate(set) var awake = false
    @Published public fileprivate(set) var onLeft: Bool
    /// False just after it came and just before it goes.
    @Published public fileprivate(set) var here = false
    /// One more for each thing it really did, for each real click, and once when it is done.
    @Published public fileprivate(set) var steps = 0
    @Published public fileprivate(set) var clicks = 0
    @Published public fileprivate(set) var nods = 0
    /// The card as it was last drawn.
    public var cardSize = CGSize.zero

    fileprivate let parent: String?
    fileprivate var wordSince: Double
    fileprivate var doneSince: Double?
    fileprivate var goodbye: Goodbye?
    fileprivate enum Goodbye { case onItsWay, since(Double) }
    /// The screen it is on. Only that screen draws it.
    public fileprivate(set) var screen: CGRect?
    /// It points at something: a click on its tip belongs to that thing, so only its card is touched.
    fileprivate var points = false

    fileprivate init(_ row: AIAtWork, actor: ActorSeen, friend: SharedCursor?, colour: Int, at tip: CGPoint, onLeft: Bool, now: Double) {
        id = row.id
        parent = row.parent
        word = row.say
        whose = friend?.whose
        isPerson = friend?.isPerson ?? false
        self.actor = actor
        self.colour = colour
        self.onLeft = onLeft
        wordSince = now
        place = Place(tip)
    }

    public var name: String { ActiveActors.shortName(for: actor.name) }
    var isMoving: Bool { place.glide.isMoving }

    /// The middle of what your pointer can meet: its card, and its arrow unless that shows you something.
    fileprivate func middles(_ look: CursorLook) -> [CGPoint] {
        [cardFrame(look), arrowFrame(look)].filter { !$0.isNull }.map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    /// The card, in the screen's points.
    public func cardFrame(_ look: CursorLook) -> CGRect {
        let size = cardSize == .zero ? CGSize(width: look.card.height, height: look.card.height) : cardSize
        return look.card(of: size, onLeft: onLeft).offsetBy(dx: place.tip.x, dy: place.tip.y)
    }

    private func arrowFrame(_ look: CursorLook) -> CGRect { points ? .null : look.arrow.offsetBy(dx: place.tip.x, dy: place.tip.y) }
    func covers(_ point: CGPoint, _ look: CursorLook) -> Bool { cardFrame(look).contains(point) || arrowFrame(look).contains(point) }
    /// What takes your click once you rest on it.
    func touchFrame(_ look: CursorLook) -> CGRect { cardFrame(look).union(arrowFrame(look)) }

    /// A new word opens the card for a while; words never change faster than they can be read.
    fileprivate func settle(said: String, held: Bool, resting: Bool, now: Double, _ seconds: CursorSecondsRows) {
        if said != word, now - wordSince >= seconds.betweenWords {
            word = said
            wordSince = now
        }
        let isNew = said != word || now - wordSince < seconds.word
        set(\.open, held || resting || isNew)
        set(\.awake, resting || isNew || status == .needsYou && now - wordSince < seconds.toYou)
    }

    /// Says nothing when nothing changed, so nothing is drawn again.
    fileprivate func set<Value: Equatable>(_ path: ReferenceWritableKeyPath<LiveCursor, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
}

/// Everybody's cursors. It is told who is at work (`hear`), who they are (`know`), where friends point (`show`) and, once a
/// frame, where your pointer is (`step`). Out come the cursors to draw, and what friends may see of them (`share`). No AI is
/// asked to do anything for it: a cursor follows real work.
@MainActor
public final class LiveCursors: ObservableObject {
    /// What you can do with a cursor.
    public enum Touch: Sendable { case write, everything }

    @Published public private(set) var shown: [LiveCursor] = []
    /// How many more there are, and where to say so.
    @Published public private(set) var more: More?
    public struct More: Equatable {
        public var count: Int
        public var spot: CursorPlaces.Spot
    }

    public private(set) var actors: [ActorSeen] = []
    public private(set) var connectedNames: Set<String> = []
    private var visible: [ActorSeen] = []
    public let visibility: AgentCursorVisibilityStore
    /// The lines that say exactly what one AI does. Asked only while you rest on its cursor.
    public var ask: ((String) async -> [String])?
    public var onTouch: ((LiveCursor, Touch) -> Void)?
    /// The cursor whose card you have open to talk to it: it holds still.
    public var talkingTo: (() -> String?)?
    /// While you share your screen: told of each cursor of this computer when it comes, moves, says something else and goes.
    /// At most once a frame, always the last place, never a friend's. Without it this costs nothing.
    public var share: ((SharedCursor) -> Void)? {
        didSet { shared = [:] }
    }
    private var shared: [String: SharedCursor] = [:]
    /// An arm from the edge of the screen to each cursor (Settings > pointer style).
    public var arms = false {
        didSet { if !arms { shown.forEach { $0.place.arm = nil } } }
    }

    private let look: CursorLook
    private let numbers: CursorPlaces.Numbers
    /// Looks at the screens and windows, and at what lies under some points. Without it somebody else says what there is (`saw`).
    private let see: (@Sendable ([CursorDesk.Screen], [CGPoint]) -> CursorDesk)?
    private let looker = DispatchQueue(label: "xdive.cursor-desk", qos: .userInitiated)

    private var rows: [AIAtWork] = []
    /// When each one's step began, on this app's own clock.
    private var began: [String: Double] = [:]
    private var desk = CursorDesk()
    private var programs: [Int32: Int32?] = [:]
    private var spots: [String: CursorPlaces.Spot] = [:]
    /// What each AI just clicked, and whether its cursor has been there.
    private struct Target { var point: CGPoint, at: Double, isReached = false }
    private var targets: [String: Target] = [:]
    /// The cursors that come from friends' computers, and when each last changed.
    private var friends: [String: (cursor: SharedCursor, at: Double)] = [:]
    private lazy var hexes = MacLook.current.cursorHexes
    /// A real click whose AI has not said yet that it uses the screen.
    private var unclaimed: (point: CGPoint, at: Double)?
    private var pointer = CGPoint.zero
    /// The cursor your pointer is on, since when, and why it leaves you alone for now.
    private var pointerOn: (id: String, since: Double, isLeftAlone: LeftAlone?)?
    private enum LeftAlone { case untilYouMove, untilYouAreAway }
    private var resting: String?
    private var lastStep = 0.0
    private var nextArrange = Double.infinity
    private var nextLook = 0.0
    private var isLooking = false
    /// When and about which points it last asked, and when it asked what it knows by now.
    private var lookedAt = 0.0
    private var asked: [CGPoint] = []
    private var knownSince = 0.0
    private var watching: AnyCancellable?

    public init(visibility: AgentCursorVisibilityStore = .shared, look: CursorLook = MacLook.current.rows(),
                see: (@Sendable ([CursorDesk.Screen], [CGPoint]) -> CursorDesk)? = CursorDesk.now) {
        self.visibility = visibility
        self.look = look
        self.see = see
        numbers = CursorPlaces.Numbers(look)
        watching = visibility.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.chooseVisible() }  // it says so before it changes
        }
    }

    // MARK: What it is told

    public func know(_ actors: [ActorSeen], connected: Set<String>) {
        guard actors != self.actors || connected != connectedNames else { return }
        self.actors = actors
        connectedNames = connected
        chooseVisible()
    }

    private func chooseVisible() {
        visible = ActiveActors.strip(from: actors, connectedNames: connectedNames).visible.filter { visibility.isCursorVisible(for: $0.id) }
        nextArrange = 0
    }

    /// The service's list, whole each time.
    public func hear(_ rows: [AIAtWork], now: Double = BuddyModel.now) {
        let before = Dictionary(self.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let clock = Date().timeIntervalSince1970
        began = Dictionary(rows.map { row in
            let same = before[row.id]?.since_ms == row.since_ms ? began[row.id] : nil
            return (row.id, same ?? now - max(0, clock - row.since_ms / 1000))
        }, uniquingKeysWith: { first, _ in first })
        self.rows = rows
        for row in rows {
            guard let last = before[row.id], last.since_ms != row.since_ms || last.say != row.say || last.state != row.state else { continue }
            if let cursor = cursor(row.id) {
                cursor.doneSince = row.isDone ? now : nil
                if row.isDone { cursor.nods += 1 } else { cursor.steps += 1 }
            }
            if resting == row.id { askAbout(row.id) }
            if let click = unclaimed, now - click.at < Self.claimSeconds, Self.usesTheScreen(row) { aim(row.id, at: click.point, now: now) }
        }
        arrange(now: now)
    }

    /// Something was really done at `point` on the screen: the cursor of whoever did it goes there.
    public func act(at point: CGPoint, now: Double = BuddyModel.now) {
        guard point.x.isFinite, point.y.isFinite else { return }
        if let row = rows.filter(Self.usesTheScreen).max(by: { $0.since_ms < $1.since_ms }) {
            aim(row.id, at: point, now: now)
            arrange(now: now)
        } else {
            unclaimed = (point, now)
        }
    }

    /// A cursor from a friend's computer as it is now: their own, or their AI's. `gone` takes it away.
    public func show(_ cursor: SharedCursor, now: Double = BuddyModel.now) {
        guard let whose = cursor.whose, cursor.tip.x.isFinite, cursor.tip.y.isFinite else { return }
        // Whose it is goes in front, so nobody can move an AI of yours by using its id.
        let id = "\(whose)/\(cursor.id)", before = friends[id]?.cursor
        guard before != cursor else { return }
        friends[id] = cursor.gone ? nil : (cursor, now)
        self.cursor(id)?.place.glide.follow(to: cursor.tip, behind: look.motion.follow.hand)
        var moved = before
        moved?.tip = cursor.tip
        if moved != cursor { nextArrange = 0 }  // more than its place changed
    }

    /// A friend left, or you stopped sharing: their cursor and their AIs' go. Without a name, everybody's.
    public func forget(_ whose: String? = nil) {
        friends = friends.filter { whose != nil && $0.value.cursor.whose != whose }
        nextArrange = 0
    }

    /// Once a frame. Costs nothing while nobody works. `pressed`: a mouse button is down, so you are dragging something.
    public func step(pointer: CGPoint, pressed: Bool = false, now: Double = BuddyModel.now) {
        let passed = lastStep == 0 ? 1.0 / 60 : min(0.05, now - lastStep), isStill = pointer == self.pointer
        lastStep = now
        self.pointer = pointer
        lookAround(now: now)
        if now >= nextArrange { arrange(now: now) }
        for cursor in shown { move(cursor, by: passed, now: now) }
        rest(isStill: isStill, pressed: pressed, now: now)
        if let share { tellFriends(share) }
    }

    private func tellFriends(_ share: (SharedCursor) -> Void) {
        var now: [String: SharedCursor] = [:]
        for cursor in shown where cursor.whose == nil && cursor.here {
            now[cursor.id] = SharedCursor(id: cursor.id, name: ActiveActors.nameForFriends(cursor.actor), colour: hexes[cursor.colour],
                                          tip: cursor.place.tip, state: cursor.status, say: cursor.word)
        }
        for (id, cursor) in now where shared[id] != cursor { share(cursor) }
        for (id, var cursor) in shared where now[id] == nil {
            cursor.gone = true
            share(cursor)
        }
        shared = now
    }

    /// The part of the screen that takes your click now, if any: the cursor you rest on. Everything else lets it through, and so
    /// does a friend's cursor: there is no way yet to write to a friend from here.
    public var takesClicks: CGRect? {
        resting.flatMap(cursor).flatMap { $0.whose == nil ? $0.touchFrame(look) : nil }
    }

    // MARK: Who has a cursor

    private struct Working {
        let row: AIAtWork
        let actor: ActorSeen
        let since: Double
        var friend: SharedCursor?
    }

    private func working(now: Double) -> [Working] {
        guard !visible.isEmpty || !friends.isEmpty else { return [] }
        var taken = Set<String>()
        var out: [Working] = rows.compactMap { row in
            // One that is done only stays to say so.
            if row.isDone, cursor(row.id)?.doneSince.map({ now - $0 >= look.seconds.done }) ?? true { return nil }
            guard let actor = visible.first(where: row.isWork), taken.insert(actor.id).inserted else { return nil }
            return Working(row: row, actor: actor, since: began[row.id] ?? now)
        }
        // One whose program leaves no trace has a cursor while it speaks.
        for actor in visible where actor.speaking && !taken.contains(actor.id) {
            let since = cursor(actor.id)?.wordSince ?? now
            out.append(Working(row: AIAtWork(id: actor.id, kind: "speak", say: "Speaking"), actor: actor, since: since))
        }
        for (id, friend) in friends where visibility.isCursorVisible(for: id) {
            let actor = ActorSeen(id: id, name: friend.cursor.name, voice: nil, working_on: nil, speaking: friend.cursor.state == .speaking)
            out.append(Working(row: AIAtWork(id: id, kind: "friend", say: friend.cursor.say), actor: actor, since: friend.at, friend: friend.cursor))
        }
        return out
    }

    private func arrange(now: Double) {
        let working = working(now: now)
        let held = [resting, talkingTo?().flatMap { id in shown.first { $0.actor.id == id }?.id }]
        targets = targets.filter { now - $0.value.at < look.seconds.target }
        let people = working.map { one in
            let target = targets[one.row.id]
            return CursorPlaces.Someone(
                id: one.row.id, needsYou: one.row.needsYou, since: max(one.since, target?.at ?? one.since),
                pointsAt: one.friend?.tip ?? (held.contains(one.row.id) ? cursor(one.row.id)?.place.tip : target?.point),
                isHand: one.friend?.isPerson == true,
                home: CursorPlaces.Home(pid: one.row.pid.flatMap(program), owners: one.row.windows ?? [])
            )
        }
        let answer = CursorPlaces.place(people, screens: desk.free(for: people.map(\.home)), windows: desk.windows, controls: desk.controls,
                                        pointer: pointer, before: spots, now: now, numbers)
        let byID = Dictionary(working.map { ($0.row.id, $0) }, uniquingKeysWith: { first, _ in first })
        var colours = Set(shown.map(\.colour))
        var next: [LiveCursor] = answer.order.compactMap { id in
            guard let one = byID[id], let spot = answer.spots[id] else { return nil }
            let cursor = cursor(id) ?? arrive(one, at: spot, colours: &colours, now: now)
            cursor.points = one.friend != nil || targets[id] != nil
            send(cursor, to: spot, held: held.contains(id), now: now)
            let others = one.row.same.map { same in answer.order.compactMap { byID[$0] }.filter { $0.row.same == same && $0.row.id != id } } ?? []
            tell(cursor, about: one, others: others, now: now)
            return cursor
        }
        next += shown.filter { answer.spots[$0.id] == nil && isStillLeaving($0, now: now) }
        spots = answer.spots
        if next.map(\.id) != shown.map(\.id) { shown = next }
        let more = answer.moreAt.map { More(count: answer.more, spot: $0) }
        if more != self.more { self.more = more }
        // Words close, visits end and cursors leave after a time, so while there is anybody it looks again soon.
        nextArrange = shown.isEmpty && working.isEmpty ? .infinity : now + 0.1
    }

    private func arrive(_ one: Working, at spot: CursorPlaces.Spot, colours: inout Set<Int>, now: Double) -> LiveCursor {
        // A helper comes out of the AI that asked for it.
        let from = one.row.parent.flatMap(cursor)?.place.tip ?? spot.tip
        // A friend has the colour they have on their own screen, unless somebody here has it.
        let theirs = one.friend.flatMap { hexes.firstIndex(of: $0.colour.uppercased()) }
        let colour = theirs.flatMap { colours.contains($0) ? nil : $0 } ?? look.colour(for: one.actor.id, taken: colours)
        colours.insert(colour)
        return LiveCursor(one.row, actor: one.actor, friend: one.friend, colour: colour, at: from, onLeft: spot.cardOnLeft, now: now)
    }

    private func tell(_ cursor: LiveCursor, about one: Working, others: [Working], now: Double) {
        cursor.goodbye = nil
        cursor.set(\.here, cursor.screen != nil)  // drawn once before it is here, so you see it come
        cursor.set(\.actor, one.actor)
        cursor.set(\.status, one.friend?.state ?? (one.actor.speaking ? .speaking : one.row.needsYou ? .needsYou : one.row.isWorking ? .working : .idle))
        if resting != cursor.id {
            cursor.set(\.lines, others.first.map { ["Same file as \(ActiveActors.shortName(for: $0.actor.name))"] } ?? [])
        }
        // A person's name is always there: that is how you know who points.
        let held = !one.row.isWorking || !others.isEmpty || cursor.isPerson
        cursor.settle(said: one.row.say, held: held, resting: resting == cursor.id, now: now, look.seconds)
    }

    private func isStillLeaving(_ cursor: LiveCursor, now: Double) -> Bool {
        if resting == cursor.id { resting = nil }
        if cursor.goodbye == nil {
            // A helper goes back into the AI that asked for it.
            if let home = cursor.parent.flatMap(self.cursor) { cursor.place.glide.glide(to: home.place.tip, at: now) }
            cursor.goodbye = .onItsWay
        }
        if cursor.isMoving { return true }
        if case .since(let landed) = cursor.goodbye { return now - landed < Self.goodbyeSeconds }
        cursor.goodbye = .since(now)
        cursor.set(\.here, false)
        return true
    }

    // MARK: Moving

    private func aim(_ id: String, at point: CGPoint, now: Double) {
        unclaimed = nil
        targets[id] = Target(point: point, at: now)
    }

    private func send(_ cursor: LiveCursor, to spot: CursorPlaces.Spot, held: Bool, now: Double) {
        guard !held else { return }
        cursor.set(\.onLeft, spot.cardOnLeft)
        if cursor.whose != nil { return cursor.place.glide.follow(to: spot.tip, behind: look.motion.follow.hand) }
        if case .window(let window, _)? = spots[cursor.id]?.reason, case .window(window, _) = spot.reason {
            cursor.place.glide.follow(to: spot.tip, behind: look.motion.follow.window)  // its window moved, or it makes room for you
        } else {
            cursor.place.glide.glide(to: spot.tip, at: now)
        }
    }

    private func move(_ cursor: LiveCursor, by passed: Double, now: Double) {
        let place = cursor.place
        if place.glide.isMoving { place.glide.advance(dt: passed, now: now) }
        // With Reduce Motion it is there at once, without having moved.
        if place.tip != place.glide.current { place.tip = place.glide.current }
        if !place.glide.isMoving, let target = targets[cursor.id], !target.isReached, target.point == place.tip {
            targets[cursor.id]?.isReached = true
            cursor.steps += 1
            cursor.clicks += 1
            place.spring.triggerPoke()
        }
        let screen = desk.screens.first { $0.bounds.contains(place.tip) }?.bounds ?? cursor.screen
        if screen != cursor.screen {
            cursor.screen = screen
            objectWillChange.send()  // another screen draws it now
        }
        if arms, let screen {
            let arm = place.spring.advance(target: place.tip, in: screen, dt: passed)
            if place.arm != arm { place.arm = arm }
        }
    }

    // MARK: Resting on one

    /// You rest on a cursor once you went to it and stayed. One that comes to you waits until you move, and one you clicked
    /// through or dragged something over leaves you alone until your pointer has been away.
    private func rest(isStill: Bool, pressed: Bool, now: Double) {
        let under = shown.last { $0.here && $0.covers(pointer, look) }
        if under?.id != pointerOn?.id { pointerOn = under.map { ($0.id, now, isStill ? .untilYouMove : nil) } }
        if pressed, resting == nil { pointerOn?.isLeftAlone = .untilYouAreAway }
        if !isStill, let on = pointerOn, on.isLeftAlone == .untilYouMove { pointerOn = (on.id, now, nil) }
        if let under, isForTheApp(under) { pointerOn?.since = now }
        let rests = under.flatMap { $0.id == resting || opens($0, now: now) ? $0.id : nil }
        guard rests != resting else { return }
        resting = rests
        arrange(now: now)
        if let rests { askAbout(rests) }
    }

    /// The app comes first. A cursor that stands on something you can press has made room by the time this is known. Where it
    /// could not, a click on its arrow is the app's. Only a rest on its card opens it, so you see whose your click will be.
    private func isForTheApp(_ cursor: LiveCursor) -> Bool {
        !cursor.cardFrame(look).contains(pointer) && desk.controls.contains { $0.contains(pointer) }
    }

    private func opens(_ cursor: LiveCursor, now: Double) -> Bool {
        guard let on = pointerOn, on.isLeftAlone == nil, now - on.since >= look.seconds.rest, !cursor.isMoving else { return false }
        return see == nil || knownSince >= on.since
    }

    private func askAbout(_ id: String) {
        guard let ask, friends[id] == nil else { return }
        Task { [weak self] in
            let lines = await ask(id)
            guard let self, self.resting == id else { return }
            self.cursor(id)?.set(\.lines, lines)
        }
    }

    // MARK: Looking around

    private func lookAround(now: Double) {
        guard let see, !isLooking else { return }
        let near = pointsNearYou()
        guard now >= nextLook || !near.isEmpty && near != asked && now >= lookedAt + Self.askEvery else { return }
        guard !shown.isEmpty || !friends.isEmpty || rows.contains(where: { visible.contains(where: $0.isWork) }) || visible.contains(where: \.speaking) else {
            nextLook = now + Self.lookEvery
            return
        }
        (isLooking, lookedAt, asked) = (true, now, near)
        // What it found is asked again, so it is true as long as it counts: while your pointer is near.
        let points = near.isEmpty ? [] : near + desk.controls.prefix(Self.controlsAsked).map { CGPoint(x: $0.midX, y: $0.midY) }
        let screens = CursorDesk.screensNow()
        looker.async {
            let desk = see(screens, points)
            DispatchQueue.main.async { [weak self] in self?.saw(desk, now: BuddyModel.now) }
        }
    }

    /// What lies under a cursor counts once your pointer comes near it: under its middles, and where your pointer is on it.
    private func pointsNearYou() -> [CGPoint] {
        shown.filter { $0.here && $0.whose == nil }.flatMap { cursor -> [CGPoint] in
            guard cursor.touchFrame(look).insetBy(dx: -numbers.clear, dy: -numbers.clear).contains(pointer) else { return [] }
            return cursor.middles(look) + (cursor.covers(pointer, look) ? [pointer] : [])
        }
    }

    func saw(_ new: CursorDesk, now: Double) {
        (isLooking, knownSince) = (false, lookedAt)
        let before = Dictionary(desk.windows.map { ($0.id, $0.frame) }, uniquingKeysWith: { first, _ in first })
        let moves = new.windows.contains { window in before[window.id].map { $0 != window.frame } ?? false }
        nextLook = now + (moves ? Self.lookWhileMoving : Self.lookEvery)
        guard new != desk else { return }
        if Set(new.windows.map(\.pid)) != Set(desk.windows.map(\.pid)) { programs = [:] }
        desk = new
        arrange(now: now)
    }

    private func program(of pid: Int32) -> Int32? {
        if let known = programs[pid] { return known }
        let found = CursorDesk.program(of: pid, among: Set(desk.windows.map(\.pid)))
        programs[pid] = found
        return found
    }

    private func cursor(_ id: String) -> LiveCursor? { shown.first { $0.id == id } }

    private static func usesTheScreen(_ row: AIAtWork) -> Bool { ["screen", "point", "draw"].contains(row.kind) }
    /// How long after a click its AI may still say that it was the one: the list comes once a second.
    private static let claimSeconds = 2.5
    private static let goodbyeSeconds = 0.4
    private static let lookEvery = 0.5
    private static let lookWhileMoving = 0.05
    /// How soon it asks again while your pointer moves beside a cursor. Well under `seconds.rest`, so it knows in time.
    private static let askEvery = 0.08
    private static let controlsAsked = 12
}

extension CursorPlaces.Numbers {
    init(_ look: CursorLook) {
        let (card, place, seconds) = (look.card, look.place, look.seconds)
        self.init(most: place.most, pointer: look.arrow.size, card: CGSize(width: card.maxWidth, height: card.height),
                  cardOffset: CGSize(width: card.x, height: card.y), fromTop: place.fromTop, step: place.step, fromBottom: place.fromBottom,
                  inside: place.inside, outside: place.outside, clear: place.clear, toYou: CGSize(width: place.toYouX, height: place.toYouY),
                  toYouSeconds: seconds.toYou, yieldSeconds: seconds.yield)
    }
}
