import CoreGraphics
import ScreenLookMacChrome
import XdiveCore

/// "Yo, look over here." You wave with your pointer: what you waved at gets a ring, everybody turns their head to you, and one of them
/// comes and looks at it with you. Or you take somebody's cursor and hold it over something until it asks "This one?". They hear of it,
/// say what they see, and go back to their work. While friends see your screen a wave is for them, unless an AI stands right there.
@MainActor
public final class LookHere {
    /// Rows of the look (`wave.json`). What each means stands there.
    public struct Numbers: LookRows, Equatable {
        public static var key: String { "wave" }
        public struct Part: Codable, Equatable, Sendable { public var wide: Double, high: Double }
        public var wave: HandWave.Numbers
        public var around: Part
        public var near: Double, still: Double, leaves: Double
        public var heads: Double, late: Double, comes: Double, holds: Double, tells: Double, away: Double, waits: Double, lingers: Double
    }

    /// Who looks at something with you.
    public private(set) var who: ActorSeen?
    /// Whom you mean when nobody has a cursor on your screen.
    public var whom: (() -> ActorSeen?)?
    /// What your own cursor goes by while friends see this screen. Nil: nobody does.
    public var nameForFriends: (() -> String?)?
    /// Somebody has you by the sleeve, and you shake them off. False: nobody does.
    public var shakesOff: (() -> Bool)?
    /// Tells them to look. False: they can't be reached.
    public var tell: ((ActorSeen) async -> Bool)?

    private enum Step {
        /// You hold them over something that has yet to say what it is.
        case isHeldOver
        /// It has. Let go, and you meant this.
        case asks
        case looksUp
        /// Stay for a moment, and they hear of it.
        case isThere
        case isTold, hasSaidIt
    }
    private var step = Step.looksUp
    /// You wave at your friends, and they come if they want to.
    private var isForFriends = false
    private var welcomed: Set<String> = []
    /// The same AI may be looking at the next thing by the time it answers.
    private(set) var turn = 0
    private var stayedSince: Double?
    /// When that began, and when you were last beside it.
    private var since = 0.0, there = 0.0
    /// Where your hand meant it, and how far it goes from there with a cursor until it means something else.
    private var place = CGPoint.zero, reach = 0.0
    /// Where your hand holds still, since when, and what time it is.
    private var stillAt = CGPoint.zero, stillSince = 0.0, now = 0.0
    private var wave: HandWave
    private var carrying: String?
    private let cursors: LiveCursors
    private let hand: HandMarks
    private let numbers: Numbers

    init(cursors: LiveCursors, hand: HandMarks, numbers: Numbers = MacLook.current.rows()) {
        (self.cursors, self.hand, self.numbers) = (cursors, hand, numbers)
        wave = HandWave(numbers.wave)
    }

    /// Once a frame. `isAsking`: you are writing something to them. `isPenOut`: your hand draws, whatever way it goes.
    func step(pointer: CGPoint, pressed: Bool, isAsking: Bool, isPenOut: Bool = false, now: Double) {
        self.now = now
        let carried = cursors.inYourHand
        if carrying != carried?.id {
            carrying = carried?.id
            wave.stop()
        }
        if far(pointer, stillAt) > numbers.still { (stillAt, stillSince) = (pointer, now) }
        if isPenOut || hand.holdsSomething || pressed && carried == nil {
            wave.stop()  // you draw, ask about something, or drag something else
        } else if let line = wave.move(to: pointer, now: now) {
            waved(line, with: carried)
        } else if let carried, now - stillSince >= numbers.holds, !isHeldOver {
            begin(.isHeldOver, carried.actor, at: pointer, reach: numbers.leaves, on: carried.place.tip, Self.dot(carried.place.tip))
        }
        guard who != nil || isForFriends else { return }
        let near = far(pointer, place) <= numbers.near
        if near || hand.isHeld || isAsking { there = now }
        guard let who else {
            if nameForFriends?() == nil || now - since >= numbers.waits || now - there > numbers.away { over() }
            return
        }
        if near && !hand.isHeld && !isAsking {
            if stayedSince == nil { stayedSince = now }
        } else {
            stayedSince = nil
        }
        switch step {
        case .isHeldOver where carried == nil, .isHeldOver where far(pointer, place) > reach, .asks where carried != nil && far(pointer, place) > reach: over()
        case .isHeldOver where hand.rings.last?.thing.names.isEmpty == false: ask(who)
        case .asks where carried == nil && come(who): look(who)
        case .looksUp where now - since >= numbers.comes && come(who): step = .isThere
        case .isThere where now - there > numbers.away: over()
        case .isThere where stayedSince.map({ now - $0 >= numbers.tells }) == true: look(who)
        case .isTold where cursors.saidAt(who).map { $0 > since } ?? false: (step, since) = (.hasSaidIt, now)
        case .isTold where now - since > numbers.waits: over()
        case .hasSaidIt where cursors.saidAt(who) != nil || hand.isHeld || isAsking: since = now
        case .hasSaidIt where now - since > numbers.lingers: over()
        default: break
        }
    }

    /// They got what you wrote or said to them. If they look at something with you, that was about it.
    func heard(_ actor: ActorSeen, turn: Int) {
        guard turn == self.turn, actor.id == who?.id else { return }
        (step, since) = (.isTold, now)
        cursors.act("hears", at: nil, by: actor.id, now: now)
    }

    /// A friend came to what you waved at.
    func came(_ friend: LiveCursor) {
        guard isForFriends, let whose = friend.whose, welcomed.insert(whose).inserted else { return }
        cursors.yours(does: "met", now: now)
    }

    func stopCallingFriends() {
        if isForFriends { over() }
    }

    /// You mean the middle of where your hand goes to and fro.
    private func waved(_ line: [CGPoint], with carried: LiveCursor?) {
        let swing = HandLoops.box(line), middle = CGPoint(x: swing.midX, y: swing.midY)
        guard shakesOff?() != true, !cursors.isWatched(middle) else { return }
        if carried == nil, let name = nameForFriends?(), cursors.nearest(to: middle, within: numbers.near) == nil { return call(line, at: middle, as: name) }
        guard let next = carried?.actor ?? cursors.nearest(to: middle) ?? whom?() else { return }
        if next.id == who?.id, !isHeldOver, far(middle, place) <= numbers.near {
            cursors.act("is-here", at: nil, by: next.id, now: now)
            return
        }
        let tip = carried == nil ? middle : cursors.carriedTip(at: middle)
        begin(carried == nil ? .looksUp : .asks, next, at: middle, reach: numbers.leaves + hypot(swing.width, swing.height) / 2, on: tip, line)
        cursors.turnHeads(to: middle, each: numbers.heads, late: numbers.late, now: now)
        cursors.expect(next)
        guard carried != nil else { return }
        cursors.act("shaken", at: nil, by: next.id, now: now)
        ask(next)
    }

    /// Your friends see your own cursor wave there. What it does travels with it, and each of them decides.
    private func call(_ line: [CGPoint], at middle: CGPoint, as name: String) {
        // A visitor may already be taking your arrow along.
        guard isForFriends || cursors.yours == nil else { return }
        if !isForFriends { over() }
        welcomed.removeAll()
        (isForFriends, since, there, place) = (true, now, now, middle)
        hand.waved(line, at: middle, around: CGSize(width: numbers.around.wide, height: numbers.around.high))
        cursors.turnHeads(to: middle, each: numbers.heads, late: numbers.late, now: now)
        cursors.yours = name
        cursors.yours(does: "waves", now: now)
    }

    private func begin(_ step: Step, _ next: ActorSeen, at place: CGPoint, reach: Double, on point: CGPoint, _ line: [CGPoint]) {
        if isForFriends || who.map({ $0.id != next.id }) ?? false { over() }
        turn += 1
        stayedSince = nil
        (who, self.step, since, there, self.place, self.reach) = (next, step, now, now, place, reach)
        hand.waved(line, at: point, around: CGSize(width: numbers.around.wide, height: numbers.around.high))
    }

    private var isHeldOver: Bool { who != nil && (step == .isHeldOver || step == .asks) }

    private func ask(_ who: ActorSeen) {
        step = .asks
        cursors.expect(who)
        cursors.act("asks", at: nil, by: who.id, now: now)
    }

    /// To the near corner of what you mean, or beside your pointer when that is far. False: they can't come here, so it is over.
    private func come(_ who: ActorSeen) -> Bool {
        let thing = hand.rings.last?.thing.rect, corner = thing.map { CGPoint(x: $0.maxX, y: $0.maxY) }
        if cursors.come(who, to: corner.flatMap { far($0, place) <= numbers.near ? $0 : nil }, now: now) { return true }
        over()
        return false
    }

    private func look(_ who: ActorSeen) {
        (step, since) = (.isTold, now)
        guard let tell else { return }
        Task { [turn] in
            guard turn == self.turn, await !tell(who), turn == self.turn else { return }
            (step, since) = (.hasSaidIt, now)
            cursors.act("cannot-come", at: nil, by: who.id, now: now)
        }
    }

    private func over() {
        turn += 1
        if let who { cursors.go(who) }
        if isForFriends { cursors.yours = nil }
        (who, isForFriends) = (nil, false)
        // What you drew meanwhile is still yours to ask about.
        if !hand.holdsSomething { hand.done() }
    }

    private func far(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    /// A small ring round the tip of a cursor, before it knows what lies there.
    private static func dot(_ tip: CGPoint) -> [CGPoint] {
        stride(from: 0.0, to: 2 * .pi, by: .pi / 12).map { CGPoint(x: tip.x + 12 * cos($0), y: tip.y + 12 * sin($0)) }
    }
}
