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

    private func orbCanvas(time: Double) -> some View {
        let accent = accentOverride ?? activeAccentColor
        let breathe = reduceMotion ? 0.0 : (0.5 + 0.5 * sin(time * (state == .speaking ? 4.2 : 1.4)))
        let energy = max(voiceLevel, state == .speaking ? (0.38 + 0.42 * breathe) : (state == .listening ? 0.22 + 0.16 * breathe : 0.05 * breathe))

        return Canvas { context, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let radius = diameter * 0.5

            // 7-lane voice waveform halo radiating symmetrically around the orb
            if showWaveformRing {
                let ringRadius = radius * 1.13
                let laneCount = 28
                for idx in 0..<laneCount {
                    let frac = Double(idx) / Double(laneCount)
                    let symLane = abs((idx % 7) - 3)
                    let laneFactor = max(0.2, 1.0 - Double(symLane) * 0.2)
                    let wave = reduceMotion ? 0.35 : (0.5 + 0.5 * sin(time * 7.5 + frac * .pi * 4.0 + Double(symLane) * 0.7))
                    let barLen = CGFloat(2.5 + energy * laneFactor * wave * Double(radius) * 0.34)
                    let angle = frac * .pi * 2.0 - (.pi * 0.5)
                    let p1 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * ringRadius,
                        y: center.y + CGFloat(sin(angle)) * ringRadius
                    )
                    let p2 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * (ringRadius + barLen),
                        y: center.y + CGFloat(sin(angle)) * (ringRadius + barLen)
                    )
                    var seg = Path()
                    seg.move(to: p1)
                    seg.addLine(to: p2)
                    let strokeOpacity = state == .idle ? 0.18 : (0.38 + 0.55 * energy * wave)
                    context.stroke(
                        seg,
                        with: .color(accent.opacity(strokeOpacity)),
                        style: StrokeStyle(lineWidth: max(1.6, diameter * 0.032), lineCap: .round)
                    )
                }
            }

            // Soft exterior bloom
            let bloomScale = 1.0 + CGFloat(energy * 0.08)
            let bloomRect = CGRect(
                x: center.x - radius * bloomScale * 1.18,
                y: center.y - radius * bloomScale * 1.18,
                width: radius * 2.36 * bloomScale,
                height: radius * 2.36 * bloomScale
            )
            context.fill(
                Path(ellipseIn: bloomRect),
                with: .radialGradient(
                    Gradient(colors: [
                        accent.opacity(state == .idle ? 0.10 : 0.32),
                        accent.opacity(0.0),
                    ]),
                    center: center,
                    startRadius: radius * 0.65,
                    endRadius: radius * 1.24
                )
            )

            // Brushed titanium metallic sphere body
            let orbScale = state == .listening ? (1.0 + CGFloat(0.05 * breathe)) : (state == .speaking ? (1.0 + CGFloat(0.08 * energy)) : 1.0)
            let orbR = radius * orbScale
            let orbRect = CGRect(x: center.x - orbR, y: center.y - orbR, width: orbR * 2, height: orbR * 2)
            let specOffset = CGPoint(
                x: center.x - orbR * 0.34 + CGFloat(sin(time * 1.1)) * orbR * 0.08,
                y: center.y - orbR * 0.38 + CGFloat(cos(time * 0.9)) * orbR * 0.06
            )

            context.fill(
                Path(ellipseIn: orbRect),
                with: .radialGradient(
                    Gradient(colors: [
                        look.metallicHighlightColor,
                        look.metallicMidColor,
                        look.metallicDeepColor,
                    ]),
                    center: specOffset,
                    startRadius: orbR * 0.06,
                    endRadius: orbR * 1.18
                )
            )

            // Fine horizontal brushed-metal sheen lines
            let sheenRect = orbRect.insetBy(dx: orbR * 0.16, dy: orbR * 0.22)
            for row in 0..<7 {
                let fy = sheenRect.minY + (CGFloat(row) / 6.0) * sheenRect.height
                let halfSpan = sqrt(max(0, orbR * orbR - (fy - center.y) * (fy - center.y))) * 0.88
                var line = Path()
                line.move(to: CGPoint(x: center.x - halfSpan, y: fy))
                line.addLine(to: CGPoint(x: center.x + halfSpan, y: fy))
                context.stroke(
                    line,
                    with: .color(look.metallicHighlightColor.opacity(row % 2 == 0 ? 0.14 : 0.06)),
                    lineWidth: 0.8
                )
            }

            // Fresnel rim ring
            context.stroke(
                Path(ellipseIn: orbRect.insetBy(dx: 0.8, dy: 0.8)),
                with: .linearGradient(
                    Gradient(colors: [
                        accent.opacity(state == .idle ? 0.45 : 0.92),
                        look.metallicHighlightColor.opacity(0.60),
                        look.metallicDeepColor.opacity(0.65),
                    ]),
                    startPoint: CGPoint(x: orbRect.minX, y: orbRect.minY),
                    endPoint: CGPoint(x: orbRect.maxX, y: orbRect.maxY)
                ),
                lineWidth: state == .idle ? 1.2 : 2.1
            )

            // Centered geometric xdive X sculpture
            let markSize = orbR * 1.02
            let markRect = CGRect(
                x: center.x - markSize * 0.5,
                y: center.y - markSize * 0.5,
                width: markSize,
                height: markSize
            )
            let markPath = XDiveMarkShape().path(in: markRect)
            context.fill(markPath, with: .color(look.metallicDeepColor.opacity(0.92)))
            context.stroke(
                markPath,
                with: .color(look.metallicHighlightColor.opacity(0.42)),
                lineWidth: max(0.6, orbR * 0.024)
            )
        }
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
