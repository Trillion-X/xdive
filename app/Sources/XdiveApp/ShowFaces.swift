import CoreGraphics
import SwiftUI
import XdiveCore
import XdiveRoomKit

/// How one of the three cursors lives from moment to moment, following `how-they-move.json` and the film's motion: its tip tracks
/// `Doing.rest` (radially inward during the orbit & punch, and straight along the live spotlight beam at the top) with smooth
/// shortest-angle damped tracking, bends a little like rubber, looks where it is going or at whoever it is told to, and lets its eyes
/// wander when nothing happens. Its tip is always exactly where the scene wants it.
struct FaceMotion {
    /// What the scene wants of it now.
    struct Doing {
        var tip: CGPoint
        /// From its tip to between its feet.
        var tall: Double
        /// Desired screen tip pointing angle in degrees (`0` = right, `+90` = down, `±180` = left, `-90` = up).
        var rest: Double
        var look: CGPoint?
        var shut = 0.0, wide = 0.0, laugh = 0.0
        /// A click that goes through it.
        var hop = 0.0
        /// The scene's own speed, for a picture of one moment.
        var speed = CGVector.zero
    }

    /// Deterministic PRNG so each cursor wanders consistently.
    private struct Dice {
        var seed: Int32
        init(_ seed: Int) { self.seed = Int32(truncatingIfNeeded: seed) }
        mutating func next() -> Double {
            seed = seed &+ 0x6d2b_79f5
            var t = UInt32(bitPattern: seed)
            t = (t ^ (t >> 15)) &* (t | 1)
            t = (t &+ ((t ^ (t >> 7)) &* (t | 61))) ^ t
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }
    }

    private var idle: Dice
    private var at: CGPoint?
    private var time: Double
    private var turn = 0.0, spin = 0.0, lastWant: Double?, bend = 0.0, bending = 0.0, stretch = 1.0, press = 0.0
    private var shut = 0.0, wide = 0.0, laugh = 0.0
    private var stay = 0.0, wander = CGVector.zero, gaze = CGVector.zero

    init(_ id: String) {
        let seed = id.unicodeScalars.reduce(7) { $0 * 31 + Int($1.value) } % 9973
        var roll = Dice(seed * 7919 + 11)
        (idle, time) = (Dice(seed * 104_729 + 5), roll.next() * 20)
    }

    /// One small step in time. `still`: a picture of one moment, where everything already is where it goes.
    mutating func step(_ dt: Double, _ d: Doing, motion: Show.LivingMotion, still: Bool = false) {
        let fresh = still || at == nil, tall = max(d.tall, 1)
        var v = still ? d.speed : at.map { CGVector(dx: (d.tip.x - $0.x) / dt, dy: (d.tip.y - $0.y) / dt) } ?? .zero
        // A cut in the picture is no flight.
        let cut = hypot(v.dx, v.dy) > 14000
        if cut { v = .zero }
        (at, time) = (d.tip, time + dt)
        let currentRad = (fresh || cut ? d.rest : turn) * .pi / 180
        let along = (v.dx * cos(currentRad) + v.dy * sin(currentRad)) / tall
        let side = (-v.dx * sin(currentRad) + v.dy * cos(currentRad)) / tall
        let to = d.look.map { CGVector(dx: $0.x - d.tip.x, dy: $0.y - d.tip.y) }, far = to.map { hypot($0.dx, $0.dy) }.map { $0 > 0 ? $0 : 1 } ?? 1
        let sway = motion.rest.sway * 0.4 * (0.7 * sin(time * 1.31) + 0.3 * sin(time * 2.17 + 1))
        let leanAt = max(motion.fly.lean.at, 0.5)
        let want = Self.wrapAngle(d.rest + sway + motion.fly.lean.most * 0.25 * Self.clamp(side / leanAt))
        if fresh || cut {
            (turn, spin, lastWant) = (want, 0, want)
        } else {
            let wantSpeed = lastWant.map { min(max(Self.shortestAngle(want - $0) / max(dt, 1e-4), -720), 720) } ?? 0
            let diff = Self.shortestAngle(want - turn)
            spin += (240 * diff - 28 * (spin - wantSpeed)) * dt
            turn = Self.wrapAngle(turn + spin * dt)
            lastWant = want
        }
        // Rubber: the feet come a moment later than the tip.
        let bent = Self.clamp(side / 11) * motion.fly.bend
        if fresh || cut { (bend, bending) = (still ? bent : 0, 0) } else { bending += (260 * (bent - bend) - 15 * bending) * dt; bend += bending * dt }
        stretch = 1 + motion.fly.stretch * min(max(along / 11, -0.4), 1)
        let k = fresh ? 1 : 1 - exp(-dt * 30)
        let eyeK = fresh ? 1 : 1 - exp(-dt * motion.eyes.quick)
        shut += (d.shut - shut) * k
        wide += (d.wide - wide) * k
        laugh += (d.laugh - laugh) * k
        press += (min(1.2, d.hop) - press) * (fresh ? 1 : 1 - exp(-dt * 42))
        // Eyes never stand still: they jump to something else every second or so, and when it runs they are on the way.
        stay -= dt
        if stay < 0 {
            stay = 0.45 + idle.next() * 1.7
            let isFar = idle.next() < 0.35
            wander = CGVector(dx: (idle.next() * 2 - 1) * (isFar ? 0.85 : 0.28), dy: (idle.next() * 2 - 1) * (isFar ? 0.45 : 0.16))
        }
        let fast = hypot(v.dx, v.dy), run = min(fast / tall / 7, 1), way = fast > 0 ? fast : 1
        let goal = to.map { to in CGVector(dx: min(far / (1.4 * tall), 1) * to.dx / far, dy: min(far / (1.4 * tall), 1) * to.dy / far) }
            ?? CGVector(dx: Show.mix(wander.dx, v.dx / way, run), dy: Show.mix(wander.dy, v.dy / way, run))
        gaze = CGVector(dx: gaze.dx + (goal.dx - gaze.dx) * eyeK, dy: gaze.dy + (goal.dy - gaze.dy) * eyeK)
    }

    /// What there is to draw of it now: rotates smoothly around its tip from its painted natural axis (`-90 + rest.turn`) to `turn`.
    func pose(_ who: CursorFaces.Who, _ d: Doing, motion: Show.LivingMotion) -> CursorFaces.Pose {
        var pose = CursorFaces.Pose(who: who, tip: d.tip, tall: d.tall)
        let naturalDeg = -90.0 + motion.rest.turn
        pose.turn = Self.shortestAngle(turn - naturalDeg) * .pi / 180
        pose.bend = bend
        (pose.across, pose.along) = (1 + 0.13 * press, stretch * (1 - 0.17 * press))
        (pose.shut, pose.wide, pose.laugh, pose.gaze) = (shut, wide, laugh, gaze)
        return pose
    }

    /// With Reduce Motion it points steadily right where the scene aims (`d.rest`), with zero sway or spring overshoot.
    static func calm(_ who: CursorFaces.Who, _ d: Doing, motion: Show.LivingMotion) -> CursorFaces.Pose {
        var pose = CursorFaces.Pose(who: who, tip: d.tip, tall: d.tall)
        let naturalDeg = -90.0 + motion.rest.turn
        pose.turn = Self.shortestAngle(d.rest - naturalDeg) * .pi / 180
        (pose.wide, pose.laugh) = (d.wide, d.laugh)
        return pose
    }

    private static func clamp(_ v: Double) -> Double { min(max(v, -1), 1) }
    private static func wrapAngle(_ deg: Double) -> Double {
        var a = deg.truncatingRemainder(dividingBy: 360)
        if a > 180 { a -= 360 }
        if a < -180 { a += 360 }
        return a
    }
    private static func shortestAngle(_ deg: Double) -> Double { wrapAngle(deg) }
}

/// Keeps each cursor's motion from one frame to the next. A picture of one moment, or a jump in time, starts each one afresh.
@MainActor final class FaceHerd: ObservableObject {
    private var all: [String: (motion: FaceMotion, alive: Double, tip: CGPoint)] = [:]

    func poses(for trio: Show.TrioNow, motion: Show.LivingMotion, isStill: Bool) -> [CursorFaces.Pose] {
        trio.cursors.map { cursor -> CursorFaces.Pose in
            let who = CursorFaces.Who(rawValue: cursor.id) ?? .orange, d = Self.doing(cursor, trio: trio, motion: motion)
            if trio.isCalm { return FaceMotion.calm(who, d, motion: motion) }
            let last = all[cursor.id], passed = cursor.alive - (last?.alive ?? cursor.alive)
            var one = last?.motion ?? FaceMotion(cursor.id)
            if isStill || last == nil || passed < 0 || passed > 0.25 {
                one = FaceMotion(cursor.id)
                one.step(1 / 120, d, motion: motion, still: true)
            } else if let last, passed > 0 {
                // The scene is followed in small fixed steps, its tip on the way between the two frames.
                let steps = Int((passed * 120).rounded(.up))
                for at in 1...steps {
                    var between = d
                    between.tip = Show.mix(last.tip, d.tip, Double(at) / Double(steps))
                    one.step(passed / Double(steps), between, motion: motion)
                }
            }
            if !isStill { all[cursor.id] = (one, cursor.alive, cursor.tip) }
            return one.pose(who, d, motion: motion)
        }
    }

    /// The scene's cursor as the motion wants it: points its tip along `cursor.aimDeg`.
    static func doing(_ cursor: Show.TrioCursorNow, trio: Show.TrioNow, motion: Show.LivingMotion) -> FaceMotion.Doing {
        return FaceMotion.Doing(
            tip: cursor.tip, tall: Double(cursor.tall), rest: cursor.aimDeg, look: cursor.lookAt,
            shut: cursor.face == .shut ? 1 : 0, wide: cursor.face == .wide ? 1 : 0, laugh: cursor.face == .laugh ? 1 : 0,
            hop: trio.isCalm ? 0 : cursor.clickPulse, speed: cursor.speed
        )
    }
}

/// One of the three where its tip is, with the soft shadow the film gives them.
struct TrioFaceView: View {
    let pose: CursorFaces.Pose

    var body: some View {
        // Room for it at any turn, bend and squash, and for its shadow.
        let reach = pose.tall * 1.5
        Canvas { context, _ in
            var pose = pose
            pose.tip = CGPoint(x: reach, y: reach)
            context.addFilter(.shadow(color: Color(red: 8 / 255, green: 16 / 255, blue: 44 / 255).opacity(0.42), radius: 0.035 * pose.tall, y: 0.035 * pose.tall))
            context.drawLayer { layer in layer.withCGContext { CursorFaces.shared.draw(pose, in: $0) } }
        }
        .frame(width: reach * 2, height: reach * 2)
        .position(pose.tip)
        .allowsHitTesting(false)
    }
}
