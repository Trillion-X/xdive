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
    /// The last thing it did on the screen (a word of `cursor.json`'s `moves`), and a new number for each.
    public var did: Did?
    public struct Did: Equatable, Sendable {
        public var what: String
        public var run: Int
    }
    /// It went away.
    public var gone: Bool

    public init(id: String, name: String, whose: String? = nil, isPerson: Bool = false, colour: String = "", tip: CGPoint,
                state: ActorAvatarStatus = .idle, say: String = "", did: Did? = nil, gone: Bool = false) {
        self.id = id
        self.name = name
        self.whose = whose
        self.isPerson = isPerson
        self.colour = colour
        self.tip = tip
        self.state = state
        self.say = say
        self.did = did
        self.gone = gone
    }
}

/// One cursor on the screen. The view of a cursor watches this alone, so nothing else is drawn again when it changes.
@MainActor
public final class LiveCursor: ObservableObject, Identifiable {
    /// Where it is now. Apart from the rest, because it changes with every frame of a flight.
    @MainActor
    public final class Place: ObservableObject {
        @Published var contact: CursorContact?
        @Published public fileprivate(set) var tip: CGPoint
        @Published public fileprivate(set) var arm: StretchyArmGeometry?
        /// Somebody pulls at its arrow: from its tip to where they hold it.
        @Published public fileprivate(set) var pull = CGVector.zero
        var isFlying: Bool { glide.isFlying }
        /// It has just opened a menu, or does something in one.
        fileprivate var worksInMenus = false
        /// Then it stands over the one it points into. At the corner that came out of its click it does so, too.
        func isOver(_ menu: CGRect) -> Bool { worksInMenus && menu.insetBy(dx: -8, dy: -8).contains(tip) }
        /// A button on a drawing lies under it, so it isn't seen for as long as that button is there.
        @Published fileprivate(set) var givesWay = false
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
    /// The program it works in, as its windows are called.
    @Published public fileprivate(set) var app: String?
    @Published public fileprivate(set) var status = ActorAvatarStatus.working
    @Published public fileprivate(set) var word: String
    /// What it said just now, until you had time to read it.
    @Published public fileprivate(set) var says: String?
    /// When it said that. The same words can come again.
    public fileprivate(set) var saidAt: Double?
    /// Under the word: who works on the same file, or, while you rest on it, what exactly it does.
    @Published public fileprivate(set) var lines: [String] = []
    /// What it did before, the newest first.
    @Published public fileprivate(set) var past: [String] = []
    @Published public fileprivate(set) var open = false
    /// What of it you want to see, and how big.
    @Published public fileprivate(set) var parts = LiveCursors.usualParts
    @Published public fileprivate(set) var size = 1.0
    /// Its face lives: its eyes follow you and blink. Only for a moment after it said something new, and while you rest on it.
    @Published public fileprivate(set) var awake = false
    @Published public fileprivate(set) var onLeft: Bool
    /// False just after it came and just before it goes.
    @Published public fileprivate(set) var here = false
    /// What its arrow and its face do now, and one more for each real click.
    @Published public fileprivate(set) var arrow: MotionCall?
    @Published public fileprivate(set) var face: MotionCall?
    @Published public fileprivate(set) var clicks = 0
    @Published private(set) var gesture = 0
    @Published fileprivate(set) var acting = false
    fileprivate func endPress() {
        if let aside, word == aside.word { word = work }
        aside = nil
        guard clicks > 0 else { return }
        gesture += 1
        arrow = nil
    }
    /// The card as it was last drawn.
    @Published public var cardSize = CGSize.zero
    /// How far it stands above its usual place, and sideways so the card stays on screen at every edge.
    @Published public fileprivate(set) var up = 0.0
    @Published public fileprivate(set) var over = 0.0
    public struct NoticeFrames: Equatable {
        public var details: CGRect = .zero
        public var close: CGRect = .zero
        public var button: CGRect = .zero

        public init(details: CGRect = .zero, close: CGRect = .zero, button: CGRect = .zero) {
            self.details = details
            self.close = close
            self.button = button
        }
    }

    public enum NoticeHit: Equatable, Sendable { case details, close, button }

    @Published public internal(set) var isHearing = false
    @Published public internal(set) var hasNotice = false
    @Published public var noticeDetailsOpen = false
    /// When it last changed its place. An AI moves its own cursor, and could bring a button under a click that was meant for something else.
    var movedAt = -Double.infinity
    @Published fileprivate(set) var offersQuiet = false
    @Published fileprivate(set) var quiet = false
    var hearsActionInCard: CGRect?
    public var noticeFramesInCard = NoticeFrames()
    fileprivate var noticeIdentity: String?

    /// Stop or Talk button on this cursor when it carries the listening strip.
    var hearsActionFrame: CGRect? {
        guard isHearing else { return nil }
        let card = cardFrame(MacLook.current.rows())
        guard !card.isNull else { return nil }
        if let local = hearsActionInCard { return local.offsetBy(dx: card.minX, dy: card.minY) }
        return CGRect(x: card.maxX - 52, y: card.minY + 3, width: 46, height: 24)
    }

    /// One interactive control of a notice standing on this cursor's card, in global screen points.
    public func noticeFrame(_ part: NoticeHit) -> CGRect? {
        guard hasNotice else { return nil }
        let card = cardFrame(MacLook.current.rows())
        guard !card.isNull else { return nil }
        let local: CGRect = switch part {
        case .details: noticeFramesInCard.details
        case .close: noticeFramesInCard.close
        case .button: noticeFramesInCard.button
        }
        guard !local.isEmpty else { return nil }
        return local.offsetBy(dx: card.minX, dy: card.minY)
    }

    func noticeHit(at point: CGPoint) -> NoticeHit? {
        guard hasNotice else { return nil }
        for part in [NoticeHit.button, .close, .details] {
            if noticeFrame(part)?.contains(point) == true { return part }
        }
        return nil
    }

    var pointerFrame: CGRect {
        guard parts.contains(.arrow) else { return .null }
        return MacLook.current.rows(CursorLook.self).sized(size).arrow.offsetBy(dx: place.tip.x, dy: place.tip.y)
    }

    var nameFrame: CGRect {
        let card = cardFrame(MacLook.current.rows())
        return card.isNull ? pointerFrame : card
    }

    /// The same rectangle draws the control and takes the click. Keep its near edge against the name.
    var quietFrame: CGRect? {
        guard whose == nil, offersQuiet || quiet else { return nil }
        let card = nameFrame, side = MacLook.current.rows(IconButtonLook.self).sizes.large.height
        var frame = CGRect(x: onLeft ? card.minX - side : card.maxX, y: card.midY - side / 2, width: side, height: side)
        if let screen, !screen.contains(frame) {
            frame.origin.x = min(max(screen.minX, onLeft ? card.minX : card.maxX - side), screen.maxX - side)
            frame.origin.y = card.minY >= screen.minY + side ? card.minY - side : card.maxY
        }
        return frame
    }

    fileprivate let parent: String?
    fileprivate var wordSince: Double
    /// What its work is called now, and what it was before with when that ended.
    fileprivate var work: String
    fileprivate var before: [(word: String, until: Double)] = []
    /// A word of its own that comes before what its work says, for a moment: "Clicking".
    fileprivate var aside: (word: String, until: Double)?
    private var last: (did: SharedCursor.Did, at: Double)?
    fileprivate var runs = 0
    fileprivate var nextMove = 0.0
    fileprivate var doneSince: Double?
    fileprivate var goodbye: Goodbye?
    var isLeaving: Bool { goodbye != nil }
    fileprivate enum Goodbye { case onItsWay, since(Double) }
    /// The screen it is on. Only that screen draws it.
    public fileprivate(set) var screen: CGRect?
    /// It points at something: a click on its tip belongs to that thing, so only its card is touched.
    fileprivate var points = false

    fileprivate init(_ row: AIAtWork, actor: ActorSeen, friend: SharedCursor?, colour: Int, at tip: CGPoint, onLeft: Bool, now: Double) {
        id = row.id
        parent = row.parent
        word = row.say
        work = row.say
        whose = friend?.whose
        isPerson = friend?.isPerson ?? false
        self.actor = actor
        self.colour = colour
        self.onLeft = onLeft
        wordSince = now
        place = Place(tip)
    }

    public var name: String { ActiveActors.shortName(for: actor.name) }

    var displayedLines: [String] { status == .needsYou ? [] : lines }
    var displayedPast: [String] { status == .needsYou ? [] : past }

    /// Only the local card reads the person's question. Shared cursors still send the service's public word.
    var displayedWord: String? {
        if status == .needsYou { return ActiveActors.activityLine(for: actor, needsAttention: true) }
        if status == .speaking { return "Speaking" }
        if let result = actor.activity?.outcome { return result }
        return word.isEmpty ? nil : word
    }
    /// What you choose for this one is kept under it.
    var key: String { CursorSettings.key(actor.lastingKey) }
    var isMoving: Bool { place.glide.isMoving }

    /// It does this once. What it can't show with a face it shows with its arrow, and the other way round.
    fileprivate func play(_ move: CursorMoveRows, _ motion: String?, isMirrored: Bool = false) {
        if let motion, motion != LiveCursors.noMotion {
            runs += 1
            let call = MotionCall(motion, much: motion == move.move ? move.much ?? 1 : 1, isMirrored: isMirrored, run: runs)
            if move.of != .face && parts.contains(.arrow) || !parts.contains(.face) { arrow = call }
            if move.of != .arrow && parts.contains(.face) || !parts.contains(.arrow) { face = call }
        }
        if move.ring == true { clicks += 1 }
    }

    /// It did that on the screen. Friends hear of it for a moment only, so nobody who comes later sees an old wave.
    fileprivate func does(_ did: SharedCursor.Did, now: Double) { last = (did, now) }
    fileprivate func did(now: Double) -> SharedCursor.Did? { last.flatMap { now - $0.at < 3 ? $0.did : nil } }

    /// The middle of what your pointer can meet: its card, and its arrow unless that shows you something.
    fileprivate func middles(_ look: CursorLook) -> [CGPoint] {
        [cardFrame(look), arrowFrame(look)].filter { !$0.isNull }.map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    /// The card, in the screen's points. Closed it is the face, or nothing.
    public func cardFrame(_ look: CursorLook) -> CGRect {
        guard open || parts.contains(.face) || parts.contains(.name) else { return .null }
        let look = look.sized(size), closed = CGSize(width: look.card.height, height: look.card.height)
        return look.card(of: cardSize == .zero ? closed : cardSize, onLeft: onLeft, hasArrow: parts.contains(.arrow))
            .offsetBy(dx: place.tip.x + over, dy: place.tip.y - up)
    }

    func staysOnTheScreen(_ look: CursorLook) {
        guard open && (says != nil || isHearing || hasNotice), let screen else {
            set(\.up, 0)
            set(\.over, 0)
            return
        }
        let inset = look.place.outside
        let sized = look.sized(size)
        let measured = cardSize == .zero ? CGSize(width: isHearing ? HearingBar.cursorWidth : hasNotice ? sized.card.maxWidth : sized.card.height, height: sized.card.height) : cardSize
        let base = sized.card(of: measured, onLeft: onLeft, hasArrow: parts.contains(.arrow)).offsetBy(dx: place.tip.x, dy: place.tip.y)
        let lift = max(0, Double(base.maxY) + inset - Double(screen.maxY))
        let clampedUp = min(lift, max(0, Double(base.minY) - (Double(screen.minY) + inset)))
        var shift = 0.0
        if Double(base.maxX) + inset > Double(screen.maxX) { shift = Double(screen.maxX) - inset - Double(base.maxX) }
        if Double(base.minX) + shift < Double(screen.minX) + inset { shift = Double(screen.minX) + inset - Double(base.minX) }
        set(\.up, clampedUp)
        set(\.over, shift)
    }

    private func arrowFrame(_ look: CursorLook) -> CGRect {
        points || !parts.contains(.arrow) ? .null : look.sized(size).arrow.offsetBy(dx: place.tip.x, dy: place.tip.y)
    }
    /// What you see of the card: the face stands on its own and reaches out of it.
    fileprivate func seenCard(_ look: CursorLook) -> CGRect {
        let card = look.sized(size).card, out = card.figure.longest / 2 + card.figure.callingEdge - card.height / 2
        return parts.contains(.face) && out > 0 ? cardFrame(look).insetBy(dx: -out, dy: -out) : cardFrame(look)
    }
    func covers(_ point: CGPoint, _ look: CursorLook) -> Bool { quietFrame?.contains(point) == true || seenCard(look).contains(point) || arrowFrame(look).contains(point) }
    /// What takes your click once you rest on it.
    public func touchFrame(_ look: CursorLook) -> CGRect { seenCard(look).union(arrowFrame(look)).union(quietFrame ?? .null) }

    /// What it says now. A new word opens the card for a while; words never change faster than they can be read. True: it has
    /// taken up something else, and has just said so.
    fileprivate func settle(_ row: AIAtWork, held: Bool, resting: Bool, isSeen: Bool, now: Double, _ seconds: CursorSecondsRows) -> Bool {
        if let aside, now >= aside.until { self.aside = nil }
        let said = aside?.word ?? row.say
        if said != word, now - wordSince >= seconds.betweenWords {
            word = said
            wordSince = now
        }
        let isElse = aside == nil && word == row.say && work != row.say
        if isElse {
            if !work.isEmpty { before = Array(([(work, now)] + before).prefix(3)) }
            work = row.say
        }
        let isNew = said != word || now - wordSince < seconds.word || says != nil
        set(\.open, isHearing || hasNotice || parts.contains(.words) || resting || parts.contains(.news) && (held || isNew || status == .speaking || status == .needsYou))
        set(\.awake, isSeen && (resting || isNew || status == .speaking || status == .needsYou && now - wordSince < seconds.toYou))
        set(\.past, resting || parts.contains(.past) ? before.map { "\($0.word) · \(Self.ago(now - $0.until))" } : [])
        return isElse
    }

    private static func ago(_ seconds: Double) -> String {
        let seconds = Int(seconds)
        return seconds < 10 ? "just now" : seconds < 60 ? "\(seconds / 10 * 10) s ago" : seconds < 3600 ? "\(seconds / 60) min ago" : "\(seconds / 3600) h ago"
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
    public enum Touch: Sendable { case write, character, everything }
    public static let usualParts: Set<CursorSettings.Part> = [.arrow, .face, .news]
    /// Instead of the name of a motion: it holds still.
    public static let noMotion = "none"

    @Published public private(set) var shown: [LiveCursor] = []
    /// What your own pointer goes by while something gives it a cursor (`you`). That one is exactly on your pointer and only an
    /// arrow, unless something is chosen for this name. It takes no place and no click, and no friend sees it until it does
    /// something for them (`yours(does:)`). Nil: none.
    public var yours: String? {
        didSet {
            guard yours != oldValue else { return }
            (isYoursSeen, yoursAt) = (false, nil)
            guard let yours else {
                if let you, you.place.tip != pointer { you.place.glide.glide(to: pointer, at: lastStep) }
                you?.place.pull = .zero
                you?.goodbye = .onItsWay
                return
            }
            let actor = ActorSeen(id: yours, name: yours, voice: nil, working_on: nil, speaking: false)
            you = LiveCursor(AIAtWork(id: "you", say: ""), actor: actor, friend: nil, colour: colour(for: yours, besides: shown), at: pointer, onLeft: false, now: lastStep)
            nextLook = 0
        }
    }
    @Published public private(set) var you: LiveCursor?
    /// Friends see it, with your face, and where it is while it isn't on your pointer.
    private var isYoursSeen = false, yoursAt: CGPoint?
    /// Everybody's, and yours on top.
    var all: [LiveCursor] { shown + [you].compactMap { $0 } }
    /// The screen you stepped back from. Its cursors are on its picture in the room meanwhile, and don't take your clicks.
    @Published public var away: CGRect?
    /// How many more there are, and where to say so.
    @Published public private(set) var more: More?
    public struct More: Equatable {
        public var count: Int
        public var spot: CursorPlaces.Spot
    }

    public private(set) var actors: [ActorSeen] = []
    /// Who is here has changed, or is about to.
    let knows = PassthroughSubject<Void, Never>()
    /// What everybody put on the screen.
    weak var things: WhoseThings?
    public private(set) var connectedNames: Set<String> = []
    /// A line that stays for a moment after you changed something, and takes it back when you press it.
    @Published public private(set) var note: Note?
    public struct Note: Equatable {
        public var words: String
        public var tip: CGPoint
        /// Nil: it waits until you are there.
        fileprivate var until: Double?
        fileprivate var before: [String: CursorSettings.Choice]
        /// What can't be taken back, so it waits until the line is gone.
        fileprivate var then: (() -> Void)?
        fileprivate(set) var size = CGSize.zero
        public static func == (a: Note, b: Note) -> Bool { a.words == b.words && a.tip == b.tip && a.until == b.until }
    }

    private(set) var seen: [ActorSeen] = []
    public let settings: CursorSettings
    var audio = ActorAudioPreferencesStore.shared

    func toggleVoice(_ cursor: LiveCursor) {
        audio.toggleVoice(cursor.actor)
        cursor.quiet = audio.levels(for: cursor.actor.id).isVoiceEffectivelyMuted
    }
    /// The groups somebody is in, by their ids.
    public var groups: ((ActorSeen) -> [String])?
    /// The lines that say exactly what one AI does. Asked only while you rest on its cursor.
    public var ask: ((String) async -> [String])?
    public var onTouch: ((LiveCursor, Touch) -> Void)?
    /// For how long you have touched nothing. After five minutes nobody is there to see a face blink, so they all hold still.
    var untouched: () -> Double = { CGEventType(rawValue: ~0).map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) } ?? 0 }
    private static let awayAfter = 300.0
    /// You want to see everybody at once.
    public var onEverybody: (() -> Void)?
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

    let look: CursorLook
    private let numbers: CursorPlaces.Numbers
    /// Looks at the screens and windows, and at what lies under some points. Without it somebody else says what there is (`saw`).
    private let see: (@Sendable ([CursorDesk.Screen], [CGPoint]) -> CursorDesk)?
    private let looker = DispatchQueue(label: "xdive.cursor-desk", qos: .userInitiated)

    private var rows: [AIAtWork] = []
    // Outlives the cursor, including a change of window or a trip off screen.
    private var lastQuestion: [String: MotionCall] = [:]
    /// When each one's step began, on this app's own clock.
    private var began: [String: Double] = [:]
    private var desk = CursorDesk()
    /// The menus that are open, and since when. Everything here lies under them, as a window does.
    @Published private(set) var menus: [CGRect] = []
    /// The buttons that stand on a drawing now, "Take it off" and what follows it. An AI is often still at what it draws.
    public var inkButtons: [CGRect] = []
    private var menusSince = 0.0, menuOpensAt = -Double.infinity
    private var programs: [Int32: Int32?] = [:]
    private var spots: [String: CursorPlaces.Spot] = [:]
    /// Where each AI last did something on the screen, and what its cursor still has to do there.
    private struct Target { var point: CGPoint?, at: Double, acting = false, waiting: CGPoint? = nil, onArrival: String? = nil }
    private var targets: [String: Target] = [:]
    /// What each said, until you had time to read it. `stood`: how long it has been there to read.
    private typealias Said = (words: String, since: Double, stood: Double)
    private var says: [String: Said] = [:]
    /// Whom you are asked to click, so that one is there though it has nothing to do, and whether it holds still for that.
    private var kept: String?, isStill = false
    /// They hear you. So you see them for as long as that lasts, though they have nothing to do, and though you've hidden everybody. One you've
    /// hidden by itself stays away.
    public var hear: [String] = [] { didSet { if hear != oldValue { nextArrange = 0 } } }
    private var hearing: Set<String> = []
    /// Visible cursors currently carrying the listening strip (synced from `OverlayController`).
    public var hearingCursorIDs: Set<String> = [] {
        didSet {
            guard hearingCursorIDs != oldValue else { return }
            for cursor in shown {
                let on = hearingCursorIDs.contains(cursor.id)
                cursor.set(\.isHearing, on)
                if !on { cursor.hearsActionInCard = nil }
            }
            nextArrange = 0
        }
    }
    /// The visible cursor currently carrying the front notice (synced from `OverlayController`).
    public private(set) var noticeCursorID: String?
    private(set) var noticeIdentity: String?
    /// Optional visibility predicate (e.g. another desktop / hidden screen in tests).
    public var isScreenVisible: ((CGRect) -> Bool)?
    /// Pressed Stop or Talk on a hearing cursor's strip.
    public var onHearsAction: (() -> Void)?
    /// Pressed a notice button on a cursor card (`true` = primary button, `false` = close button).
    public var onNoticeAction: ((Bool) -> Void)?

    func setNotice(cursorID: String?, identity: String?) {
        guard noticeCursorID != cursorID || noticeIdentity != identity else { return }
        noticeCursorID = cursorID
        noticeIdentity = identity
        for cursor in shown {
            let on = cursor.id == cursorID
            cursor.set(\.hasNotice, on)
            if !on || cursor.noticeIdentity != identity {
                cursor.noticeFramesInCard = .init()
                cursor.set(\.noticeDetailsOpen, false)
            }
            cursor.noticeIdentity = on ? identity : nil
        }
        nextArrange = 0
    }
    /// Who looks at something with you, and where it stands for that. Without a place it waits for one.
    private var withYou: (id: String, at: CGPoint?)?
    /// Who turns their head when, and which way.
    private var heads: [(id: String, at: Double, isLeft: Bool)] = []
    /// Screens filled by a film, a game or a talk.
    private var watched: [CGRect] = []
    /// The friend whose cursor has come to your pointer.
    private var visitor: String?
    /// How often anybody did something here, so each time has a number of its own.
    private var dids = 0
    /// A friend did something with their own hand: a word of `cursor.json`'s `moves`.
    var onFriend: ((LiveCursor, String) -> Void)?
    /// AIs that did or said something here before the service told that they work, each by its chat: one that xdive starts anew for each
    /// answer comes over another connection every time.
    private var early: [String: AIAtWork] = [:]
    /// The cursors that come from friends' computers, and when each last changed.
    private var friends: [String: (cursor: SharedCursor, at: Double)] = [:]
    // A wave can arrive before the first frame that shows its cursor.
    private var pending: [String: (did: SharedCursor.Did, until: Double)] = [:]
    private let calls = MacLook.current.rows(CalledOver.Numbers.self)
    private lazy var hexes = MacLook.current.cursorHexes
    private var pointer = CGPoint.zero
    /// What your mouse button is down on, a cursor or the number of the others (`id` is nil): where it went down, where that was,
    /// and whether you carry it by now.
    private var grabbed: (id: String?, from: CGPoint, tip: CGPoint, isCarried: Bool)?
    /// Where the line goes while you carry it by its number.
    private var lineInHand: CGPoint?
    /// When you let go of the number without having moved it.
    private var clickedOthers = -Double.infinity
    /// The one whose menu is open. It holds still and stays open.
    var menuOf: String? { didSet { nextArrange = 0 } }
    /// The cursor your pointer is on, since when, and why it leaves you alone for now.
    private var pointerOn: (id: String, since: Double, isLeftAlone: LeftAlone?)?
    private enum LeftAlone { case untilYouMove, untilYouAreAway }
    private var resting: String?
    /// The cursor whose face your pointer has stopped on. Your click is its already, before it opens: nobody goes to a face to
    /// press what lies behind it.
    private var reached: String?
    /// Your pointer has stopped on the number of the others.
    private var isOnOthers = false
    private var lastStep = 0.0
    private var nextArrange = Double.infinity
    private var nextLook = 0.0
    private var isLooking = false
    /// When and about which points it last asked, and when it asked what it knows by now.
    private var lookedAt = 0.0
    private var asked: [CGPoint] = []
    private var knownSince = 0.0
    /// It knows what lies under the cursors near your pointer.
    private var knowsNear = false
    private var watching: AnyCancellable?

    public init(settings: CursorSettings = .shared, look: CursorLook = MacLook.current.rows(),
                see: (@Sendable ([CursorDesk.Screen], [CGPoint]) -> CursorDesk)? = CursorDesk.now) {
        self.settings = settings
        var look = look
        look.moves["needs-you"]?.move = QuestionMotion.name
        self.look = look
        self.see = see
        numbers = CursorPlaces.Numbers(look)
        watching = settings.objectWillChange.sink { [weak self] in self?.nextArrange = 0 }
    }

    // MARK: What it is told

    public func know(_ actors: [ActorSeen], connected: Set<String>) {
        guard actors != self.actors || connected != connectedNames else { return }
        self.actors = actors
        settings.follow(actors)
        knows.send()
        connectedNames = connected
        seen = ActiveActors.strip(from: actors, connectedNames: connectedNames).visible
        joinedOnScreen = joinedOnScreen.filter { id in actors.contains { $0.goes(by: id) } }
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
            cursor(row.id)?.doneSince = row.isDone ? now : nil
            if resting == row.id { askAbout(row.id) }
        }
        arrange(now: now)
    }

    /// Pointing, drawing and calls have no input to confirm. Only the current destination matters.
    @discardableResult
    public func act(_ what: String?, at point: CGPoint?, by: String, now: Double = BuddyModel.now) -> Bool {
        guard point.map({ $0.x.isFinite && $0.y.isFinite }) ?? true else { return true }
        let says = what.flatMap { look.moves[$0]?.says }
        guard let id = id(of: by, now: "screen", says ?? "")?.id else { return false }
        targets[id] = Target(point: point ?? targets[id]?.point, at: now, onArrival: what)
        arrange(now: now)
        if let says { cursor(id)?.aside = (says, now + look.seconds.word) }
        return true
    }

    /// Travel during checks and reserve the last part of the flight for contact.
    func aim(_ by: String, at point: CGPoint?, touching: Bool, now: Double = BuddyModel.now) -> Bool {
        guard let id = id(of: by, now: "screen", "")?.id else { return false }
        let goal = point ?? targets[id]?.point
        if targets[id]?.acting != true || targets[id]?.point != goal || cursor(id) == nil {
            if targets[id]?.point != goal { cursor(id)?.endPress() }
            // Reserve the final place during preview. Contact need not lay out every AI again.
            let waiting = touching ? nil : goal.map { Flight.waiting(from: cursor(id)?.place.tip ?? pointer, for: $0) }
            targets[id] = Target(point: goal, at: now, acting: true, waiting: waiting)
            arrange(now: now)
        }
        targets[id]?.at = now
        if touching { targets[id]?.waiting = nil }
        guard let cursor = cursor(id), !held.contains(id), let goal, spots[id]?.tip == goal else { return true }
        if touching {
            cursor.place.glide = CursorGlideState(initialPoint: goal)
            move(cursor, by: 0, now: now)
            cursor.set(\.here, true)
        } else {
            cursor.place.glide.approach()
        }
        return true
    }

    func withdraw(_ by: String) {
        guard let cursor = shown.first(where: { goes($0, by: by) }), targets[cursor.id]?.waiting != nil else { return }
        targets[cursor.id] = nil
        cursor.place.glide = CursorGlideState(initialPoint: cursor.place.tip)
        arrange(now: BuddyModel.now)
    }

    /// A receipt is immediate, even for two successive actions at exactly the same point.
    func receipt(_ by: String, move: String?, refusal: String?, now: Double = BuddyModel.now) -> Bool {
        guard let id = id(of: by, now: "screen", "")?.id else { return false }
        // A later input at the same spot can make room once this one is delivered.
        targets[id]?.acting = false
        if let refusal { _ = say(refusal, by: by, now: now) }
        guard let cursor = cursor(id), let what = refusal == nil ? move : "refused" else { return true }
        if refusal == nil {
            if let words = look.moves[what]?.says {
                cursor.aside = (words, now + look.seconds.word)
                nextArrange = 0
            }
        } else {
            cursor.endPress()
        }
        perform(what, on: cursor, now: now)
        return true
    }

    private func perform(_ what: String, on cursor: LiveCursor, now: Double) {
        if what != "refused" { cursor.place.spring.triggerPoke() }
        cursor.does(newDid(what), now: now)
        play(what, on: cursor)
    }

    /// Somebody said something. It stands beside their cursor until you had time to read it. One without a cursor has one for that
    /// long, at its window or, when you don't see that, beside you. False: they are nobody here, or you don't want to see that of them.
    @discardableResult
    public func say(_ words: String, by: String, now: Double = BuddyModel.now) -> Bool {
        guard let (id, actor) = id(of: by, now: "speak", "") else { return false }
        let choice = settings.now(for: names(of: actor)), parts = choice.parts ?? Self.usualParts
        guard choice.show ?? .all == .all || staysInSight(id, actor), !parts.isDisjoint(with: [.news, .words]) else { return false }
        says[id] = (words.split(whereSeparator: \.isWhitespace).joined(separator: " "), now, 0)
        arrange(now: now)
        // Nobody had a cursor until now, so it has yet to look where there is room.
        let isThere = cursor(id) != nil || desk.screens.isEmpty
        if !isThere { says[id] = nil }
        return isThere
    }

    /// You are asked to click this one now: it waits for you though it is done, and what it said stands there until you write to it. Say
    /// it again and again, because who it is by its row may change. `still`: it goes nowhere either, so that something can stand beside
    /// it. Nil: as usual again.
    public func keep(_ by: String?, still: Bool = false) {
        let next = by.flatMap { id(of: $0, now: "talk", "")?.id }, still = still && next != nil
        if next != kept || still != isStill { (kept, isStill, nextArrange) = (next, still, 0) }
    }

    /// You wrote to it: what it said before is answered.
    public func answered(_ by: String) {
        if let cursor = shown.first(where: { goes($0, by: by) }), says.removeValue(forKey: cursor.id) != nil { nextArrange = 0 }
    }

    /// What it says is still being read, or heard.
    public func isSaying(_ cursor: LiveCursor) -> Bool { says[cursor.id].map(isNew) ?? false }
    private func isNew(_ said: Said) -> Bool { said.stood < look.seconds.says.seconds(for: said.words) }

    /// The id of the cursor of who goes by this: the one their row has or will have, so it stays the same cursor when the service
    /// tells. One that has no row yet is known by what they do now.
    private func id(of by: String, now kind: String, _ say: String) -> (id: String, actor: ActorSeen)? {
        guard let actor = seen.first(where: { $0.goes(by: by) }) ?? actors.first(where: { $0.goes(by: by) }) else { return nil }
        if let row = rows.first(where: { $0.id == by || $0.session == by }) ?? rows.first(where: { $0.isWork(of: actor) }) { return (row.id, actor) }
        let id = early.keys.first { actor.goes(by: $0) } ?? actor.sessionId ?? (actor.id.hasPrefix(Self.byChat) ? String(actor.id.dropFirst(Self.byChat.count)) : actor.id)
        if early[id] == nil { early[id] = AIAtWork(id: id, kind: kind, say: say, since_ms: Date().timeIntervalSince1970 * 1000) }
        return (id, actor)
    }

    /// An AI is about to draw at `point`: its cursor goes there. The answer is how many seconds that takes. Nil: it has no cursor
    /// here, or you hold it.
    public func lead(_ by: String, to point: CGPoint, now: Double = BuddyModel.now) -> Double? {
        guard act("draws", at: point, by: by, now: now), let cursor = shown.first(where: { goes($0, by: by) }), !held.contains(cursor.id) else { return nil }
        return cursor.place.glide.secondsLeft(at: now)
    }

    /// Its hand while it draws: exactly at the end of the ink, frame by frame. Nil: it is done.
    public func pen(_ by: String, at point: CGPoint?, now: Double = BuddyModel.now) {
        guard let point, let cursor = shown.first(where: { goes($0, by: by) }), !held.contains(cursor.id) else { return }
        targets[cursor.id]?.point = point
        targets[cursor.id]?.at = now
        cursor.place.glide.follow(to: point, behind: 0)
    }

    /// What their colour comes from. The service calls the same AI by another id while it works and when it rests, but by one name.
    private static func known(_ actor: ActorSeen) -> String { CursorSettings.key(ActiveActors.shortName(for: actor.name)) }

    /// What somebody is called and which of the look's colours they have, also without a cursor.
    public func look(of by: String) -> (name: String, colour: Int) {
        if let cursor = shown.first(where: { goes($0, by: by) }) { return (cursor.name, cursor.colour) }
        let actor = actors.first { $0.goes(by: by) }
        return (actor.map { ActiveActors.shortName(for: $0.name) } ?? "AI", colour(for: actor.map(Self.known) ?? by, besides: shown))
    }

    /// The colour they had last, so you know them again after a restart, or, when somebody else here has it now, the next free one.
    private func colour(for name: String, had: String? = nil, besides others: [LiveCursor]) -> Int {
        let taken = Set(others.map(\.colour))
        let before = (had ?? settings.colours[name]).flatMap { hexes.firstIndex(of: $0.uppercased()) }
        return before.flatMap { taken.contains($0) ? nil : $0 } ?? look.colour(for: name, taken: taken)
    }

    /// That colour, as a web page or a friend's computer reads it.
    public func hex(of by: String) -> String { hexes[look(of: by).colour] }

    public func goes(_ cursor: LiveCursor, by: String) -> Bool { cursor.id == by || cursor.whose == nil && cursor.actor.goes(by: by) }

    /// Plays a motion on somebody's cursor once: what a moment, or somebody who chooses a motion, asks for.
    public func play(_ motion: String, on who: String, as what: String? = nil) {
        let key = CursorSettings.key(who), move = what.flatMap { look.moves[$0] } ?? CursorMoveRows(of: .both)
        for cursor in all where names(of: cursor).contains(key) { cursor.play(move, motion) }
    }

    /// A cursor from a friend's computer as it is now: their own, or their AI's. `gone` takes it away.
    public func show(_ cursor: SharedCursor, now: Double = BuddyModel.now) {
        guard let whose = cursor.whose, cursor.tip.x.isFinite, cursor.tip.y.isFinite else { return }
        // Whose it is goes in front, so nobody can move an AI of yours by using its id.
        let id = "\(whose)/\(cursor.id)", before = friends[id]?.cursor
        guard before != cursor else { return }
        friends[id] = cursor.gone ? nil : (cursor, now)
        if cursor.gone {
            pending[id] = nil
        } else if let did = cursor.did, did != before?.did {
            pending[id] = (did, now + calls.waits)
        }
        if visitor != id, !cursor.gone { self.cursor(id)?.place.glide.follow(to: cursor.tip, behind: look.motion.follow.hand) }
        var moved = before
        moved?.tip = cursor.tip
        moved?.did = cursor.did
        if moved != cursor { nextArrange = 0 }  // more than its place changed
    }

    /// What a friend is called whose cursor, or whose AI's, is here.
    func friend(_ whose: String) -> String? { friends.values.first { $0.cursor.whose == whose && $0.cursor.isPerson }?.cursor.name }

    /// A friend left, or you stopped sharing: their cursor and their AIs' go. Without a name, everybody's.
    public func forget(_ whose: String? = nil) {
        friends = friends.filter { whose != nil && $0.value.cursor.whose != whose }
        pending = pending.filter { friends[$0.key] != nil }
        nextArrange = 0
    }

    /// Once a frame. Costs nothing while nobody works. `pressed`: a mouse button is down, so you are dragging something.
    public func step(pointer: CGPoint, pressed: Bool = false, now: Double = BuddyModel.now) {
        let passed = lastStep == 0 ? 1.0 / 60 : min(0.05, now - lastStep), isStill = pointer == self.pointer
        if !isStill, note != nil, note?.until == nil {
            note?.until = now + look.seconds.note
            nextArrange = 0
        }
        // While a busy Mac draws nothing, nobody can read: of a long gap between two pictures only a moment counts.
        for (id, said) in says { says[id]?.stood += min(0.25, max(0, now - max(lastStep, said.since))) }
        lastStep = now
        self.pointer = pointer
        carry(pressed: pressed, now: now)
        lookAround(now: now)
        if now >= nextArrange { arrange(now: now) }
        if !pending.isEmpty {
            for cursor in shown where cursor.whose != nil && cursor.goodbye == nil {
                guard let move = pending.removeValue(forKey: cursor.id), now < move.until, now >= cursor.nextMove else { continue }
                cursor.nextMove = now + calls.betweenMoves
                play(move.did.what, on: cursor)
                if cursor.isPerson { onFriend?(cursor, move.did.what) }
            }
        }
        for cursor in shown { move(cursor, by: passed, now: now) }
        moveYours(by: passed, now: now)
        for cursor in shown {
            let gives = !inkButtons.isEmpty && grabbed?.id != cursor.id && inkButtons.contains { $0.intersects(cursor.touchFrame(look)) }
            if cursor.place.givesWay != gives { cursor.place.givesWay = gives }
        }
        while let head = heads.first, now >= head.at {
            heads.removeFirst()
            if let cursor = cursor(head.id) { play(Self.looksUp, on: cursor, isMirrored: head.isLeft) }
        }
        rest(isStill: isStill, pressed: pressed, now: now)
        if let share { tellFriends(share, now: now) }
    }

    private func tellFriends(_ share: (SharedCursor) -> Void, now time: Double) {
        var now: [String: SharedCursor] = [:]
        for cursor in shown where cursor.whose == nil && cursor.here {
            now[cursor.id] = SharedCursor(id: cursor.id, name: ActiveActors.nameForFriends(cursor.actor), colour: hexes[cursor.colour],
                                          tip: cursor.place.tip, state: cursor.status, say: cursor.word, did: cursor.did(now: time))
        }
        if let you, isYoursSeen {
            now[you.id] = SharedCursor(id: you.id, name: you.actor.name, isPerson: true, colour: hexes[you.colour], tip: you.place.tip, did: you.did(now: time))
        }
        for (id, cursor) in now where shared[id] != cursor { share(cursor) }
        for (id, var cursor) in shared where now[id] == nil {
            cursor.gone = true
            share(cursor)
        }
        shared = now
    }

    // MARK: Your hand on it

    /// What of ours your pointer is on.
    private enum Under { case note(CGRect), others(CGRect), cursor(LiveCursor), visitor(LiveCursor) }
    private var under: Under? {
        if isElsewhere { return nil }
        if let note, case let frame = CGRect(origin: note.tip, size: note.size), frame.contains(pointer) { return .note(frame) }
        if isOnOthers, let more { return .others(CGRect(origin: more.spot.tip, size: moreSize)) }
        // There is no way yet to write to a friend from here, and their hand is often where you work, unless it came to you.
        return (resting ?? reached).flatMap(cursor).flatMap { $0.whose == nil ? .cursor($0) : $0.id == visitor ? .visitor($0) : nil }
    }

    /// Nothing of ours is under your pointer on the screen you stepped back from, and on an open menu.
    private var isElsewhere: Bool { away?.contains(pointer) == true || menus.contains { $0.contains(pointer) } }

    /// The part of the screen that takes your click now, if any: the cursor you are on or carry, the number of the others, or
    /// the line that takes something back. Everything else lets it through.
    public var takesClicks: CGRect? {
        if grabbed != nil, away == nil { return CGRect(origin: pointer, size: .zero).insetBy(dx: -Self.graspAround, dy: -Self.graspAround) }
        switch under {
        case .note(let frame), .others(let frame): return frame
        case .cursor(let cursor), .visitor(let cursor): return cursor.touchFrame(look)
        case nil: return nil
        }
    }

    /// Your mouse button went down. On a cursor: let go without moving and you write to it, move and you carry it. The number of
    /// the others takes their whole line along.
    func press() {
        switch under {
        case .note: takeBack()
        case .others: grabbed = more.map { (nil, pointer, $0.spot.tip, false) }
        case .cursor(let cursor):
            if cursor.quietFrame?.contains(pointer) == true { toggleVoice(cursor) }
            else if cursor.hearsActionFrame?.contains(pointer) == true { onHearsAction?() }
            else if let hit = cursor.noticeHit(at: pointer) {
                if hit == .details { cursor.noticeDetailsOpen.toggle() }
                else if lastStep - cursor.movedAt >= BuddyModel.approveSettle { onNoticeAction?(hit == .button) }
            }
            else { grabbed = (cursor.id, pointer, cursor.place.tip, false) }
        case .visitor(let cursor): onTouch?(cursor, .write)
        case nil: break
        }
    }

    /// It came up again. On the number, without having moved it: the list of the others.
    func letGo() -> CursorMenu? {
        guard grabbed.map({ $0.id == nil && !$0.isCarried }) ?? (lastStep - clickedOthers < Self.twoClicks) else { return nil }
        (grabbed, clickedOthers) = (nil, -.infinity)
        return .ofOthers(in: self)
    }

    /// The menu of a right click.
    func menu() -> CursorMenu? {
        switch under {
        case .cursor(let cursor): .of(cursor, in: self)
        case .others: .ofOthers(in: self)
        case .note, .visitor, nil: nil
        }
    }

    /// Two fingers on the cursor make it bigger or smaller.
    func pinch(by part: Double) {
        guard case .cursor(let cursor)? = under else { return }
        let size = min(max(size(settings.now(for: names(of: cursor))) * part, look.sizes.least), look.sizes.most)
        settings.change(cursor.key) { $0.size = size }
    }

    // MARK: Who has a cursor

    private struct Working {
        let row: AIAtWork
        let actor: ActorSeen
        let since: Double
        var friend: SharedCursor?
        /// What counts for it now, of all that you chose.
        var choice = CursorSettings.Choice()
    }

    /// Everything somebody goes by in the settings, the most exact first. Their program is the one they work in, or the one they are.
    private func names(_ actor: ActorSeen, app: String?) -> [String] {
        Self.own(actor) + (groups?(actor) ?? []).map(CursorSettings.group) + [app, actor.provider].compactMap { $0.map(CursorSettings.app) } + [CursorSettings.everybody]
    }
    /// What this one alone goes by. The first stays the same when it connects anew, and tomorrow.
    private static func own(_ actor: ActorSeen) -> [String] {
        [actor.lastingKey, actor.id, ActiveActors.shortName(for: actor.name)].map(CursorSettings.key).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
    func names(of cursor: LiveCursor) -> [String] { cursor === you ? [CursorSettings.key(cursor.actor.name)] : names(cursor.actor, app: cursor.app) }
    func names(of actor: ActorSeen) -> [String] { names(actor, app: app(of: actor)) }
    func app(of actor: ActorSeen) -> String? { rows.first { $0.isWork(of: actor) }?.windows?.first }

    /// How everybody is before you choose anything.
    var usual: CursorSettings.Choice {
        .init(show: .all, parts: Self.usualParts, size: 1, moves: look.moves.compactMapValues { $0.when == nil ? nil : $0.move }, things: true)
    }

    /// Everybody at work whose cursor you want to see.
    private func working(now: Double) -> [Working] {
        everybodyAtWork(now: now).compactMap { one in
            var one = one
            one.choice = settings.now(for: names(one.actor, app: one.row.windows?.first))
            let isWanted = switch one.choice.show ?? .all {
            case .all: true
            case .needsMe: one.row.needsYou
            case .none: false
            }
            return isWanted || staysInSight(one.row.id, one.actor) ? one : nil
        }
    }

    private func staysInSight(_ id: String, _ actor: ActorSeen) -> Bool {
        hearing.contains(id) && settings.value(\.show, for: Self.own(actor)) != CursorSettings.Show.none
    }

    func isAtWork(_ actor: ActorSeen) -> Bool { everybodyAtWork(now: lastStep).contains { $0.actor.id == actor.id } }

    private func everybodyAtWork(now: Double) -> [Working] {
        guard !seen.isEmpty || !friends.isEmpty || !early.isEmpty else { return [] }
        var taken = Set<String>()
        var out: [Working] = rows.compactMap { row in
            var row = row
            if row.isDone, isWaitedFor(row.id) {
                row = AIAtWork(id: row.id, session: row.session, kind: "talk", say: "", windows: row.windows, pid: row.pid)
            }
            // One that is done only stays to say so, and what it still says.
            if row.isDone, says[row.id] == nil, cursor(row.id)?.doneSince.map({ now - $0 >= look.seconds.done }) ?? true { return nil }
            guard let actor = seen.first(where: row.isWork), taken.insert(actor.id).inserted else { return nil }
            return Working(row: row, actor: actor, since: began[row.id] ?? now)
        }
        // One whose program leaves no trace has a cursor while it does something on the screen, and while it speaks.
        early = early.filter { targets[$0.key] != nil || says[$0.key] != nil || isWaitedFor($0.key) }
        for (id, row) in early {
            guard let actor = actors.first(where: { $0.goes(by: id) }), taken.insert(actor.id).inserted else { continue }
            out.append(Working(row: row, actor: actor, since: targets[id]?.at ?? says[id]?.since ?? now))
        }
        for actor in seen where actor.speaking && !taken.contains(actor.id) {
            let since = cursor(actor.id)?.wordSince ?? now
            out.append(Working(row: AIAtWork(id: actor.id, kind: "speak", say: "Speaking"), actor: actor, since: since))
        }
        for (id, friend) in friends {
            let actor = ActorSeen(id: id, name: friend.cursor.name, voice: nil, working_on: nil, speaking: friend.cursor.state == .speaking)
            out.append(Working(row: AIAtWork(id: id, kind: "friend", say: friend.cursor.say), actor: actor, since: friend.at, friend: friend.cursor))
        }
        return out
    }

    /// AIs explicitly invited onto the screen via `xdive_cursor(show: "all")` even when they have no active `AIAtWork` row yet.
    private var joinedOnScreen: Set<String> = []
    /// It is there for you, though it may have nothing to do.
    private func isWaitedFor(_ id: String) -> Bool { id == kept || id == withYou?.id || hearing.contains(id) || joinedOnScreen.contains(id) }

    /// Materializes cursor(s) for actors explicitly joining via `xdive_cursor(show: "all")` (including quiet MCP sessions)
    /// and initializes screen geometry on cold start so a follow-up `play` ("wave") sees them immediately in the same call.
    func materializeForJoin(_ targets: [[String]], but excluded: Set<String> = [], by: String, now: Double) {
        if desk.screens.isEmpty {
            let screens = CursorDesk.screensNow()
            desk = see?(screens, []) ?? CursorDesk(screens: screens)
        }
        let matched = actors.filter { actor in
            let candidateNames = names(of: actor)
            let included = targets.contains { t in candidateNames.contains(t[0]) }
            let isExcluded = excluded.contains { candidateNames.contains($0) }
            return included && !isExcluded
        }
        let toJoin: [ActorSeen] = matched.isEmpty
            ? actors.filter { $0.goes(by: by) }
            : matched
        for actor in toJoin {
            if let (cursorID, _) = id(of: actor.id, now: "talk", "") {
                joinedOnScreen.insert(cursorID)
            }
        }
        arrange(now: now)
    }

    /// Releases join holds when an actor is explicitly hidden again.
    func unjoinFromScreen(_ targets: [[String]], but excluded: Set<String> = []) {
        let matched = actors.filter { actor in
            let candidateNames = names(of: actor)
            let included = targets.contains { t in candidateNames.contains(t[0]) }
            let isExcluded = excluded.contains { candidateNames.contains($0) }
            return included && !isExcluded
        }
        for actor in matched {
            joinedOnScreen = joinedOnScreen.filter { !$0.isEmpty && !actor.goes(by: $0) }
        }
    }

    private func arrange(now: Double) {
        targets = targets.filter { now - $0.value.at < look.seconds.target }
        if let until = note?.until, now >= until { closeNote() }
        let held = held
        hearing = Set(hear.compactMap { id(of: $0, now: "talk", "")?.id })
        says = says.filter { isNew($0.value) || $0.key == kept || held.contains($0.key) }
        let working = working(now: now), line = lineInHand ?? settings.value(\.place, for: [CursorSettings.everybody])
        let people = working.map { one in
            let target = targets[one.row.id], names = names(one.actor, app: one.row.windows?.first), own = names.prefix { !CursorSettings.isMany($0) }
            var person = CursorPlaces.Someone(
                id: one.row.id, needsYou: one.row.needsYou, speaks: says[one.row.id] != nil || one.row.id == kept || hearing.contains(one.row.id) || joinedOnScreen.contains(one.row.id), since: max(one.since, target?.at ?? one.since, says[one.row.id]?.since ?? one.since),
                pointsAt: one.friend.map { visitor == one.row.id ? cursor(one.row.id)?.place.glide.target ?? $0.tip : $0.tip } ?? (held.contains(one.row.id) ? cursor(one.row.id)?.place.tip : goal(one.row.id)),
                isHand: one.friend?.isPerson == true,
                put: settings.value(\.place, for: Array(own)), line: settings.value(\.place, for: names.dropFirst(own.count).dropLast()) ?? line,
                isHeld: held.contains(one.row.id), size: size(one.choice),
                home: CursorPlaces.Home(pid: one.row.pid.flatMap(program), owners: one.row.windows ?? [])
            )
            person.acting = target?.acting == true && !person.isHeld
            return person
        }
        let open = desk.open(for: people.map(\.home))
        watched = desk.screens.filter { !open.contains($0) }.map(\.bounds)
        let answer = CursorPlaces.place(people, screens: open.map(\.free), windows: desk.windows, controls: desk.controls,
                                        pointer: pointer, line: line, before: spots, now: now, numbers)
        let byID = Dictionary(working.map { ($0.row.id, $0) }, uniquingKeysWith: { first, _ in first })
        var here = shown
        var next: [LiveCursor] = answer.order.compactMap { id in
            guard let one = byID[id], let spot = answer.spots[id] else { return nil }
            let cursor = cursor(id) ?? arrive(one, at: spot, among: &here, now: now)
            cursor.points = one.friend != nil || goal(id) != nil
            cursor.place.worksInMenus = one.friend != nil || withYou?.id == id || targets[id].map { $0.at >= menusSince - Self.menuFollows } ?? false
            send(cursor, to: spot, held: held.contains(id), now: now)
            let others = one.row.same.map { same in answer.order.compactMap { byID[$0] }.filter { $0.row.same == same && $0.row.id != id } } ?? []
            tell(cursor, about: one, others: others, now: now)
            return cursor
        }
        next += shown.filter { answer.spots[$0.id] == nil && isStillLeaving($0, now: now) }
        // Who says something, hears you, carries a notice, or is rested on stands in front of the others.
        func isInFront(_ cursor: LiveCursor) -> Bool { cursor.says != nil || cursor.isHearing || cursor.hasNotice || cursor.id == resting }
        next = next.filter { !isInFront($0) } + next.filter(isInFront)
        spots = answer.spots
        if next.map(\.id) != shown.map(\.id) { shown = next }
        let more = answer.moreAt.map { More(count: answer.more, spot: $0) }
        if more != self.more { self.more = more }
        // Words close, visits end and cursors leave after a time, so while there is anybody it looks again soon.
        nextArrange = shown.isEmpty && working.isEmpty && note?.until == nil ? .infinity : now + 0.1
    }

    /// Where it does something, or looks at something with you.
    private func goal(_ id: String) -> CGPoint? { targets[id]?.point ?? (withYou?.id == id ? withYou?.at : nil) }

    /// The conversation follows a working cursor. A cursor you carry or whose menu you use stays put.
    private var held: [String?] {
        let talking = talkingTo?().flatMap { id in shown.first { goes($0, by: id) }?.id }
        return [resting, grabbed?.id, menuOf, isStill ? kept : nil, talking.flatMap { targets[$0]?.acting == true ? nil : $0 }]
    }

    private func size(_ choice: CursorSettings.Choice) -> Double { min(max(choice.size ?? 1, look.sizes.least), look.sizes.most) }

    private func arrive(_ one: Working, at spot: CursorPlaces.Spot, among here: inout [LiveCursor], now: Double) -> LiveCursor {
        // A helper comes out of the AI that asked for it.
        let from = one.row.parent.flatMap(cursor)?.place.tip ?? targets[one.row.id]?.waiting ?? spot.tip
        // A friend has the colour they have on their own screen. Its own, from a moment ago under another id, is free for an AI.
        let name = Self.known(one.actor), isOurs = one.friend == nil
        let colour = colour(for: name, had: one.friend?.colour, besides: here.filter { !(isOurs && $0.whose == nil && Self.known($0.actor) == name) })
        if isOurs, let hex = hexes.dropFirst(colour).first, settings.colours[name] != hex {
            // Thousands of chats don't fill the settings.
            let kept = settings.colours.count < 500 ? settings.colours : settings.colours.filter { name, _ in actors.contains { Self.known($0) == name } }
            settings.colours = kept.merging([name: hex]) { $1 }
        }
        let cursor = LiveCursor(one.row, actor: one.actor, friend: one.friend, colour: colour, at: from, onLeft: spot.cardOnLeft, now: now)
        here.append(cursor)
        return cursor
    }

    private func tell(_ cursor: LiveCursor, about one: Working, others: [Working], now: Double) {
        cursor.goodbye = nil
        cursor.set(\.acting, targets[cursor.id] != nil)
        cursor.set(\.here, cursor.acting || cursor.screen != nil)
        cursor.set(\.actor, one.actor)
        let isHearing = hearingCursorIDs.contains(cursor.id)
        let hasNotice = cursor.id == noticeCursorID
        cursor.set(\.isHearing, isHearing)
        cursor.set(\.hasNotice, hasNotice)
        if !isHearing { cursor.hearsActionInCard = nil }
        if !hasNotice {
            cursor.noticeFramesInCard = .init()
            cursor.set(\.noticeDetailsOpen, false)
            cursor.noticeIdentity = nil
        } else if cursor.noticeIdentity != noticeIdentity {
            cursor.noticeFramesInCard = .init()
            cursor.set(\.noticeDetailsOpen, false)
            cursor.noticeIdentity = noticeIdentity
        }
        if isHearing || hasNotice, let screen = cursor.screen {
            let sized = look.sized(cursor.size), width = max(cursor.cardSize.width, isHearing ? HearingBar.cursorWidth : sized.card.maxWidth)
            let right = sized.card(of: CGSize(width: width, height: sized.card.height), onLeft: false, hasArrow: cursor.parts.contains(.arrow)).offsetBy(dx: cursor.place.tip.x, dy: cursor.place.tip.y)
            let left = sized.card(of: CGSize(width: width, height: sized.card.height), onLeft: true, hasArrow: cursor.parts.contains(.arrow)).offsetBy(dx: cursor.place.tip.x, dy: cursor.place.tip.y)
            if right.maxX + look.place.outside > screen.maxX && left.minX - look.place.outside >= screen.minX {
                cursor.set(\.onLeft, true)
            }
        }
        cursor.set(\.offersQuiet, cursor.id == resting)
        cursor.set(\.quiet, cursor.whose == nil && audio.levels(for: one.actor.id).isVoiceEffectivelyMuted)
        cursor.set(\.app, one.row.windows?.first)
        cursor.set(\.parts, one.choice.parts ?? Self.usualParts)
        cursor.set(\.size, size(one.choice))
        cursor.set(\.says, says[one.row.id]?.words)
        cursor.saidAt = says[one.row.id]?.since
        cursor.set(\.status, one.friend?.state ?? (one.row.needsYou || one.actor.question != nil ? .needsYou : one.actor.speaking ? .speaking : one.row.isWorking ? .working : .idle))
        if resting != cursor.id {
            cursor.set(\.lines, others.first.map { ["Same file as \(ActiveActors.shortName(for: $0.actor.name))"] } ?? [])
        }
        // A person's name is always there: that is how you know who points.
        let held = !one.row.isWorking || !others.isEmpty || cursor.isPerson
        let isLooked = [resting, menuOf, visitor, grabbed.flatMap { $0.isCarried ? $0.id : nil }].contains(cursor.id)
        let changed = cursor.settle(one.row, held: held, resting: isLooked, isSeen: untouched() < Self.awayAfter, now: now, look.seconds)
        cursor.staysOnTheScreen(look)
        if cursor.status == .needsYou, one.friend == nil {
            // A new cursor must be on the screen before the first keyframe.
            guard cursor.here, let ask = QuestionMotion.call(id: one.actor.questionID, work: one.row),
                  lastQuestion[cursor.id] != ask else { return }
            lastQuestion[cursor.id] = ask
            if !Theme.Motion.reduce { play("needs-you", on: cursor) }
        } else if changed {
            play(one.row.isWorking ? one.row.kind : one.row.state, on: cursor)
        }
    }

    /// What it does when `what` happens: the motion you chose, or the one it comes with. A kind of work without its own is a step.
    private func play(_ what: String, on cursor: LiveCursor, isMirrored: Bool = false) {
        let isStep = look.moves[what]?.when == nil
        guard let move = look.moves[what] ?? look.moves[Self.anyStep] else { return }
        cursor.play(move, settings.motion(for: isStep ? Self.anyStep : what, who: names(of: cursor)) ?? move.move, isMirrored: isMirrored)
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

    private func send(_ cursor: LiveCursor, to spot: CursorPlaces.Spot, held: Bool, now: Double) {
        guard !held, cursor.id != visitor else { return }
        cursor.set(\.onLeft, spot.cardOnLeft)
        // You carry their line: they come along one after another, each a little behind the one before.
        if lineInHand != nil, case .line(let step) = spot.reason { return cursor.place.glide.follow(to: spot.tip, behind: look.motion.follow.hand * Double(step + 1)) }
        if cursor.whose != nil { return cursor.place.glide.follow(to: spot.tip, behind: look.motion.follow.hand) }
        if case .window(let window, _)? = spots[cursor.id]?.reason, case .window(window, _) = spot.reason {
            cursor.place.glide.follow(to: spot.tip, behind: look.motion.follow.window)  // its window moved, or it makes room for you
        } else {
            cursor.place.glide.glide(to: targets[cursor.id]?.waiting ?? spot.tip, at: now)
        }
    }

    private func move(_ cursor: LiveCursor, by passed: Double, now: Double) {
        let place = cursor.place
        if place.glide.isMoving { place.glide.advance(dt: passed, now: now) }
        // With Reduce Motion it is there at once, without having moved.
        if place.tip != place.glide.current { (place.tip, cursor.movedAt) = (place.glide.current, now) }
        if !place.glide.isMoving, let target = targets[cursor.id], let what = target.onArrival,
           target.point == nil || spots[cursor.id]?.tip == place.tip {
            targets[cursor.id]?.onArrival = nil
            perform(what, on: cursor, now: now)
        }
        let screen = desk.screens.first { $0.bounds.contains(place.tip) }?.bounds ?? cursor.screen
        if screen != cursor.screen {
            cursor.screen = screen
            objectWillChange.send()  // another screen draws it now
        }
        if arms, let screen, cursor !== you {
            let arm = place.spring.advance(target: place.tip, in: screen, dt: passed)
            if place.arm != arm { place.arm = arm }
        }
    }

    private func moveYours(by passed: Double, now: Double) {
        guard let you else { return }
        if case .since(let left) = you.goodbye, now - left >= Self.goodbyeSeconds { return self.you = nil }
        let choice = settings.now(for: names(of: you))
        you.set(\.parts, choice.parts ?? (isYoursSeen ? Self.usualParts : [.arrow]))
        you.set(\.size, size(choice))
        if case .onItsWay = you.goodbye, !you.isMoving { you.goodbye = .since(now) }
        if case .since = you.goodbye { you.set(\.here, false) } else { you.set(\.here, you.screen != nil) }
        if yoursAt == nil { you.place.glide.follow(to: pointer, behind: 0) }
        move(you, by: passed, now: now)
    }

    // MARK: Yours to move

    /// The drawn tip trails your hand. What you point at keeps the offset where you grabbed it.
    func carriedTip(at point: CGPoint) -> CGPoint {
        guard let grab = grabbed else { return point }
        return CGPoint(x: grab.tip.x + point.x - grab.from.x, y: grab.tip.y + point.y - grab.from.y)
    }

    /// Carries what you hold along, and puts it down when you let go.
    private func carry(pressed: Bool, now: Double) {
        guard let grab = grabbed else { return }
        let cursor = grab.id.flatMap(cursor)
        guard cursor != nil || grab.id == nil else { return grabbed = nil }
        let there = carriedTip(at: pointer)
        guard pressed else {
            grabbed = nil
            switch (cursor, grab.isCarried) {
            case (let cursor?, true) where withYou?.id == cursor.id: withYou?.at = cursor.place.glide.target
            case (let cursor?, true): put(cursor, now: now)
            case (let cursor?, false): onTouch?(cursor, .write)
            case (nil, true): putLine(there, now: now)
            case (nil, false): clickedOthers = now
            }
            return
        }
        let isNow = !grab.isCarried && hypot(there.x - grab.tip.x, there.y - grab.tip.y) >= Self.carryAfter
        guard grab.isCarried || isNow else { return }
        grabbed?.isCarried = true
        if let cursor { cursor.place.glide.follow(to: there, behind: look.motion.follow.hand) } else { lineInHand = there }
        if isNow || cursor == nil { arrange(now: now) }
        if isNow { (cursor.map { [$0] } ?? inLine).forEach { play(Self.pickedUp, on: $0) } }
    }

    /// Those who stand in the line you put somewhere, or carry.
    private var inLine: [LiveCursor] { shown.filter { if case .line? = spots[$0.id]?.reason { true } else { false } } }

    /// It stands here from now on. It still goes where it does something, and comes back.
    private func put(_ cursor: LiveCursor, now: Double) {
        let there = cursor.place.glide.target
        settings.change(cursor.key) { $0.place = there }
        targets[cursor.id] = nil
        play(Self.putDown, on: cursor)
        if let says = look.moves[Self.putDown]?.says { cursor.aside = (says, now + look.seconds.word) }
        arrange(now: now)
    }

    /// Everybody without a place of their own stands here from now on, in a line that begins at their number.
    private func putLine(_ there: CGPoint, now: Double) {
        lineInHand = nil
        change("Everyone stays here", at: nil) { $0.change(CursorSettings.everybody) { $0.place = there } }
        arrange(now: now)
        inLine.forEach { play(Self.putDown, on: $0) }
    }

    /// Changes what you chose, says so where `cursor` stands, or beside your pointer, and takes it back if you press that line.
    /// `waits`: somebody else changed it for you, so the line stays until you are there to read it. `then` comes when you didn't press.
    func change(_ words: String, at cursor: LiveCursor?, waits: Bool = false, then: (() -> Void)? = nil, _ change: (CursorSettings) -> Void) {
        closeNote()
        let before = settings.choices, frame = cursor?.cardFrame(look) ?? .null
        let tip = frame.isNull ? cursor?.place.tip ?? CGPoint(x: pointer.x + look.place.toYouX, y: pointer.y + look.place.toYouY) : frame.origin
        change(settings)
        note = Note(words: words, tip: tip, until: waits ? nil : lastStep + look.seconds.note, before: before, then: then)
        nextArrange = 0
    }

    private func closeNote() {
        let then = note?.then
        note = nil
        then?()
    }

    public func takeBack() {
        guard let note else { return }
        settings.keep(note.before)
        joinedOnScreen = joinedOnScreen.filter { id in
            guard let actor = actors.first(where: { $0.goes(by: id) }) else { return false }
            return settings.now(for: names(of: actor)).show != CursorSettings.Show.none
        }
        self.note = nil
    }

    /// How big the line is drawn. It stays on its screen.
    func measured(_ note: Note, _ size: CGSize) {
        if self.note == note, let screen = desk.screens.first(where: { $0.bounds.contains(note.tip) })?.free {
            self.note?.size = size
            let inside = CGPoint(x: max(screen.minX, min(note.tip.x, screen.maxX - size.width)), y: max(screen.minY, min(note.tip.y, screen.maxY - size.height)))
            if inside != note.tip { self.note?.tip = inside }
        }
    }

    // MARK: The others

    struct Other {
        var id: String, actor: String, title: String, isHidden: Bool
    }

    /// How big their number is drawn.
    var moreSize = CGSize.zero

    /// Everybody at work who has no cursor on the screen now, the last to do something first.
    func others() -> [Other] {
        let shown = Set(shown.map(\.id)), wanted = Set(working(now: lastStep).map(\.row.id))
        return everybodyAtWork(now: lastStep).filter { !shown.contains($0.row.id) && $0.friend == nil }.sorted { $0.since > $1.since }.map { one in
            Other(id: one.row.id, actor: one.actor.lastingKey, title: "\(ActiveActors.shortName(for: one.actor.name)) · \(one.row.say)", isHidden: !wanted.contains(one.row.id))
        }
    }

    /// Brings somebody's cursor to where your pointer is, for a while.
    func call(_ id: String) {
        targets[id] = Target(point: CGPoint(x: pointer.x + look.place.toYouX, y: pointer.y + look.place.toYouY), at: lastStep)
        arrange(now: lastStep)
    }

    // MARK: Looking at something with you

    /// The one you carry.
    var inYourHand: LiveCursor? { grabbed.flatMap { $0.isCarried ? $0.id : nil }.flatMap(cursor) }

    /// The AI whose cursor is nearest to a point. One that does nothing when you wave isn't meant.
    func nearest(to point: CGPoint, within most: CGFloat = .infinity) -> ActorSeen? {
        looking.filter { settings.motion(for: Self.looksUp, who: names(of: $0)) != Self.noMotion && far($0, point) <= most }.min { far($0, point) < far($1, point) }?.actor
    }

    /// Everybody turns their head to a point, the nearest first. The last of many looks the wrong way first.
    func turnHeads(to point: CGPoint, each: Double, late: Double, now: Double) {
        heads = looking.sorted { far($0, point) < far($1, point) }.enumerated().map { ($1.id, now + Double($0) * each, point.x < $1.place.tip.x) }
        guard heads.count > 2, let last = heads.popLast() else { return }
        heads += [(last.id, last.at, !last.isLeft), (last.id, last.at + late, last.isLeft)]
    }

    private var looking: [LiveCursor] { shown.filter { $0.here && $0.whose == nil } }
    private func far(_ cursor: LiveCursor, _ point: CGPoint) -> CGFloat { hypot(cursor.place.tip.x - point.x, cursor.place.tip.y - point.y) }

    /// They are about to look at something with you: they are there from now on, with work or without.
    func expect(_ who: ActorSeen) {
        guard let id = id(of: who.id, now: "talk", "")?.id else { return }
        if withYou?.id != id { withYou = (id, nil) }
        nextLook = 0
    }

    /// They come to a point, or beside your pointer, and stay there until they may `go`. False: they have no cursor here, or a film fills that screen.
    func come(_ who: ActorSeen, to point: CGPoint?, now: Double) -> Bool {
        let there = point ?? CGPoint(x: pointer.x + look.place.toYouX, y: pointer.y + look.place.toYouY)
        guard withYou != nil, !isWatched(there) else { return false }
        withYou?.at = there
        return act("looks-with-you", at: there, by: who.id, now: now) && shown.contains { goes($0, by: who.id) }
    }

    /// A film, a game or a talk fills the screen there, so nobody comes.
    func isWatched(_ point: CGPoint) -> Bool { watched.contains { $0.contains(point) } }

    /// They have seen it, and go back to where they were.
    func go(_ who: ActorSeen) {
        guard let id = withYou?.id, let cursor = cursor(id), goes(cursor, by: who.id) else { return withYou = nil }
        (withYou, cursor.aside, targets[id], nextArrange) = (nil, nil, nil, 0)
    }

    /// When they said what is still being read, or heard.
    func saidAt(_ who: ActorSeen) -> Double? { shown.first { goes($0, by: who.id) }.flatMap { isSaying($0) ? says[$0.id]?.since : nil } }

    // MARK: Friends and your own cursor

    private func newDid(_ what: String) -> SharedCursor.Did {
        dids += 1
        return .init(what: what, run: dids)
    }

    /// Your own cursor does this where your friends see it, with your face: on your pointer, or at a point it flies to and stays at.
    func yours(does what: String, at point: CGPoint? = nil, now: Double) {
        guard let you, let move = look.moves[what] else { return }
        (isYoursSeen, yoursAt) = (true, point)
        if let point { you.place.glide.glide(to: point, at: now) }
        you.does(newDid(what), now: now)
        play(what, on: you)
        you.set(\.word, move.says ?? "")
        you.set(\.open, move.says != nil)
    }

    /// It stays beside something that moves, some seconds behind it.
    func yours(goesAlong point: CGPoint, behind seconds: Double) {
        yoursAt = point
        you?.place.glide.follow(to: point, behind: seconds)
    }

    /// Somebody has your arrow by the sleeve there. It reaches from your pointer to them. Nil: they let go.
    func pullYours(to point: CGPoint?) {
        guard let you else { return }
        let pull = point.map { CGVector(dx: $0.x - you.place.tip.x, dy: $0.y - you.place.tip.y) } ?? .zero
        if you.place.pull != pull { you.place.pull = pull }
    }

    /// A friend's cursor comes to your pointer, says why, and stands there.
    func visit(_ friend: LiveCursor, at point: CGPoint, onLeft: Bool, now: Double) {
        friend.set(\.onLeft, onLeft)
        if visitor == friend.id { return friend.place.glide.follow(to: point, behind: look.motion.follow.hand) }
        (visitor, nextArrange) = (friend.id, 0)
        friend.aside = look.moves[Self.waves]?.says.map { ($0, .infinity) }
        friend.place.glide.glide(to: point, at: now)
    }

    /// It goes back to where they really point.
    func leaveYou(_ id: String, now: Double) {
        guard visitor == id else { return }
        (visitor, nextArrange) = (nil, 0)
        guard let friend = cursor(id) else { return }
        friend.aside = nil
        if let there = tip(of: friend) { friend.place.glide.glide(to: there, at: now) }
    }

    /// Your pointer is on the friend who came to you.
    var isOnVisitor: Bool { visitor != nil && pointerOn?.id == visitor }

    /// They may still be in the room after their cursor left this screen.
    func visitorCandidate(_ id: String) -> LiveCursor? {
        guard let friend = cursor(id), friend.goodbye == nil else { return nil }
        return friend
    }

    /// Where a friend really points. Nil: they are gone.
    func tip(of friend: LiveCursor) -> CGPoint? { friends[friend.id]?.cursor.tip }

    // MARK: Resting on one

    /// You rest on a cursor once you went to it and stayed. One that comes to you waits until you move, and one you clicked
    /// through or dragged something over leaves you alone until your pointer has been away, or has stopped on its face.
    private func rest(isStill: Bool, pressed: Bool, now: Double) {
        let under = isElsewhere ? nil : shown.last { $0.here && !$0.place.givesWay && $0.covers(pointer, look) }
        if under?.id != pointerOn?.id { pointerOn = under.map { ($0.id, now, isStill ? .untilYouMove : nil) } }
        if grabbed != nil { return }
        isOnOthers = (isOnOthers || isStill && !pressed) && more.map { CGRect(origin: $0.spot.tip, size: moreSize).contains(pointer) } ?? false
        if pressed, resting == nil, reached == nil, let on = pointerOn { pointerOn = (on.id, now, .untilYouAreAway) }
        if let on = pointerOn, let under {
            // The second click of two is not its either. After that a stop on its face means it.
            let isOver = !pressed && now - on.since >= Self.twoClicks && under.seenCard(look).contains(pointer)
            if on.isLeftAlone == .untilYouMove && !isStill || on.isLeftAlone == .untilYouAreAway && isOver { pointerOn = (on.id, now, nil) }
        }
        if let under, isForTheApp(under) { pointerOn?.since = now }
        reached = under.flatMap { ($0.id == reached || isStill) && stops(on: $0, now: now) ? $0.id : nil }
        let rests = under.flatMap { $0.id == resting || $0.quietFrame?.contains(pointer) == true || $0.hearsActionFrame?.contains(pointer) == true || $0.noticeHit(at: pointer) != nil || opens($0, now: now) ? $0.id : nil }
        guard rests != resting else { return }
        resting = rests
        arrange(now: now)
        if let rests {
            askAbout(rests)
            Task { await things?.refresh() }  // so its menu knows
        }
    }

    /// The app comes first. A cursor that stands on something you can press has made room by the time this is known. Where it
    /// could not, a click on its arrow is the app's. Only a rest on its card opens it, so you see whose your click will be.
    private func isForTheApp(_ cursor: LiveCursor) -> Bool {
        !cursor.seenCard(look).contains(pointer) && desk.controls.contains { $0.contains(pointer) }
    }

    private func opens(_ cursor: LiveCursor, now: Double) -> Bool {
        guard let on = pointerOn, on.isLeftAlone == nil, now - on.since >= look.seconds.rest, !cursor.isMoving || cursor.id == visitor else { return false }
        return see == nil || knownSince >= on.since
    }

    /// What you can press under its face comes first, as soon as that is known. It is asked when your pointer comes near.
    private func stops(on cursor: LiveCursor, now: Double) -> Bool {
        guard let on = pointerOn, on.isLeftAlone == nil, !cursor.isMoving || cursor.id == visitor, cursor.seenCard(look).contains(pointer) else { return false }
        return (see == nil || knowsNear || now - on.since >= look.seconds.rest) && !desk.controls.contains { $0.contains(pointer) }
    }

    private func askAbout(_ id: String) {
        guard let ask, rows.contains(where: { $0.id == id }) else { return }
        Task { [weak self] in
            let lines = await ask(id)
            guard let self, self.resting == id else { return }
            self.cursor(id)?.set(\.lines, lines)
        }
    }

    // MARK: Looking around

    /// Somebody opens a menu, in any program. Its window is there a moment later.
    func menuOpens(now: Double = BuddyModel.now) { (menuOpensAt, nextLook) = (now, 0) }

    private func lookAround(now: Double) {
        guard let see, !isLooking else { return }
        let near = pointsNearYou()
        guard now >= nextLook || !near.isEmpty && near != asked && now >= lookedAt + Self.askEvery else { return }
        guard !all.isEmpty || !friends.isEmpty || !early.isEmpty || withYou != nil || rows.contains(where: { seen.contains(where: $0.isWork) }) || seen.contains(where: \.speaking) else {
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
        (isLooking, knownSince, knowsNear) = (false, lookedAt, !asked.isEmpty)
        let before = Dictionary(desk.windows.map { ($0.id, $0.frame) }, uniquingKeysWith: { first, _ in first })
        let moves = new.windows.contains { window in before[window.id].map { $0 != window.frame } ?? false }
        nextLook = now + (moves || !new.menus.isEmpty || now - menuOpensAt < Self.menuTakes ? Self.lookWhileMoving : Self.lookEvery)
        guard new != desk else { return }
        if Set(new.windows.map(\.pid)) != Set(desk.windows.map(\.pid)) { programs = [:] }
        desk = new
        if menus != new.menus {
            if menus.isEmpty { menusSince = lookedAt }
            menus = new.menus
        }
        arrange(now: now)
    }

    private func program(of pid: Int32) -> Int32? {
        if let known = programs[pid] { return known }
        let found = CursorDesk.program(of: pid, among: Set(desk.windows.map(\.pid)))
        programs[pid] = found
        return found
    }

    private func cursor(_ id: String) -> LiveCursor? { shown.first { $0.id == id } }

    /// Words of `cursor.json`'s `moves` that no AI and no kind of work says.
    private static let anyStep = "step", pickedUp = "picked-up", putDown = "put-down", looksUp = "looks-up", waves = "waves"
    /// How the id of an AI begins that is known by its chat.
    static let byChat = "session:"
    /// How far your hand moves before it carries, and how much around it is yours meanwhile.
    private static let carryAfter: CGFloat = 4
    private static let graspAround: CGFloat = 40
    /// So long after a click another one can still be its second.
    private static let twoClicks = 0.5
    private static let goodbyeSeconds = 0.4
    private static let lookEvery = 0.5
    private static let lookWhileMoving = 0.05
    /// So long after macOS tells of a menu its window can still be on its way.
    private static let menuTakes = 0.4
    /// So long before a menu is seen an AI can have pressed what opened it.
    private static let menuFollows = 2.0
    /// How soon it asks again while your pointer moves beside a cursor. Well under `seconds.rest`, so it knows in time.
    private static let askEvery = 0.08
    private static let controlsAsked = 12
}

extension Command {
    /// What it is called in `cursor.json`'s `moves`. Nil: a cursor only goes there.
    var asAMove: String? {
        switch self {
        case .click, .double, .pressElement, .holdMouse, .releaseMouse: "clicks"
        case .type, .typeElement, .press, .hold, .release: "types"
        case .scroll: "scrolls"
        case .drag: "drags"
        case .pointAt, .pointElement: "points"
        case .inspect: "looks"
        default: nil
        }
    }

    /// Where it ends, when that is not where it began.
    var end: (x: Int, y: Int)? {
        if case .drag(_, _, let x, let y) = self { (x, y) } else { nil }
    }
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
