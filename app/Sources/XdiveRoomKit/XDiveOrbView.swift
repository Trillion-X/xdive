import SwiftUI

/// Exact two-polygon geometric X sculpture matching `goxdive.com` & `viewer.html`.
public struct XDiveMarkShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        let ox = rect.minX
        let oy = rect.minY

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * sx, y: oy + y * sy)
        }

        var path = Path()
        // Upper wing: 3.6,3.2 8.0,3.2 12.0,7.2 16.0,3.2 20.4,3.2 12.0,11.4
        path.move(to: pt(3.6, 3.2))
        path.addLine(to: pt(8.0, 3.2))
        path.addLine(to: pt(12.0, 7.2))
        path.addLine(to: pt(16.0, 3.2))
        path.addLine(to: pt(20.4, 3.2))
        path.addLine(to: pt(12.0, 11.4))
        path.closeSubpath()

        // Lower wing: 3.6,20.8 12.0,12.6 20.4,20.8 16.0,20.8 12.0,16.8 8.0,20.8
        path.move(to: pt(3.6, 20.8))
        path.addLine(to: pt(12.0, 12.6))
        path.addLine(to: pt(20.4, 20.8))
        path.addLine(to: pt(16.0, 20.8))
        path.addLine(to: pt(12.0, 16.8))
        path.addLine(to: pt(8.0, 20.8))
        path.closeSubpath()
        return path
    }
}

public enum XDiveOrbState: String, Sendable, Equatable, CaseIterable {
    case idle
    case listening
    case speaking
    case thinking
    case confirming
    case handoff

    /// Adaptive pacing interval (seconds): 60 fps speaking/handoff, 30 fps listening/confirming, 15 fps idle.
    public var frameInterval: TimeInterval {
        switch self {
        case .speaking, .handoff: return 1.0 / 60.0
        case .listening, .confirming, .thinking: return 1.0 / 30.0
        case .idle: return 1.0 / 15.0
        }
    }
}

/// Brushed-titanium metallic X orb driven by `XdiveLookTokens` uniforms.
/// Renders a 7-lane voice waveform ring, radial specular highlight, and dual-wing X mark.
/// Automatically pauses animation under Reduce Motion.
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

    /// One frame's numbers, worked out once and handed to each drawing step. The steps are separate, typed functions
    /// because one closure holding all of them is more than the Swift compiler can type-check in time on every Xcode.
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
            let orb = drawSphere(frame, in: &context)
            drawSheen(frame, orb: orb, in: &context)
            drawRim(frame, orb: orb, in: &context)
            drawMark(frame, orb: orb, in: &context)
        }
    }

    private func frame(at time: Double, in size: CGSize) -> Frame {
        let pace: Double = state == .speaking ? 4.2 : 1.4
        let breathe: Double = reduceMotion ? 0.0 : 0.5 + 0.5 * sin(time * pace)
        let resting: Double
        switch state {
        case .speaking: resting = 0.38 + 0.42 * breathe
        case .listening: resting = 0.22 + 0.16 * breathe
        default: resting = 0.05 * breathe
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

    /// 7-lane voice waveform halo radiating symmetrically around the orb.
    private func drawWaveform(_ frame: Frame, in context: inout GraphicsContext) {
        let ringRadius: CGFloat = frame.radius * 1.13
        let laneCount = 28
        let style = StrokeStyle(lineWidth: max(1.6, diameter * 0.032), lineCap: .round)
        for idx in 0..<laneCount {
            let frac: Double = Double(idx) / Double(laneCount)
            let symLane: Double = Double(abs((idx % 7) - 3))
            let laneFactor: Double = max(0.2, 1.0 - symLane * 0.2)
            let phase: Double = frame.time * 7.5 + frac * .pi * 4.0 + symLane * 0.7
            let wave: Double = reduceMotion ? 0.35 : 0.5 + 0.5 * sin(phase)
            let reach: Double = frame.energy * laneFactor * wave * Double(frame.radius) * 0.34
            let barLen: CGFloat = CGFloat(2.5 + reach)
            let angle: Double = frac * .pi * 2.0 - .pi * 0.5
            let dx: CGFloat = CGFloat(cos(angle))
            let dy: CGFloat = CGFloat(sin(angle))
            var seg = Path()
            seg.move(to: CGPoint(x: frame.center.x + dx * ringRadius, y: frame.center.y + dy * ringRadius))
            seg.addLine(to: CGPoint(x: frame.center.x + dx * (ringRadius + barLen), y: frame.center.y + dy * (ringRadius + barLen)))
            let strokeOpacity: Double = state == .idle ? 0.18 : 0.38 + 0.55 * frame.energy * wave
            context.stroke(seg, with: .color(frame.accent.opacity(strokeOpacity)), style: style)
        }
    }

    /// Soft exterior bloom.
    private func drawBloom(_ frame: Frame, in context: inout GraphicsContext) {
        let scale: CGFloat = 1.0 + CGFloat(frame.energy * 0.08)
        let reach: CGFloat = frame.radius * scale * 1.18
        let rect = CGRect(x: frame.center.x - reach, y: frame.center.y - reach, width: reach * 2, height: reach * 2)
        let strength: Double = state == .idle ? 0.10 : 0.32
        let colors = Gradient(colors: [frame.accent.opacity(strength), frame.accent.opacity(0.0)])
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(colors, center: frame.center, startRadius: frame.radius * 0.65, endRadius: frame.radius * 1.24)
        )
    }

    /// Brushed titanium metallic sphere body; answers where it was drawn.
    private func drawSphere(_ frame: Frame, in context: inout GraphicsContext) -> CGRect {
        let grow: Double
        switch state {
        case .listening: grow = 0.05 * frame.breathe
        case .speaking: grow = 0.08 * frame.energy
        default: grow = 0
        }
        let orbR: CGFloat = frame.radius * (1.0 + CGFloat(grow))
        let rect = CGRect(x: frame.center.x - orbR, y: frame.center.y - orbR, width: orbR * 2, height: orbR * 2)
        let driftX: CGFloat = CGFloat(sin(frame.time * 1.1)) * orbR * 0.08
        let driftY: CGFloat = CGFloat(cos(frame.time * 0.9)) * orbR * 0.06
        let light = CGPoint(x: frame.center.x - orbR * 0.34 + driftX, y: frame.center.y - orbR * 0.38 + driftY)
        let metal = Gradient(colors: [look.metallicHighlightColor, look.metallicMidColor, look.metallicDeepColor])
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(metal, center: light, startRadius: orbR * 0.06, endRadius: orbR * 1.18)
        )
        return rect
    }

    /// Fine horizontal brushed-metal sheen lines.
    private func drawSheen(_ frame: Frame, orb: CGRect, in context: inout GraphicsContext) {
        let orbR: CGFloat = orb.width * 0.5
        let sheen = orb.insetBy(dx: orbR * 0.16, dy: orbR * 0.22)
        for row in 0..<7 {
            let fy: CGFloat = sheen.minY + (CGFloat(row) / 6.0) * sheen.height
            let off: CGFloat = fy - frame.center.y
            let halfSpan: CGFloat = sqrt(max(0, orbR * orbR - off * off)) * 0.88
            var line = Path()
            line.move(to: CGPoint(x: frame.center.x - halfSpan, y: fy))
            line.addLine(to: CGPoint(x: frame.center.x + halfSpan, y: fy))
            let strength: Double = row % 2 == 0 ? 0.14 : 0.06
            context.stroke(line, with: .color(look.metallicHighlightColor.opacity(strength)), lineWidth: 0.8)
        }
    }

    /// Fresnel rim ring.
    private func drawRim(_ frame: Frame, orb: CGRect, in context: inout GraphicsContext) {
        let rim = Gradient(colors: [
            frame.accent.opacity(state == .idle ? 0.45 : 0.92),
            look.metallicHighlightColor.opacity(0.60),
            look.metallicDeepColor.opacity(0.65),
        ])
        context.stroke(
            Path(ellipseIn: orb.insetBy(dx: 0.8, dy: 0.8)),
            with: .linearGradient(rim, startPoint: CGPoint(x: orb.minX, y: orb.minY), endPoint: CGPoint(x: orb.maxX, y: orb.maxY)),
            lineWidth: state == .idle ? 1.2 : 2.1
        )
    }

    /// Centered geometric xdive X sculpture.
    private func drawMark(_ frame: Frame, orb: CGRect, in context: inout GraphicsContext) {
        let orbR: CGFloat = orb.width * 0.5
        let size: CGFloat = orbR * 1.02
        let rect = CGRect(x: frame.center.x - size * 0.5, y: frame.center.y - size * 0.5, width: size, height: size)
        let mark = XDiveMarkShape().path(in: rect)
        context.fill(mark, with: .color(look.metallicDeepColor.opacity(0.92)))
        context.stroke(mark, with: .color(look.metallicHighlightColor.opacity(0.42)), lineWidth: max(0.6, orbR * 0.024))
    }

    private var activeAccentColor: Color {
        switch state {
        case .idle: return look.metallicHighlightColor
        case .listening: return look.successColor
        case .speaking: return look.brandAccentColor
        case .thinking: return look.infoColor
        case .confirming: return look.warningColor
        case .handoff: return look.portalGlowColor
        }
    }
}
