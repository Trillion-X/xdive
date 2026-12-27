import CoreGraphics
import Foundation
import ScreenLookMacChrome

private struct TouchRows: LookRows {
    static let key = "cursor"
    struct Contact: Codable, Sendable { let approach, clearance, bounce, depth, down: Double }
    let contact: Contact
}

/// The Drop's flight from S to T: a quadratic Bezier that always arcs over
/// (up the screen) to the target of an action. Coordinates are
/// Quartz global points (Y down). Pure math, unit tested.
public struct Flight: Equatable, Sendable {
    public var start: CGPoint
    public var control: CGPoint
    public var end: CGPoint
    public var duration: Double
    public var startTime: Double
    private(set) var preview = false

    public static func plan(from s: CGPoint, to t: CGPoint, at time: Double) -> Flight {
        let dx = t.x - s.x, dy = t.y - s.y
        let d = max(0.001, hypot(dx, dy))
        let mid = CGPoint(x: (s.x + t.x) / 2, y: (s.y + t.y) / 2)
        // The two unit normals of S->T; pick the one pointing up the screen (negative Y).
        var n = CGPoint(x: -dy / d, y: dx / d)
        if n.y > 0 || (n.y == 0 && n.x > 0) { n = CGPoint(x: -n.x, y: -n.y) }
        let lift = Theme.Buddy.arcLift(d)
        let c = CGPoint(x: mid.x + n.x * lift, y: mid.y + n.y * lift)
        return Flight(start: s, control: c, end: t, duration: Theme.Buddy.flightDuration(d), startTime: time)
    }

    public static func easeInOutCubic(_ u: Double) -> Double {
        u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
    }

    /// Linear progress 0...1 at `time`.
    public func progress(at time: Double) -> Double { min(max((time - startTime) / duration, 0), 1) }
    public func finished(at time: Double) -> Bool { time >= startTime + duration }

    public func point(_ e: Double) -> CGPoint {
        let a = (1 - e) * (1 - e), b = 2 * (1 - e) * e, c = e * e
        return CGPoint(x: a * start.x + b * control.x + c * end.x, y: a * start.y + b * control.y + c * end.y)
    }

    public func tangent(_ e: Double) -> CGPoint {
        CGPoint(x: 2 * (1 - e) * (control.x - start.x) + 2 * e * (end.x - control.x),
                y: 2 * (1 - e) * (control.y - start.y) + 2 * e * (end.y - control.y))
    }

    /// Position, tilt (degrees) and scale of the Drop at `time`.
    public func pose(at time: Double) -> (point: CGPoint, tilt: Double, scale: Double) {
        let u = progress(at: time)
        let e = preview ? 1 - pow(1 - u, 3) : Self.easeInOutCubic(u)
        let tan = tangent(e)
        // Rotate toward travel; the Drop's tip points up-left (-135 deg) at rest.
        var angle = atan2(tan.y, tan.x) * 180 / .pi + 135
        while angle > 180 { angle -= 360 }
        while angle < -180 { angle += 360 }
        let w = sin(.pi * u)
        let tilt = max(-Theme.Buddy.maxTilt, min(Theme.Buddy.maxTilt, angle * w))
        return (point(e), tilt, 1 + 0.12 * w)
    }

    private static let contact = MacLook.current.rows(TouchRows.self).contact
    public static var clickPressDuration: Double { contact.bounce }

    /// Use the chosen speed for the approach. Input can cut it short once approved.
    mutating func approach() {
        preview = true
        duration = min(duration, Self.contact.approach / Theme.Buddy.speed.factor)
    }

    /// Even a long confirmation stops short of contact. The final step belongs to the input.
    static func waiting(from start: CGPoint, for target: CGPoint) -> CGPoint {
        let dx = start.x - target.x, dy = start.y - target.y
        let distance = hypot(dx, dy)
        guard distance > contact.clearance else { return start }
        return CGPoint(x: target.x + dx * contact.clearance / distance, y: target.y + dy * contact.clearance / distance)
    }

    public static func clickPressScale(
        elapsed: Double,
        duration: Double = clickPressDuration,
        reduceMotion: Bool = Theme.Motion.reduce
    ) -> CGFloat {
        guard !reduceMotion,
              elapsed.isFinite,
              duration.isFinite,
              duration > 0,
              elapsed >= 0,
              elapsed < duration else {
            return 1.0
        }
        let u = elapsed / duration
        let down = contact.down
        let shaped = u < down ? u / down : 1 - easeInOutCubic((u - down) / (1 - down))
        return CGFloat(1 - contact.depth * shaped)
    }
}

/// How one cursor moves: a flight along an arc to a new place, or a pull after something that moves: soft after a window
/// that is dragged, close behind a friend's hand.
public struct CursorGlideState: Equatable, Sendable {
    public private(set) var current: CGPoint
    public private(set) var target: CGPoint
    private var velocity = CGPoint.zero
    private var flight: Flight?
    /// How many seconds it stays behind what it follows.
    private var behind = 0.0

    public init(initialPoint: CGPoint) {
        current = initialPoint
        target = initialPoint
    }

    public var isMoving: Bool { flight != nil || current != target }
    /// On its way to somewhere else. It may also move because it goes along with something.
    public var isFlying: Bool { flight != nil }
    public func secondsLeft(at time: Double) -> Double { flight.map { max(0, $0.startTime + $0.duration - time) } ?? 0 }

    /// Flies to `destination`. With reduced motion it is there at once.
    public mutating func glide(to destination: CGPoint, at time: Double, reduceMotion: Bool = Theme.Motion.reduce) {
        guard destination.x.isFinite, destination.y.isFinite, destination != target else { return }
        target = destination
        velocity = .zero
        let isNear = hypot(destination.x - current.x, destination.y - current.y) < 1.5
        if reduceMotion || isNear { current = destination }
        flight = current == destination ? nil : Flight.plan(from: current, to: destination, at: time)
    }

    mutating func approach() { flight?.approach() }

    /// Goes along with something that moves, some seconds behind it. A flight on its way lands at the new place.
    public mutating func follow(to destination: CGPoint, behind seconds: Double, reduceMotion: Bool = Theme.Motion.reduce) {
        guard destination.x.isFinite, destination.y.isFinite else { return }
        target = destination
        behind = seconds
        if reduceMotion { current = destination }
        flight?.end = destination
    }

    /// Moves on by `dt` seconds, to where it is at `time`.
    public mutating func advance(dt: Double, now time: Double) {
        if let flight {
            current = flight.pose(at: time).point
            if flight.finished(at: time) {
                current = target
                self.flight = nil
            }
        } else if hypot(target.x - current.x, target.y - current.y) <= 0.35 || dt <= 0 || behind <= 0 {
            current = target
            velocity = .zero
        } else {
            // A spring that never swings past, worked out exactly, so it is the same at any frame rate.
            let pull = 2 / behind, left = exp(-pull * dt)
            func pulled(_ at: CGFloat, _ speed: CGFloat, to target: CGFloat) -> (CGFloat, CGFloat) {
                let away = at - target, push = (speed + pull * away) * dt
                return (target + (away + push) * left, (speed - pull * push) * left)
            }
            (current.x, velocity.x) = pulled(current.x, velocity.x, to: target.x)
            (current.y, velocity.y) = pulled(current.y, velocity.y, to: target.y)
        }
    }
}
