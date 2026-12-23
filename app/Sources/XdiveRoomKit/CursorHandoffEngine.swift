import Foundation
import SwiftUI
#if canImport(CoreHaptics)
import CoreHaptics
#endif

/// Snapshot of the signature 520 ms cross-device cursor handoff animation at time `t`.
public struct CursorHandoffFrame: Sendable, Equatable {
    public var elapsed: Double
    public var normalizedProgress: Double
    public var position: CGPoint
    public var velocityPtS: Double
    public var angleRadians: Double
    public var stretchAlongAxis: Double
    public var squashOrthogonal: Double
    public var scale: Double
    public var portalOpacity: Double
    public var portalCenter: CGPoint
    public var portalSize: CGSize
    public var orbOpacity: Double
    public var cometPoints: [CGPoint]
    public var rippleProgress: Double
    public var isFinished: Bool
}

/// Pure mathematical choreography engine for the Mac <-> phone cursor handoff.
/// Sequence:
/// - 0..60 ms: anticipation pullback (0.94x scale, slight back-tilt)
/// - 60..240 ms: `u^0.8` minimum-jerk cubic Bézier sprint + velocity stretch (>900 pt/s, max 0.32)
/// - 110..390 ms: 44 pt glowing bezel portal slit at the arrival edge
/// - 240..520 ms: `InterpolatingSpring(mass: 1.0, stiffness: 210, damping: 21)` settle + arrival ripple
/// - Reduce Motion fallback: 220 ms gentle opacity crossfade with no projectile flight.
public struct CursorHandoffEngine: Sendable {
    public static let anticipationDuration: Double = 0.060
    public static let sprintEnd: Double = 0.240
    public static let totalDuration: Double = 0.520
    public static let reduceMotionDuration: Double = 0.220
    public static let portalFadeInDuration: Double = 0.110
    public static let portalDecayDuration: Double = 0.280
    public static let portalLengthPt: CGFloat = 44.0
    public static let velocityStretchThresholdPtS: Double = 900.0
    public static let maxVelocityStretch: Double = 0.32
    public static let springMass: Double = 1.0
    public static let springStiffness: Double = 210.0
    public static let springDamping: Double = 21.0
    public static let cometSampleCount: Int = 10

    public init() {}

    /// Minimum-jerk timing curve front-loaded with `u = t^0.8`.
    public static func minimumJerk(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        let u = pow(clamped, 0.8)
        let u3 = u * u * u
        return u3 * (10.0 - 15.0 * u + 6.0 * u * u)
    }

    /// Closed-form underdamped spring response matching `InterpolatingSpring(1.0, 210.0, 21.0)`.
    public static func springResponse(_ t: Double) -> Double {
        if t <= 0 { return 0 }
        let omegaN = sqrt(springStiffness / springMass)
        let zeta = springDamping / (2.0 * sqrt(springStiffness * springMass))
        if zeta < 1.0 {
            let omegaD = omegaN * sqrt(1.0 - zeta * zeta)
            let decay = exp(-zeta * omegaN * t)
            let cosPart = cos(omegaD * t)
            let sinPart = (zeta / sqrt(1.0 - zeta * zeta)) * sin(omegaD * t)
            return 1.0 - decay * (cosPart + sinPart)
        }
        return 1.0 - exp(-omegaN * t) * (1.0 + omegaN * t)
    }

    /// Velocity-coupled elastic stretch (> 900 pt/s, capped at 0.32).
    public static func stretchFactor(velocityPtS: Double) -> (along: Double, across: Double) {
        let excess = max(0.0, velocityPtS - velocityStretchThresholdPtS)
        let along = min(excess / 6500.0, maxVelocityStretch)
        return (1.0 + along, 1.0 - 0.35 * along)
    }

    /// Computes exact bezel portal entry anchor & slit dimensions for a given arrival edge.
    public static func portalGeometry(
        edge: SurfaceEdge,
        normalizedY: Double,
        bounds: CGSize
    ) -> (center: CGPoint, size: CGSize, inwardNormal: CGVector) {
        let clamped = CGFloat(min(max(normalizedY, 0.08), 0.92))
        let slitThickness: CGFloat = 4.5
        switch edge {
        case .left:
            return (
                center: CGPoint(x: 2.0, y: bounds.height * clamped),
                size: CGSize(width: slitThickness, height: portalLengthPt),
                inwardNormal: CGVector(dx: 1, dy: 0)
            )
        case .right:
            return (
                center: CGPoint(x: bounds.width - 2.0, y: bounds.height * clamped),
                size: CGSize(width: slitThickness, height: portalLengthPt),
                inwardNormal: CGVector(dx: -1, dy: 0)
            )
        case .top:
            return (
                center: CGPoint(x: bounds.width * clamped, y: 2.0),
                size: CGSize(width: portalLengthPt, height: slitThickness),
                inwardNormal: CGVector(dx: 0, dy: 1)
            )
        case .bottom:
            return (
                center: CGPoint(x: bounds.width * clamped, y: bounds.height - 2.0),
                size: CGSize(width: portalLengthPt, height: slitThickness),
                inwardNormal: CGVector(dx: 0, dy: -1)
            )
        }
    }

    /// Evaluates the full cubic Bézier flight path, stretch, comet trail, portal glow, and ripple.
    public func frame(
        event: CursorHandoffEvent,
        elapsed: Double,
        bounds: CGSize,
        targetOverride: CGPoint? = nil,
        reduceMotion: Bool = false
    ) -> CursorHandoffFrame {
        let safeW = max(bounds.width, 1)
        let safeH = max(bounds.height, 1)
        let safeBounds = CGSize(width: safeW, height: safeH)
        let portal = Self.portalGeometry(edge: event.toEdge, normalizedY: event.normalizedY, bounds: safeBounds)
        let target = targetOverride ?? CGPoint(
            x: safeW * CGFloat(event.targetXNorm),
            y: safeH * CGFloat(event.targetYNorm)
        )

        if reduceMotion {
            let clamped = min(max(elapsed, 0), Self.reduceMotionDuration)
            let p = clamped / Self.reduceMotionDuration
            let opacity: Double = p < 0.7 ? (p / 0.7) : (1.0 - (p - 0.7) / 0.3)
            return CursorHandoffFrame(
                elapsed: clamped,
                normalizedProgress: p,
                position: target,
                velocityPtS: 0,
                angleRadians: 0,
                stretchAlongAxis: 1.0,
                squashOrthogonal: 1.0,
                scale: 1.0,
                portalOpacity: opacity * 0.6,
                portalCenter: portal.center,
                portalSize: portal.size,
                orbOpacity: opacity,
                cometPoints: [],
                rippleProgress: p,
                isFinished: elapsed >= Self.reduceMotionDuration
            )
        }

        let t = max(0, elapsed)
        let start = portal.center
        let c1 = CGPoint(
            x: start.x + portal.inwardNormal.dx * min(safeW, safeH) * 0.24,
            y: start.y + portal.inwardNormal.dy * min(safeW, safeH) * 0.24
        )
        let c2 = CGPoint(
            x: (start.x + target.x) * 0.5 + portal.inwardNormal.dx * 28.0,
            y: (start.y + target.y) * 0.5 - 24.0
        )

        let rawProgress: Double
        let scale: Double
        if t < Self.anticipationDuration {
            let a = t / Self.anticipationDuration
            rawProgress = -0.02 * sin(a * .pi)
            scale = 1.0 - 0.06 * a
        } else if t < Self.sprintEnd {
            let s = (t - Self.anticipationDuration) / (Self.sprintEnd - Self.anticipationDuration)
            rawProgress = Self.minimumJerk(s) * 0.86
            scale = 0.94 + 0.14 * s
        } else {
            let settleT = (t - Self.sprintEnd)
            let spring = Self.springResponse(settleT)
            rawProgress = 0.86 + (1.0 - 0.86) * spring
            scale = 1.08 - 0.08 * min(max(spring, 0.0), 1.08)
        }

        let pos = cubicBezier(p0: start, p1: c1, p2: c2, p3: target, t: CGFloat(rawProgress))
        let nextPos = cubicBezier(p0: start, p1: c1, p2: c2, p3: target, t: CGFloat(rawProgress + 0.01))
        let dx = Double(nextPos.x - pos.x)
        let dy = Double(nextPos.y - pos.y)
        let angle = atan2(dy, dx)

        let instantVelocity: Double
        if t >= Self.anticipationDuration && t < Self.sprintEnd {
            instantVelocity = max(event.velocityPtS, 1280.0)
        } else if t >= Self.sprintEnd {
            let decay = exp(-6.5 * (t - Self.sprintEnd))
            instantVelocity = max(event.velocityPtS * decay, 0)
        } else {
            instantVelocity = 0
        }

        let stretch = Self.stretchFactor(velocityPtS: instantVelocity)

        // Portal glow: 110 ms fade-in, 280 ms decay.
        let portalOpacity: Double
        if t < Self.portalFadeInDuration {
            portalOpacity = t / Self.portalFadeInDuration
        } else if t < Self.portalFadeInDuration + Self.portalDecayDuration {
            portalOpacity = 1.0 - (t - Self.portalFadeInDuration) / Self.portalDecayDuration
        } else {
            portalOpacity = 0.0
        }

        // Comet ribbon trailing behind projectile.
        var comet: [CGPoint] = []
        if t >= Self.anticipationDuration && t < 0.44 {
            for i in 0..<Self.cometSampleCount {
                let lag = Double(i) * 0.010
                let sampleT = max(Self.anticipationDuration, t - lag)
                let sampleP: Double
                if sampleT < Self.sprintEnd {
                    sampleP = Self.minimumJerk((sampleT - Self.anticipationDuration) / (Self.sprintEnd - Self.anticipationDuration)) * 0.86
                } else {
                    sampleP = 0.86 + (1.0 - 0.86) * Self.springResponse(sampleT - Self.sprintEnd)
                }
                comet.append(cubicBezier(p0: start, p1: c1, p2: c2, p3: target, t: CGFloat(sampleP)))
            }
        }

        let rippleProgress: Double
        if t > Self.sprintEnd {
            rippleProgress = min(max((t - Self.sprintEnd) / (Self.totalDuration - Self.sprintEnd), 0.0), 1.0)
        } else {
            rippleProgress = 0.0
        }

        let orbOpacity: Double
        if t > 0.42 {
            orbOpacity = max(0.0, 1.0 - (t - 0.42) / 0.10)
        } else {
            orbOpacity = 1.0
        }

        return CursorHandoffFrame(
            elapsed: t,
            normalizedProgress: min(max(t / Self.totalDuration, 0.0), 1.0),
            position: pos,
            velocityPtS: instantVelocity,
            angleRadians: angle,
            stretchAlongAxis: stretch.along,
            squashOrthogonal: stretch.across,
            scale: scale,
            portalOpacity: max(0.0, min(1.0, portalOpacity)),
            portalCenter: portal.center,
            portalSize: portal.size,
            orbOpacity: orbOpacity,
            cometPoints: comet,
            rippleProgress: rippleProgress,
            isFinished: t >= Self.totalDuration
        )
    }

    private func cubicBezier(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }
}

/// Dual-impulse CoreHaptics player for bezel crossing (`0.55 / 0.72`) and arrival thud (`0.85 / 0.28`).
/// Gracefully no-ops on watchOS or hardware without a haptic engine.
@MainActor
public final class CursorHandoffHaptics {
    public static let shared = CursorHandoffHaptics()

    #if canImport(CoreHaptics)
    private var engine: CHHapticEngine?
    #endif

    public init() {}

    public func playHandoff(reduceMotion: Bool = false) {
        #if canImport(CoreHaptics) && !os(watchOS)
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            if engine == nil {
                let created = try CHHapticEngine()
                created.playsHapticsOnly = true
                created.isAutoShutdownEnabled = true
                try created.start()
                engine = created
            } else {
                try engine?.start()
            }

            let events: [CHHapticEvent]
            if reduceMotion {
                events = [
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.35),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.30),
                        ],
                        relativeTime: 0.0
                    ),
                ]
            } else {
                events = [
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.55),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.72),
                        ],
                        relativeTime: 0.06
                    ),
                    CHHapticEvent(
                        eventType: .hapticContinuous,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.85),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.28),
                        ],
                        relativeTime: 0.24,
                        duration: 0.045
                    ),
                ]
            }
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine?.makePlayer(with: pattern)
            try player?.start(atTime: CHHapticTimeImmediate)
        } catch {
            // Hardware engine unavailable (e.g., Simulator) — stay silent without crashing.
        }
        #endif
    }
}
