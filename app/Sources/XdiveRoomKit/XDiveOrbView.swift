import SwiftUI

/// xDive's logo: three plain cursors (blue lower-left, pink upper-right, orange larger in front), pointing up and to the left with
/// crisp white borders, drawn as vectors so it stays sharp at every size on Mac, iPhone and Watch.
public enum XDiveSign {
    private struct Pointer {
        let tip, low, notch, right: CGPoint
        let ink: SignInk.Cursor
        let border: CGFloat
        let corner: CGFloat
    }

    /// Back-to-front order matching `xdive-sign.png` on a unit square `[0, 1] x [0, 1]`.
    private static let pointers: [Pointer] = [
        Pointer(
            tip: CGPoint(x: 0.068, y: 0.530),
            low: CGPoint(x: 0.222, y: 0.910),
            notch: CGPoint(x: 0.292, y: 0.780),
            right: CGPoint(x: 0.445, y: 0.694),
            ink: SignInk.blue,
            border: 0.090,
            corner: 0.018
        ),
        Pointer(
            tip: CGPoint(x: 0.576, y: 0.088),
            low: CGPoint(x: 0.710, y: 0.494),
            notch: CGPoint(x: 0.790, y: 0.382),
            right: CGPoint(x: 0.928, y: 0.340),
            ink: SignInk.pink,
            border: 0.090,
            corner: 0.018
        ),
        Pointer(
            tip: CGPoint(x: 0.302, y: 0.286),
            low: CGPoint(x: 0.456, y: 0.828),
            notch: CGPoint(x: 0.588, y: 0.654),
            right: CGPoint(x: 0.794, y: 0.572),
            ink: SignInk.orange,
            border: 0.118,
            corner: 0.022
        ),
    ]

    /// Draws the three plain cursors cleanly centered inside `rect`.
    public static func draw(in rect: CGRect, in context: inout GraphicsContext, look: XdiveLookTokens, opacity: Double = 1.0) {
        guard opacity > 0.004 else { return }
        let side = min(rect.width, rect.height)
        guard side > 0.5 else { return }
        let origin = CGPoint(x: rect.midX - side * 0.5, y: rect.midY - side * 0.5)

        func pt(_ p: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + p.x * side, y: origin.y + p.y * side)
        }

        func roundedQuad(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint, radius: CGFloat) -> Path {
            let pts = [a, b, c, d]
            var path = Path()
            for idx in 0..<4 {
                let prev = pts[(idx + 3) % 4]
                let curr = pts[idx]
                let next = pts[(idx + 1) % 4]
                let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
                if idx == 0 {
                    path.move(to: mid)
                }
                path.addArc(tangent1End: curr, tangent2End: next, radius: radius)
            }
            path.closeSubpath()
            return path
        }

        context.drawLayer { layer in
            layer.opacity = opacity
            for pointer in pointers {
                let tip = pt(pointer.tip)
                let low = pt(pointer.low)
                let notch = pt(pointer.notch)
                let right = pt(pointer.right)
                let shape = roundedQuad(tip, low, notch, right, radius: pointer.corner * side)
                let borderWidth = max(1.2, pointer.border * side)
                let borderStyle = StrokeStyle(lineWidth: borderWidth, lineCap: .round, lineJoin: .round)

                // Soft lift shadow separating overlapping stickers and keeping white edges clear on light surfaces.
                layer.drawLayer { sticker in
                    sticker.addFilter(.shadow(color: look.shadeColor.opacity(look.isDark ? 0.34 : 0.18), radius: max(0.8, side * 0.028), y: side * 0.012))
                    sticker.stroke(shape, with: .color(SignInk.border), style: borderStyle)
                    sticker.fill(shape, with: .color(SignInk.border))
                }

                // Body gradient from top-left highlight to lower-right depth.
                let bodyGradient = Gradient(colors: [pointer.ink.hi, pointer.ink.mid, pointer.ink.deep])
                layer.fill(
                    shape,
                    with: .linearGradient(bodyGradient, startPoint: tip, endPoint: notch)
                )

                // Crisp inner bevel rim along the leading edges matching `xdive-sign.png`.
                layer.drawLayer { bevel in
                    bevel.clip(to: shape)
                    var leading = Path()
                    leading.move(to: low)
                    leading.addLine(to: tip)
                    leading.addLine(to: right)
                    bevel.stroke(
                        leading,
                        with: .color(pointer.ink.hi.opacity(0.75)),
                        style: StrokeStyle(lineWidth: max(0.8, side * 0.022), lineCap: .round, lineJoin: .round)
                    )
                    var trailing = Path()
                    trailing.move(to: low)
                    trailing.addLine(to: notch)
                    trailing.addLine(to: right)
                    bevel.stroke(
                        trailing,
                        with: .color(pointer.ink.deep.opacity(0.65)),
                        style: StrokeStyle(lineWidth: max(0.8, side * 0.020), lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }
}

/// SwiftUI view for xDive's three-cursor logo.
public struct XDiveSignView: View {
    @Environment(\.xdiveLook) private var look

    public init() {}

    public var body: some View {
        Canvas { context, size in
            XDiveSign.draw(in: CGRect(origin: .zero, size: size), in: &context, look: look)
        }
        .accessibilityHidden(true)
    }
}

public enum XDiveOrbState: String, Sendable, Equatable, CaseIterable {
    case idle
    case listening
    case speaking
    case thinking
    case confirming
    case handoff

    /// Adaptive pacing interval (seconds): 60 fps speaking/handoff, 30 fps listening/confirming/thinking, 15 fps idle.
    public var frameInterval: TimeInterval {
        switch self {
        case .speaking, .handoff: return 1.0 / 60.0
        case .listening, .confirming, .thinking: return 1.0 / 30.0
        case .idle: return 1.0 / 15.0
        }
    }
}

/// Round voice button driven by `XdiveLookTokens`: a clean surface disc with state rim, bloom, optional 7-lane voice waveform ring,
/// and xDive's three-cursor logo in the middle. Automatically pauses animation under Reduce Motion.
public struct XDiveOrbView: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var state: XDiveOrbState
    public var voiceLevel: Double
    public var diameter: CGFloat
    public var showWaveformRing: Bool
    public var accentOverride: Color?

    public init(
        state: XDiveOrbState = .idle,
        voiceLevel: Double = 0.0,
        diameter: CGFloat = 60,
        showWaveformRing: Bool = true,
        accentOverride: Color? = nil
    ) {
        self.state = state
        self.voiceLevel = min(max(voiceLevel, 0.0), 1.0)
        self.diameter = diameter
        self.showWaveformRing = showWaveformRing
        self.accentOverride = accentOverride
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: state.frameInterval, paused: reduceMotion)) { context in
            let time = reduceMotion ? 0.0 : context.date.timeIntervalSinceReferenceDate
            orbCanvas(time: time)
        }
        .frame(width: diameter * (showWaveformRing ? 1.38 : 1.0), height: diameter * (showWaveformRing ? 1.38 : 1.0))
        .accessibilityLabel("Voice orb, \(state.rawValue)")
    }

    /// One frame's numbers, worked out once and handed to each drawing step.
    private struct Frame {
        let time: Double
        let accent: Color
        let breathe: Double
        let energy: Double
        let center: CGPoint
        let radius: CGFloat
    }

    private func orbCanvas(time: Double) -> some View {
        Canvas { context, size in
            let frame = frame(at: time, in: size)
            if showWaveformRing { drawWaveform(frame, in: &context) }
            drawBloom(frame, in: &context)
            let disc = drawDisc(frame, in: &context)
            drawRim(frame, disc: disc, in: &context)
            drawSign(frame, disc: disc, in: &context)
        }
    }

    private func frame(at time: Double, in size: CGSize) -> Frame {
        let pace: Double = state == .speaking ? 4.2 : (state == .thinking ? 2.6 : 1.4)
        let breathe: Double = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(time * pace)
        let resting: Double
        switch state {
        case .speaking: resting = 0.38 + 0.42 * breathe
        case .listening: resting = 0.24 + 0.18 * breathe
        case .thinking: resting = 0.22 + 0.16 * breathe
        case .confirming: resting = 0.28 + 0.14 * breathe
        case .handoff: resting = 0.34 + 0.20 * breathe
        case .idle: resting = 0.04 * breathe
        }
        return Frame(
            time: time,
            accent: accentOverride ?? activeAccentColor,
            breathe: breathe,
            energy: max(voiceLevel, resting),
            center: CGPoint(x: size.width * 0.5, y: size.height * 0.5),
            radius: diameter * 0.5
        )
    }

    /// 7-lane voice waveform halo radiating symmetrically around the button.
    private func drawWaveform(_ frame: Frame, in context: inout GraphicsContext) {
        let ringRadius: CGFloat = frame.radius * 1.11
        let laneCount = 28
        let style = StrokeStyle(lineWidth: max(1.6, diameter * 0.030), lineCap: .round)
        for idx in 0..<laneCount {
            let frac: Double = Double(idx) / Double(laneCount)
            let symLane: Double = Double(abs((idx % 7) - 3))
            let laneFactor: Double = max(0.22, 1.0 - symLane * 0.19)
            let speed: Double = state == .thinking ? 4.5 : 7.5
            let phase: Double = frame.time * speed + frac * .pi * (state == .thinking ? 2.0 : 4.0) + symLane * 0.7
            let wave: Double = reduceMotion ? (state == .idle ? 0.25 : 0.55) : 0.5 + 0.5 * sin(phase)
            let reach: Double = frame.energy * laneFactor * wave * Double(frame.radius) * 0.34
            let barLen: CGFloat = CGFloat(max(2.0, diameter * 0.042) + reach)
            let angle: Double = frac * .pi * 2.0 - .pi * 0.5
            let dx: CGFloat = CGFloat(cos(angle))
            let dy: CGFloat = CGFloat(sin(angle))
            var seg = Path()
            seg.move(to: CGPoint(x: frame.center.x + dx * ringRadius, y: frame.center.y + dy * ringRadius))
            seg.addLine(to: CGPoint(x: frame.center.x + dx * (ringRadius + barLen), y: frame.center.y + dy * (ringRadius + barLen)))
            let strokeOpacity: Double
            if state == .idle {
                strokeOpacity = look.isDark ? 0.16 : 0.18
            } else {
                strokeOpacity = 0.36 + 0.56 * frame.energy * wave
            }
            context.stroke(seg, with: .color(frame.accent.opacity(strokeOpacity)), style: style)
        }
    }

    /// Soft exterior bloom tinted by the active state.
    private func drawBloom(_ frame: Frame, in context: inout GraphicsContext) {
        guard state != .idle else { return }
        let scale: CGFloat = 1.0 + CGFloat(frame.energy * 0.07)
        let reach: CGFloat = frame.radius * scale * 1.22
        let rect = CGRect(x: frame.center.x - reach, y: frame.center.y - reach, width: reach * 2, height: reach * 2)
        let strength: Double = look.isDark ? 0.34 : 0.24
        let colors = Gradient(colors: [frame.accent.opacity(strength), frame.accent.opacity(0.0)])
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(colors, center: frame.center, startRadius: frame.radius * 0.72, endRadius: reach)
        )
    }

    /// Clean round button surface (obsidian in dark mode, warm paper in light mode) with soft depth and no metallic sheen.
    private func drawDisc(_ frame: Frame, in context: inout GraphicsContext) -> CGRect {
        let grow: Double
        switch state {
        case .listening: grow = reduceMotion ? 0 : 0.03 * frame.breathe
        case .speaking: grow = reduceMotion ? 0 : 0.05 * frame.energy
        case .confirming: grow = reduceMotion ? 0 : 0.02 * frame.breathe
        default: grow = 0
        }
        let discR: CGFloat = frame.radius * (1.0 + CGFloat(grow))
        let rect = CGRect(x: frame.center.x - discR, y: frame.center.y - discR, width: discR * 2, height: discR * 2)
        let circle = Path(ellipseIn: rect)

        context.drawLayer { shadow in
            shadow.addFilter(.shadow(color: look.shadeColor.opacity(look.isDark ? 0.45 : 0.14), radius: max(3, diameter * 0.08), y: max(1.5, diameter * 0.03)))
            shadow.fill(
                circle,
                with: .linearGradient(
                    Gradient(colors: [look.surfaceRaisedColor, look.surfaceColor]),
                    startPoint: CGPoint(x: rect.minX, y: rect.minY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.maxY)
                )
            )
        }

        // Subtle state tint inside the edge when active so each state reads clearly at real size and 4x.
        if state != .idle {
            let tintStrength: Double = look.isDark ? 0.16 : 0.10
            context.fill(
                circle,
                with: .radialGradient(
                    Gradient(colors: [frame.accent.opacity(0.0), frame.accent.opacity(tintStrength)]),
                    center: frame.center,
                    startRadius: discR * 0.35,
                    endRadius: discR
                )
            )
        }
        return rect
    }

    /// Clean state rim ring (with a gentle travelling arc while thinking).
    private func drawRim(_ frame: Frame, disc: CGRect, in context: inout GraphicsContext) {
        let strokeWidth: CGFloat = state == .idle ? max(1.0, diameter * 0.020) : max(1.8, diameter * 0.036)
        let inset = disc.insetBy(dx: strokeWidth * 0.5, dy: strokeWidth * 0.5)
        let baseColor: Color = state == .idle ? look.hairlineColor : frame.accent.opacity(look.isDark ? 0.88 : 0.82)
        context.stroke(Path(ellipseIn: inset), with: .color(baseColor), lineWidth: strokeWidth)

        if state == .thinking {
            let sweepStart = reduceMotion ? -0.75 : (frame.time * 2.2).truncatingRemainder(dividingBy: .pi * 2)
            var arc = Path()
            arc.addArc(
                center: frame.center,
                radius: inset.width * 0.5,
                startAngle: .radians(sweepStart),
                endAngle: .radians(sweepStart + .pi * 0.55),
                clockwise: false
            )
            context.stroke(
                arc,
                with: .color(look.inkOnAccentColor.opacity(look.isDark ? 0.78 : 0.88)),
                style: StrokeStyle(lineWidth: strokeWidth * 1.1, lineCap: .round)
            )
        }
    }

    /// xDive's three-cursor logo centered inside the round button (no faces).
    private func drawSign(_ frame: Frame, disc: CGRect, in context: inout GraphicsContext) {
        let side: CGFloat = disc.width * 0.64
        let signRect = CGRect(x: frame.center.x - side * 0.5, y: frame.center.y - side * 0.5, width: side, height: side)
        XDiveSign.draw(in: signRect, in: &context, look: look)
    }

    private var activeAccentColor: Color {
        switch state {
        case .idle: return look.inkSecondaryColor
        case .listening: return look.successColor
        case .speaking: return look.brandAccentColor
        case .thinking: return look.infoColor
        case .confirming: return look.warningColor
        case .handoff: return look.portalGlowColor
        }
    }
}
