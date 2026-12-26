import CoreGraphics
import ScreenLookMacChrome
import XdiveCore

/// "Yo, look over here", when it is a friend who waves. Their cursor comes to yours, takes it by the sleeve and pulls towards what they
/// mean. Your mouse stays yours: what they pull at is only drawn, and it gives like rubber while you go on. Click them, or go there, and
/// your cursor flies along and stays beside theirs until you move. Shake them off, or do nothing, and they let go.
@MainActor
public final class CalledOver {
    /// Rows of the look (`called.json`). What each means stands there.
    public struct Numbers: LookRows, Equatable {
        public static var key: String { "called" }
        public struct Beside: Codable, Equatable, Sendable { public var x: Double, y: Double }
        public var waits: Double, holds: Double, rests: Double, together: Double, betweenMoves: Double
        public var near: Double, sleeve: Double, pull: Double, beat: Double, every: Double
        public var beside: Beside, behind: Double, moves: Double
    }

    /// What your own cursor goes by.
    public var name: (() -> String?)?

    private enum Step {
        /// You are busy, and they don't tear you out of it.
        case waits
        case comes, pulls
        /// You look at it together.
        case isThere
    }
    private var step = Step.waits
    private var friend: (id: String, whose: String)?
    /// Your own wave ends before your arrow is lent to a visitor.
    var onCome: (() -> Void)?
    private var since = 0.0, pullsSince = 0.0, now = 0.0
    /// Where they have you by the sleeve, and where your hand was when you went along.
    private var grip = CGPoint.zero, leftAt = CGPoint.zero, pointer = CGPoint.zero
    /// Until when somebody who pulled at you doesn't do it again.
    private var rests: [String: Double] = [:]
    private let cursors: LiveCursors
    private let numbers: Numbers

    init(cursors: LiveCursors, numbers: Numbers = MacLook.current.rows()) { (self.cursors, self.numbers) = (cursors, numbers) }

    /// A friend waves at something on your screen.
    func wave(from friend: LiveCursor) {
        guard self.friend == nil, let whose = friend.whose, now >= rests[whose] ?? 0 else { return }
        guard let there = cursors.tip(of: friend), far(pointer, there) > numbers.near else { return }
        (self.friend, step, since) = ((friend.id, whose), .waits, now)
    }

    /// Once a frame. `isBusy`: you type, draw, drag or write to somebody, or a film fills your screen.
    func step(pointer: CGPoint, isBusy: @autoclosure () -> Bool, now: Double) {
        (self.pointer, self.now) = (pointer, now)
        guard let id = friend?.id else { return }
        guard let friend = cursors.visitorCandidate(id), let there = cursors.tip(of: friend) else { return over() }
        switch step {
        case .waits where now - since > numbers.waits: self.friend = nil
        case .waits where !isBusy(): come(friend, there)
        case .comes, .pulls:
            if now - since >= numbers.holds { return over() }
            // They can point at your hand. Only you can take it there.
            if far(pointer, leftAt) > numbers.moves, far(pointer, there) <= numbers.near { return look(friend, there) }
            if step == .comes, !friend.place.isFlying { (step, pullsSince) = (.pulls, now) }
            pull(friend, there)
        case .isThere where now - since >= numbers.together || far(pointer, leftAt) > numbers.moves: over()
        case .isThere: cursors.yours(goesAlong: beside(there), behind: numbers.behind)
        default: break
        }
    }

    /// You click them: yes. False: they don't pull at you.
    @discardableResult
    func yes(_ who: LiveCursor) -> Bool {
        guard friend?.id == who.id, step == .comes || step == .pulls,
              cursors.visitorCandidate(who.id) === who, let there = cursors.tip(of: who) else { return false }
        look(who, there)
        return true
    }

    /// You shake them off. False: nobody has you by the sleeve.
    func no() -> Bool {
        guard friend != nil, step == .comes || step == .pulls else { return false }
        over()
        return true
    }

    private func come(_ friend: LiveCursor, _ there: CGPoint) {
        guard let name = name?() else { return self.friend = nil }
        onCome?()
        (step, since, leftAt) = (.comes, now, pointer)
        let way = way(to: there)
        grip = CGPoint(x: pointer.x + way.dx * numbers.sleeve / 2, y: pointer.y + way.dy * numbers.sleeve / 2)
        cursors.yours = name
        cursors.visit(friend, at: grip, onLeft: way.dx < 0, now: now)
    }

    /// They hold on: where they stand they stay, until your sleeve is as long as it gets. Then you drag them along.
    private func pull(_ friend: LiveCursor, _ there: CGPoint) {
        let away = far(grip, pointer), way = way(to: there)
        if away > numbers.sleeve {
            grip = CGPoint(x: pointer.x + (grip.x - pointer.x) / away * numbers.sleeve, y: pointer.y + (grip.y - pointer.y) / away * numbers.sleeve)
        }
        // Two pulls, and a rest. None while you are about to click them.
        let time = (now - pullsSince).truncatingRemainder(dividingBy: numbers.every), isPulling = step == .pulls && time < 2 * numbers.beat && !cursors.isOnVisitor && !Theme.Motion.reduce
        let much = isPulling ? numbers.pull * pow(sin(.pi * time / numbers.beat), 2) : 0
        cursors.visit(friend, at: CGPoint(x: grip.x + way.dx * much, y: grip.y + way.dy * much), onLeft: way.dx < 0, now: now)
        cursors.pullYours(to: step == .pulls && !Theme.Motion.reduce ? friend.place.tip : nil)
    }

    private func look(_ friend: LiveCursor, _ there: CGPoint) {
        (step, since, leftAt) = (.isThere, now, pointer)
        cursors.leaveYou(friend.id, now: now)
        cursors.pullYours(to: nil)
        cursors.yours(does: "looks-with-you", at: beside(there), now: now)
    }

    private func over() {
        guard let friend else { return }
        self.friend = nil
        guard step != .waits else { return }
        if step != .isThere { cursors.leaveYou(friend.id, now: now) }
        rests[friend.whose] = now + numbers.rests
        cursors.yours = nil
    }

    private func beside(_ there: CGPoint) -> CGPoint { CGPoint(x: there.x + numbers.beside.x, y: there.y + numbers.beside.y) }
    private func way(to there: CGPoint) -> CGVector {
        let far = max(1, far(there, pointer))
        return CGVector(dx: (there.x - pointer.x) / far, dy: (there.y - pointer.y) / far)
    }
    private func far(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
