import CoreGraphics
import Foundation

/// The Drop's flight from S to T: a quadratic Bezier that always arcs over
/// (up the screen) to the target of an action. Coordinates are
/// Quartz global points (Y down). Pure math, unit tested.
public struct Flight: Equatable, Sendable {
    public var start: CGPoint
    public var control: CGPoint
    public var end: CGPoint
    public var duration: Double
    public var startTime: Double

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
        let e = Self.easeInOutCubic(u)
        let tan = tangent(e)
        // Rotate toward travel; the Drop's tip points up-left (-135 deg) at rest.
        var angle = atan2(tan.y, tan.x) * 180 / .pi + 135
        while angle > 180 { angle -= 360 }
        while angle < -180 { angle += 360 }
        let w = sin(.pi * u)
        let tilt = max(-Theme.Buddy.maxTilt, min(Theme.Buddy.maxTilt, angle * w))
        return (point(e), tilt, 1 + 0.12 * w)
    }

    /// Subtle, crisp cursor press scale bounce on click arrival (`1.0 -> 0.86 -> 1.0`).
    /// Replaces the retired legacy red water-droplet ripple ring with tactile pointer feedback.
    public static let clickPressDuration: Double = 0.22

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
        // Fast crisp press down over the first 30%, smooth spring release over the remaining 70%.
        let shaped: Double
        if u < 0.30 {
            shaped = u / 0.30
        } else {
            let release = (u - 0.30) / 0.70
            shaped = 1.0 - easeInOutCubic(release)
        }
        return CGFloat(1.0 - 0.14 * shaped)
    }
}

/// Persistent smooth-gliding state for one on-screen multiplayer cursor.
/// Glides smoothly to target coordinates via cubic Bezier / critically-damped interpolation,
/// performs a crisp pointer press bounce on click arrival, and stays visibly parked on screen.
public struct CursorGlideState: Equatable, Sendable {
    public var current: CGPoint
    public var target: CGPoint
    public var velocity: CGPoint = .zero
    public var flight: Flight?
    public var triggerPressOnArrival: Bool = false
    public var pressStart: Double?

    public init(initialPoint: CGPoint) {
        self.current = initialPoint
        self.target = initialPoint
    }

    /// Starts a smooth glide toward `destination`, parking permanently at `destination` upon arrival.
    public mutating func glide(
        to destination: CGPoint,
        at time: Double,
        triggerPressOnArrival: Bool = false,
        reduceMotion: Bool = Theme.Motion.reduce
    ) {
        guard destination.x.isFinite, destination.y.isFinite else { return }
        target = destination
        let dist = hypot(destination.x - current.x, destination.y - current.y)
        if reduceMotion || dist < 1.5 {
            current = destination
            velocity = .zero
            flight = nil
            self.triggerPressOnArrival = false
            if triggerPressOnArrival {
                pressStart = time
            }
            return
        }
        self.triggerPressOnArrival = triggerPressOnArrival
        velocity = .zero
        flight = Flight.plan(from: current, to: destination, at: time)
    }

    /// Triggers an immediate crisp pointer press scale bounce at the cursor's current location.
    public mutating func triggerPress(at time: Double) {
        pressStart = time
    }

    /// Advances the cursor glide & click press bounce by `dt` seconds at `time`.
    /// Returns the rendered point, pointer press scale, and whether another animation frame is needed.
    public mutating func advance(
        dt: Double,
        now time: Double,
        reduceMotion: Bool = Theme.Motion.reduce
    ) -> (point: CGPoint, pressScale: CGFloat, animating: Bool) {
        var animating = false

        if let f = flight {
            let pz = f.pose(at: time)
            current = pz.point
            if f.finished(at: time) {
                current = f.end
                target = f.end
                flight = nil
                velocity = .zero
                if triggerPressOnArrival {
                    triggerPressOnArrival = false
                    pressStart = time
                    animating = !reduceMotion
                }
            } else {
                animating = true
            }
        } else {
            let dx = target.x - current.x
            let dy = target.y - current.y
            let dist = hypot(dx, dy)
            if dist > 0.35 {
                if reduceMotion || dt <= 0 || !dt.isFinite {
                    current = target
                    velocity = .zero
                } else {
                    let step = min(0.05, dt)
                    let k = 180.0
                    let damp = 2.0 * sqrt(k) * 0.92
                    let ax = k * Double(dx) - damp * Double(velocity.x)
                    let ay = k * Double(dy) - damp * Double(velocity.y)
                    velocity = CGPoint(x: Double(velocity.x) + ax * step, y: Double(velocity.y) + ay * step)
                    current = CGPoint(x: Double(current.x) + Double(velocity.x) * step, y: Double(current.y) + Double(velocity.y) * step)
                    animating = true
                }
            } else if dist > 0 {
                current = target
                velocity = .zero
            }
        }

        var scale: CGFloat = 1.0
        if let start = pressStart {
            let elapsed = time - start
            if elapsed >= Flight.clickPressDuration || reduceMotion {
                pressStart = nil
                scale = 1.0
            } else {
                scale = Flight.clickPressScale(elapsed: elapsed, reduceMotion: reduceMotion)
                animating = true
            }
        }

        return (current, scale, animating)
    }
}
