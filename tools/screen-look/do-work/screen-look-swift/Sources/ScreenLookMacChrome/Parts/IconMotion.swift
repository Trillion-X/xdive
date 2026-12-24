// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/IconMotion.swift
//
// PURPOSE
//   How a symbol moves: when the pointer comes to it, when it is pressed (or something new has come), and when it becomes
//   another symbol. A motion is a row of steps (read-data/mac-look/icon-motion.json): where the symbol is at the end of
//   each step, how it is turned and stretched, how bright the light behind it is, and how far its sparks have flown.
//
// NON-NEGOTIABLE INVARIANTS
//   1. No symbol is named here: a new motion, or a symbol that takes one, is a row. A symbol with no row does what `other` says.
//   2. At rest the symbol is drawn as it is, with nothing behind it or over it.
//   3. With Reduce Motion nothing moves.

import SwiftUI

public struct IconMotionLook: LookRows {
    public static var key: String { "icon-motion" }

    /// What one symbol does, as names of motions. Nil: nothing.
    public struct Moves: Codable, Sendable, Equatable {
        /// The pointer comes to it.
        public var enter: String?
        /// It is pressed, or something new has come (the bell's count grew).
        public var press: String?
        /// It has just taken the place of another symbol: a pin that is now in.
        public var becomes: String?
        /// Its colours while the pointer is on it or what it opens is open. Nil: the button's own ink.
        public var lit: Lit?
    }

    /// A raised, glowing symbol: three colours from top to bottom, a light upper edge, a shadow and a glow.
    public struct Lit: Codable, Sendable, Equatable {
        public var top: LookColour
        public var middle: LookColour
        public var bottom: LookColour
        public var middleAt: Double
        public var edge: LookColour
        public var shadow: LookColour
        public var glow: LookColour
        public var glowRadius: Double
    }

    /// The end of one step. What it leaves out is at rest.
    public struct Step: Codable, Sendable, Equatable {
        public var seconds: Double
        /// `in` starts slowly and lands hard, `out` starts fast and lands softly, nil does both softly.
        public var ease: String?
        public var x: Double?
        public var y: Double?
        public var turn: Double?
        public var wide: Double?
        public var tall: Double?
        /// 0 to 1: the light behind the symbol.
        public var light: Double?
        /// 0 to 1: how far the sparks have flown. At 1 they are gone.
        public var spark: Double?
    }

    public struct Sparks: Codable, Sendable, Equatable {
        /// Where each one flies, in degrees: 0 is right, -90 is up.
        public var angles: [Double]
        public var start: Double
        public var reach: Double
        public var length: Double
        public var width: Double
        public var colour: LookColour
    }

    public struct Motion: Codable, Sendable, Equatable {
        /// The system's own hop, layer by layer. The steps are then not used.
        public var hops: Bool?
        /// The point it turns and stretches around, and its sparks fly from: 0, 0 is the upper left corner, 1, 1 the lower right.
        public var pivot: [Double]?
        public var steps: [Step]?
        public var light: LookColour?
        public var lightSize: Double?
        public var sparks: Sparks?
    }

    public var other: Moves
    public var symbols: [String: Moves]
    public var motions: [String: Motion]

    public func moves(of symbol: String?) -> Moves {
        symbol.flatMap { symbols[$0] } ?? other
    }
}

/// Where a symbol is at one moment of a motion.
struct IconPose: Sendable {
    var x = 0.0, y = 0.0, turn = 0.0, wide = 1.0, tall = 1.0, light = 0.0, spark = 0.0
}

extension IconMotionLook.Motion {
    var seconds: Double { (steps ?? []).reduce(0) { $0 + $1.seconds } }

    var pivotPoint: UnitPoint {
        guard let pivot, pivot.count == 2 else { return .center }
        return UnitPoint(x: pivot[0], y: pivot[1])
    }

    /// One line of the motion: what one number of the pose does, step by step.
    func track(_ part: WritableKeyPath<IconPose, Double>, rest: Double, _ value: @escaping (IconMotionLook.Step) -> Double?) -> some Keyframes<IconPose> {
        KeyframeTrack(part) {
            for step in steps ?? [] {
                LinearKeyframe(value(step) ?? rest, duration: step.seconds, timingCurve: step.ease == "in" ? .easeIn : step.ease == "out" ? .easeOut : .easeInOut)
            }
        }
    }

    @KeyframesBuilder<IconPose>
    var keyframes: some Keyframes<IconPose> {
        track(\.x, rest: 0, \.x)
        track(\.y, rest: 0, \.y)
        track(\.turn, rest: 0, \.turn)
        track(\.wide, rest: 1, \.wide)
        track(\.tall, rest: 1, \.tall)
        track(\.light, rest: 0, \.light)
        track(\.spark, rest: 0, \.spark)
    }

    /// The pose at one moment, for a picture.
    func pose(at seconds: Double) -> IconPose {
        KeyframeTimeline(initialValue: IconPose()) { keyframes }.value(time: seconds)
    }
}

/// One motion held at one moment, for a picture. Set it with `.environment(\.iconMoment, ...)`.
public struct IconMoment: Sendable, Equatable {
    public var motion: String
    public var seconds: Double

    public init(motion: String, seconds: Double) {
        self.motion = motion
        self.seconds = seconds
    }
}

private struct IconMomentKey: EnvironmentKey {
    static let defaultValue: IconMoment? = nil
}

public extension EnvironmentValues {
    var iconMoment: IconMoment? {
        get { self[IconMomentKey.self] }
        set { self[IconMomentKey.self] = newValue }
    }
}

public extension View {
    /// Moves a symbol as its row says. `pokes` counts its presses and its news: it moves each time that number grows.
    func iconMotion(_ symbol: String, hovered: Bool, pokes: Int = 0) -> some View {
        modifier(IconMotion(symbol: symbol, hovered: hovered, pokes: pokes))
    }
}

struct IconMotion: ViewModifier {
    let symbol: String
    let hovered: Bool
    let pokes: Int

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.iconMoment) private var moment
    @State private var hops = 0
    @State private var runs = 0
    /// The motion that runs, or ran last.
    @State private var name: String?

    func body(content: Content) -> some View {
        let rows = look.rows(IconMotionLook.self)
        let moves = rows.moves(of: symbol)
        let motion = (moment?.motion ?? name).flatMap { rows.motions[$0] }
        let still = moment.flatMap { at in motion?.pose(at: at.seconds) }
        let light = motion?.light.map { look.colour($0, scheme: scheme) } ?? .clear
        let spark = motion?.sparks.map { look.colour($0.colour, scheme: scheme) } ?? .clear
        content
            .contentTransition(moves.becomes == nil ? .symbolEffect(.replace) : .identity)
            .symbolEffect(.bounce.up.byLayer, value: hops)
            .keyframeAnimator(initialValue: IconPose(), trigger: runs) { view, moving in
                let pose = still ?? moving
                let pivot = motion?.pivotPoint ?? .center
                view
                    .scaleEffect(x: pose.wide, y: pose.tall, anchor: pivot)
                    .rotationEffect(.degrees(pose.turn), anchor: pivot)
                    .offset(x: pose.x, y: pose.y)
                    .background {
                        if pose.light > 0, let size = motion?.lightSize {
                            Circle()
                                .fill(RadialGradient(colors: [light, light.opacity(0)], center: .center, startRadius: 0, endRadius: size / 2))
                                .frame(width: size, height: size)
                                .opacity(pose.light)
                        }
                    }
                    .overlay {
                        if pose.spark > 0, pose.spark < 1, let sparks = motion?.sparks {
                            FlyingSparks(sparks: sparks, from: pivot, flown: pose.spark)
                                .stroke(spark, style: StrokeStyle(lineWidth: sparks.width * (1 - pose.spark * 0.5), lineCap: .round))
                                .opacity(1 - pose.spark * pose.spark)
                        }
                    }
            } keyframes: { _ in
                (motion ?? IconMotionLook.Motion()).keyframes
            }
            .onChange(of: hovered) { _, over in if over { run(moves.enter, rows) } }
            .onChange(of: pokes) { before, now in if now > before { run(moves.press, rows) } }
            .onChange(of: symbol) { run(rows.moves(of: symbol).becomes, rows) }
    }

    private func run(_ motion: String?, _ rows: IconMotionLook) {
        guard let motion, let row = rows.motions[motion], !reduceMotion else { return }
        if row.hops == true {
            hops += 1
        } else {
            name = motion
            runs += 1
        }
    }
}

/// Short streaks that fly out from one point and shrink on the way.
private struct FlyingSparks: Shape {
    let sparks: IconMotionLook.Sparks
    let from: UnitPoint
    let flown: Double

    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.minX + rect.width * from.x, y: rect.minY + rect.height * from.y)
        let near = sparks.start + sparks.reach * flown
        let far = near + sparks.length * (1 - flown)
        return Path { path in
            for degrees in sparks.angles {
                let angle = degrees * .pi / 180
                path.move(to: CGPoint(x: centre.x + cos(angle) * near, y: centre.y + sin(angle) * near))
                path.addLine(to: CGPoint(x: centre.x + cos(angle) * far, y: centre.y + sin(angle) * far))
            }
        }
    }
}

extension IconMotionLook.Lit {
    /// The colours from top to bottom.
    func gradient(_ look: MacLook, _ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: look.colour(top, scheme: scheme), location: 0),
            .init(color: look.colour(middle, scheme: scheme), location: middleAt),
            .init(color: look.colour(bottom, scheme: scheme), location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    /// The light edge, shadow and glow of a lit symbol. Nil: the view as it is.
    @ViewBuilder
    func litEdges(_ lit: IconMotionLook.Lit?, _ look: MacLook, _ scheme: ColorScheme) -> some View {
        if let lit {
            shadow(color: look.colour(lit.edge, scheme: scheme), radius: 0.4, y: -0.6)
                .shadow(color: look.colour(lit.shadow, scheme: scheme), radius: 1.4, y: 1)
                .shadow(color: look.colour(lit.glow, scheme: scheme), radius: lit.glowRadius, y: 0.5)
        } else {
            self
        }
    }
}
