import SwiftUI

/// Every motion there is, as rows. Row path: `motions`, a copy of the list that moments play
/// (`tools/play-moments/read-data/motions.json`), so a thing moves the same way in an app and in a moment.
public struct MotionsLook: LookRows {
    public static var key: String { "motions" }
    public var rows: [String: MotionLook]
}

/// One motion: a row of steps. A step says where the thing is when it ends, and what it leaves out is at rest. `x` and `y`
/// are shares of the thing's own size, so one motion fits a small face and a big one.
public struct MotionLook: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var ms: Double
        public var ease: String?
        public var x: Double?
        public var y: Double?
        public var turn: Double?
        public var wide: Double?
        public var tall: Double?
        public var see: Double?
        public var light: Double?
    }

    /// What it looks like, in words a person would use: "Nods".
    public var words: String
    /// `do`: on the spot. `come` and `go`: how a thing arrives and leaves.
    public var `for`: String
    /// What is left of it for people who want no motion: `colour` is a soft light, anything else is nothing.
    public var calm: String?
    /// The point it turns and stretches around: 0, 0 is the upper left, 1, 1 the lower right. Nil: the middle.
    public var pivot: [Double]?
    public var steps: [Step]

    public var ms: Double { steps.reduce(0) { $0 + $1.ms } }

    /// Where the thing is this long after the motion began. The same numbers as `at` in `play-moments/show/motion.mjs`.
    public func pose(at ms: Double) -> MotionPose {
        var from = MotionPose.rest, gone = 0.0
        for step in steps {
            let to = MotionPose(step)
            if ms < gone + step.ms { return from.toward(to, MotionEase.named(step.ease)((ms - gone) / step.ms)) }
            gone += step.ms
            from = to
        }
        return self.for == "go" ? from : .rest
    }

    var calmed: MotionLook {
        var still = self
        still.steps = calm == "colour" ? [Step(ms: 300, light: 0.6), Step(ms: 400)] : []
        return still
    }

    var around: UnitPoint {
        guard let pivot, pivot.count == 2 else { return .center }
        return UnitPoint(x: pivot[0], y: pivot[1])
    }
}

public struct MotionPose: Equatable, Sendable {
    public var x = 0.0, y = 0.0, turn = 0.0, wide = 1.0, tall = 1.0, see = 1.0, light = 0.0
    public static let rest = MotionPose()
}

extension MotionPose {
    init(_ step: MotionLook.Step) {
        self.init(x: step.x ?? 0, y: step.y ?? 0, turn: step.turn ?? 0, wide: step.wide ?? 1, tall: step.tall ?? 1, see: step.see ?? 1, light: step.light ?? 0)
    }

    func toward(_ to: MotionPose, _ part: Double) -> MotionPose {
        func mix(_ of: KeyPath<MotionPose, Double>) -> Double { self[keyPath: of] + (to[keyPath: of] - self[keyPath: of]) * part }
        return MotionPose(x: mix(\.x), y: mix(\.y), turn: mix(\.turn), wide: mix(\.wide), tall: mix(\.tall), see: mix(\.see), light: mix(\.light))
    }

    /// The same way, but so much of it.
    func times(_ much: Double) -> MotionPose { MotionPose.rest.toward(self, much) }
    /// The same to the other side.
    var mirrored: MotionPose {
        var pose = self
        (pose.x, pose.turn) = (-x, -turn)
        return pose
    }
}

enum MotionEase {
    static func named(_ name: String?) -> (Double) -> Double {
        switch name {
        case "linear": { $0 }
        case "in": { $0 * $0 * $0 }
        case "out": { 1 - pow(1 - $0, 3) }
        case "land": { pow($0, 2.6) }
        case "back": { 1 + 2.70158 * pow($0 - 1, 3) + 1.70158 * pow($0 - 1, 2) }
        case "spring": { spring($0, stiff: 6, fast: 12) }
        case "wobble": { spring($0, stiff: 5, fast: 22) }
        case "hold": { $0 < 1 ? 0 : 1 }
        default: { $0 < 0.5 ? 4 * $0 * $0 * $0 : 1 - pow(2 - 2 * $0, 3) / 2 }
        }
    }

    /// A spring that is let go: it passes its place, comes back and settles exactly there.
    private static func spring(_ at: Double, stiff: Double, fast: Double) -> Double {
        func raw(_ t: Double) -> Double { 1 - exp(-stiff * t) * (cos(fast * t) + stiff / fast * sin(fast * t)) }
        return raw(at) / raw(1)
    }
}

/// A motion somebody asked for. A new `run` plays it, also when it is the same motion again.
public struct MotionCall: Equatable, Sendable {
    public var motion: String
    /// How far it goes. 1 is what its row says.
    public var much: Double
    /// To the left, when its row goes to the right.
    public var isMirrored: Bool
    public var run: Int

    public init(_ motion: String, much: Double = 1, isMirrored: Bool = false, run: Int = 1) {
        self.motion = motion
        self.much = much
        self.isMirrored = isMirrored
        self.run = run
    }
}

public extension View {
    /// Plays each motion that is called for, on the spot. `light` is the colour it glows in, where a motion glows.
    /// `around`: turns about this point instead of the motion's own.
    func plays(_ call: MotionCall?, light: Color = .white, around: UnitPoint? = nil) -> some View {
        modifier(PlaysMotion(call: call, light: light, around: around))
    }
}

private struct MotionMomentKey: EnvironmentKey {
    static let defaultValue: Double? = nil
}

public extension EnvironmentValues {
    /// Holds every motion so many milliseconds after it began, for a picture.
    var motionMoment: Double? {
        get { self[MotionMomentKey.self] }
        set { self[MotionMomentKey.self] = newValue }
    }
}

private struct PlaysMotion: ViewModifier {
    let call: MotionCall?
    let light: Color
    let around: UnitPoint?

    @Environment(\.macLook) private var look
    @Environment(\.motionMoment) private var moment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let row = call.flatMap { look.rows(MotionsLook.self).rows[$0.motion] }
        let motion = reduceMotion ? row?.calmed : row
        let ms = motion?.ms ?? 0
        content.keyframeAnimator(initialValue: 1.0, trigger: call?.run) { [moment] view, passed in
            let there = (motion?.pose(at: moment ?? passed * ms) ?? .rest).times(call?.much ?? 1)
            let pose = call?.isMirrored == true ? there.mirrored : there
            view
                .brightness(pose.light * 0.12)
                .background {
                    if pose.light > 0 { Circle().fill(light).blur(radius: 5).opacity(pose.light) }
                }
                .modifier(MotionPlace(pose: pose, around: around ?? motion?.around ?? .center))
                .opacity(pose.see)
        } keyframes: { _ in
            MoveKeyframe(0.0)
            LinearKeyframe(1.0, duration: max(ms / 1000, 0.001))
        }
    }
}

private struct MotionPlace: GeometryEffect {
    let pose: MotionPose
    let around: UnitPoint

    func effectValue(size: CGSize) -> ProjectionTransform {
        let at = CGPoint(x: size.width * around.x, y: size.height * around.y)
        return ProjectionTransform(
            CGAffineTransform(translationX: at.x + pose.x * size.width, y: at.y + pose.y * size.height)
                .rotated(by: pose.turn * .pi / 180)
                .scaledBy(x: pose.wide, y: pose.tall)
                .translatedBy(x: -at.x, y: -at.y))
    }
}
