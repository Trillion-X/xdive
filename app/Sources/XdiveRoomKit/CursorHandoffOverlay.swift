import SwiftUI

/// Renders the signature 520 ms Mac <-> phone bezel-crossing cursor handoff animation:
/// 44 pt glowing portal slit, tapered comet trail, velocity-stretched X cursor projectile,
/// and arrival ripple ring. Falls back cleanly to a 220 ms crossfade under Reduce Motion.
public struct CursorHandoffOverlay: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var event: CursorHandoffEvent?
    public var startedAt: Date?
    public var targetAnchor: CGPoint?
    public var onComplete: (() -> Void)?

    private let engine = CursorHandoffEngine()

    public init(
        event: CursorHandoffEvent?,
        startedAt: Date?,
        targetAnchor: CGPoint? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        self.event = event
        self.startedAt = startedAt
        self.targetAnchor = targetAnchor
        self.onComplete = onComplete
    }

    public var body: some View {
        GeometryReader { proxy in
            if let event, let startedAt {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                    let frame = engine.frame(
                        event: event,
                        elapsed: elapsed,
                        bounds: proxy.size,
                        targetOverride: targetAnchor,
                        reduceMotion: reduceMotion
                    )
                    handoffCanvas(event: event, frame: frame)
                        .onChange(of: frame.isFinished) { _, finished in
                            if finished {
                                onComplete?()
                            }
                        }
                }
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }

    private func handoffCanvas(event: CursorHandoffEvent, frame: CursorHandoffFrame) -> some View {
        let glowColor = event.accentCSS.map { look.color(fromCSS: $0) } ?? look.portalGlowColor

        return Canvas { context, _ in
            // 1. 44 pt glowing bezel portal slit
            if frame.portalOpacity > 0.01 {
                let slitRect = CGRect(
                    x: frame.portalCenter.x - frame.portalSize.width * 0.5,
                    y: frame.portalCenter.y - frame.portalSize.height * 0.5,
                    width: frame.portalSize.width,
                    height: frame.portalSize.height
                )
                let haloRect = slitRect.insetBy(dx: -12, dy: -12)
                context.fill(
                    Path(roundedRect: haloRect, cornerRadius: 12),
                    with: .radialGradient(
                        Gradient(colors: [
                            glowColor.opacity(0.65 * frame.portalOpacity),
                            glowColor.opacity(0.0),
                        ]),
                        center: frame.portalCenter,
                        startRadius: 2,
                        endRadius: max(haloRect.width, haloRect.height) * 0.6
                    )
                )
                context.fill(
                    Path(roundedRect: slitRect, cornerRadius: 3),
                    with: .color(look.metallicHighlightColor.opacity(0.95 * frame.portalOpacity))
                )
            }

            // 2. Tapered motion comet ribbon
            if frame.cometPoints.count >= 2 && !reduceMotion {
                for idx in 0..<(frame.cometPoints.count - 1) {
                    let p0 = frame.cometPoints[idx]
                    let p1 = frame.cometPoints[idx + 1]
                    let frac = 1.0 - (Double(idx) / Double(frame.cometPoints.count))
                    var seg = Path()
                    seg.move(to: p0)
                    seg.addLine(to: p1)
                    let width = CGFloat(0.6 + frac * frac * 5.2)
                    context.stroke(
                        seg,
                        with: .color(glowColor.opacity(0.55 * frac * frame.orbOpacity)),
                        style: StrokeStyle(lineWidth: width, lineCap: .round)
                    )
                }
            }

            // 3. Arrival ripple ring
            if frame.rippleProgress > 0.01 {
                let r = CGFloat(10.0 + frame.rippleProgress * 44.0)
                let rect = CGRect(
                    x: frame.position.x - r,
                    y: frame.position.y - r,
                    width: r * 2,
                    height: r * 2
                )
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(glowColor.opacity((1.0 - frame.rippleProgress) * 0.65)),
                    lineWidth: CGFloat(max(0.8, 2.6 * (1.0 - frame.rippleProgress)))
                )
            }

            // 4. Stretched metallic X projectile
            if frame.orbOpacity > 0.01 {
                var sub = context
                sub.translateBy(x: frame.position.x, y: frame.position.y)
                if !reduceMotion {
                    sub.rotate(by: .radians(frame.angleRadians))
                    sub.scaleBy(
                        x: CGFloat(frame.stretchAlongAxis * frame.scale),
                        y: CGFloat(frame.squashOrthogonal * frame.scale)
                    )
                    sub.rotate(by: .radians(-frame.angleRadians))
                }
                let r: CGFloat = 18.0
                let bodyRect = CGRect(x: -r, y: -r, width: r * 2, height: r * 2)
                sub.fill(
                    Path(ellipseIn: bodyRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            look.metallicHighlightColor.opacity(frame.orbOpacity),
                            look.metallicMidColor.opacity(frame.orbOpacity),
                            glowColor.opacity(0.85 * frame.orbOpacity),
                        ]),
                        center: CGPoint(x: -5, y: -5),
                        startRadius: 2,
                        endRadius: r * 1.15
                    )
                )
                let markRect = bodyRect.insetBy(dx: 7, dy: 7)
                sub.fill(
                    XDiveMarkShape().path(in: markRect),
                    with: .color(look.metallicDeepColor.opacity(frame.orbOpacity))
                )
            }
        }
    }
}
