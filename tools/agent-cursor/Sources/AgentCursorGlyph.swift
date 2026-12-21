// The agent cursor's look, shared by the on-screen companion (CursorCompanion) and demos:
// supports sculpted shapes (pointer, chevron, ring, orb, spark), macOS SF Symbols, emoji/glyphs,
// and custom normalized [0..1, 0..1] polyline/bezier paths; solid, linear/angular/radial gradients,
// and Liquid Glass prism fills; configurable aura, label visibility, scale, and step bubble.
// The cursor tip sits 9 points right of and below the glyph's top-left corner (9, 9).
import SwiftUI

/// Small rounded-triangle pointer (tip at top-left, soft rounded corners, subtle concave tail).
struct AgentPointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        var p = Path()
        p.move(to: pt(0.24, 0.08))
        p.addLine(to: pt(0.78, 0.26))
        p.addCurve(to: pt(0.76, 0.54), control1: pt(0.95, 0.32), control2: pt(0.94, 0.49))
        p.addQuadCurve(to: pt(0.55, 0.72), control: pt(0.60, 0.58))
        p.addCurve(to: pt(0.23, 0.78), control1: pt(0.49, 0.94), control2: pt(0.30, 0.95))
        p.addLine(to: pt(0.06, 0.25))
        p.addCurve(to: pt(0.24, 0.08), control1: pt(0.01, 0.11), control2: pt(0.11, 0.03))
        p.closeSubpath()
        return p
    }
}

/// Sleek directional chevron pointing toward the top-left tip.
struct AgentChevronShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        var p = Path()
        p.move(to: pt(0.10, 0.10))
        p.addLine(to: pt(0.92, 0.34))
        p.addQuadCurve(to: pt(0.84, 0.48), control: pt(0.96, 0.40))
        p.addLine(to: pt(0.54, 0.54))
        p.addLine(to: pt(0.48, 0.84))
        p.addQuadCurve(to: pt(0.34, 0.92), control: pt(0.40, 0.96))
        p.closeSubpath()
        return p
    }
}

/// Crisp 4-point star/sparkle shape centered in its rect.
struct AgentSparkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        var p = Path()
        p.move(to: pt(0.50, 0.04))
        p.addQuadCurve(to: pt(0.96, 0.50), control: pt(0.58, 0.42))
        p.addQuadCurve(to: pt(0.50, 0.96), control: pt(0.58, 0.58))
        p.addQuadCurve(to: pt(0.04, 0.50), control: pt(0.42, 0.58))
        p.addQuadCurve(to: pt(0.50, 0.04), control: pt(0.42, 0.42))
        p.closeSubpath()
        return p
    }
}

/// Renders an arbitrary normalized `[0..1, 0..1]` polyline / quadratic / cubic Bézier path.
struct CustomNormalizedShape: Shape {
    let segments: [CursorPathSegment]

    func path(in rect: CGRect) -> Path {
        guard !segments.isEmpty else {
            return AgentPointerShape().path(in: rect)
        }
        let w = rect.width
        let h = rect.height
        let pt = { (p: CGPoint) in CGPoint(x: rect.minX + p.x * w, y: rect.minY + p.y * h) }
        var path = Path()
        var started = false
        for seg in segments {
            switch seg {
            case .moveTo(let p):
                path.move(to: pt(p))
                started = true
            case .lineTo(let p):
                if !started {
                    path.move(to: pt(p))
                    started = true
                } else {
                    path.addLine(to: pt(p))
                }
            case .quadTo(let ctrl, let to):
                if !started {
                    path.move(to: pt(to))
                    started = true
                } else {
                    path.addQuadCurve(to: pt(to), control: pt(ctrl))
                }
            case .cubicTo(let c1, let c2, let to):
                if !started {
                    path.move(to: pt(to))
                    started = true
                } else {
                    path.addCurve(to: pt(to), control1: pt(c1), control2: pt(c2))
                }
            case .close:
                if started {
                    path.closeSubpath()
                }
            }
        }
        return path
    }
}

/// Pointer edge and shadow per system appearance; a light hairline keeps coloured cursors visible
/// on content of a similar colour.
struct PointerStyle {
    let edge: Color
    let shadow: Color

    static func forScheme(_ scheme: ColorScheme) -> PointerStyle {
        scheme == .dark
            ? PointerStyle(edge: .white.opacity(0.62), shadow: .black.opacity(0.45))
            : PointerStyle(edge: .white.opacity(0.85), shadow: .black.opacity(0.32))
    }
}

/// The cursor shape, optional name pill, and optional step bubble laid out around tip `(9, 9)`.
struct AgentCursorGlyph: View {
    let agent: String
    /// The current step, shown in a bubble under the name tag (empty: no bubble).
    var text: String = ""
    let skin: ResolvedCursorSkin
    var animationTime: Double = 0
    var reduceMotion: Bool = false
    var glowPulse: Double = 1.0
    var pointerTilt: Double = 0
    @Environment(\.colorScheme) private var scheme

    private static let tipPoint = CGPoint(x: 9, y: 9)
    private static let baseCursorBox = CGSize(width: 22, height: 23)

    var body: some View {
        let style = PointerStyle.forScheme(scheme)
        let dark = scheme == .dark
        let glow = max(0, skin.glowIntensity * glowPulse)
        let fillStyle = skin.fillStyle(at: animationTime, reduceMotion: reduceMotion)
        let edgeColor = skin.strokeColor ?? style.edge
        let glowColor = skin.glowColor
        let scale = CGFloat(skin.scale)

        // Position the cursor shape box so its `tipAnchor` lands squarely on `tipPoint` (9, 9).
        let boxW = Self.baseCursorBox.width
        let boxH = Self.baseCursorBox.height
        let boxOriginX = Self.tipPoint.x - skin.tipAnchor.x * boxW
        let boxOriginY = Self.tipPoint.y - skin.tipAnchor.y * boxH

        // Label & bubble offset gently adapt when cursor scales up so they never collide.
        let labelOffsetX: CGFloat = 24 + max(0, (scale - 1.0) * 14)
        let labelOffsetY: CGFloat = 24 + max(0, (scale - 1.0) * 14)

        ZStack(alignment: .topLeading) {
            if glow > 0.01 {
                // Soft coloured bottom aura under the cursor itself (none under the name card).
                Ellipse()
                    .fill(glowColor.opacity((dark ? 0.34 : 0.24) * glow))
                    .frame(width: 42 * scale, height: 34 * scale)
                    .blur(radius: 14)
                    .offset(x: Self.tipPoint.x - 13 * scale, y: Self.tipPoint.y - 1 * scale)

                Ellipse()
                    .fill(glowColor.opacity((dark ? 0.68 : 0.52) * glow))
                    .frame(width: 26 * scale, height: 20 * scale)
                    .blur(radius: 8)
                    .offset(x: Self.tipPoint.x - 5 * scale, y: Self.tipPoint.y + 4 * scale)
            }

            cursorBody(fillStyle: fillStyle, edgeColor: edgeColor, shadowColor: style.shadow, glowColor: glowColor, glow: glow, dark: dark)
                .frame(width: boxW, height: boxH)
                .rotationEffect(.degrees(pointerTilt), anchor: UnitPoint(x: 0.50, y: 0.84))
                .scaleEffect(scale, anchor: UnitPoint(x: skin.tipAnchor.x, y: skin.tipAnchor.y))
                .offset(x: boxOriginX, y: boxOriginY)

            if skin.showLabel && !agent.isEmpty {
                Text(agent)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(labelBackground(fillStyle: fillStyle), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(skin.fillKind == .glass ? 0.55 : 0.28), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.28), radius: 3, x: 0, y: 1.5)
                    .frame(maxWidth: 168, alignment: .leading)
                    .offset(x: labelOffsetX, y: labelOffsetY)
            }

            if !text.isEmpty {
                let bubbleY = (skin.showLabel && !agent.isEmpty) ? (labelOffsetY + 28) : labelOffsetY
                Text(text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: 300, alignment: .leading)
                    .background(Color(nsColor: .windowBackgroundColor).opacity(0.96), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(glowColor.opacity(0.55), lineWidth: 1))
                    .shadow(color: .black.opacity(0.22), radius: 4, x: 0, y: 2)
                    .offset(x: labelOffsetX, y: bubbleY)
            }
        }
    }

    private func labelBackground(fillStyle: AnyShapeStyle) -> AnyShapeStyle {
        if skin.fillKind == .glass {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [skin.primaryColor.opacity(0.82), skin.glowColor.opacity(0.75)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        return fillStyle
    }

    @ViewBuilder
    private func cursorBody(
        fillStyle: AnyShapeStyle,
        edgeColor: Color,
        shadowColor: Color,
        glowColor: Color,
        glow: Double,
        dark: Bool
    ) -> some View {
        let isGlass = skin.fillKind == .glass
        if skin.renderer == "composite_layers" && !skin.layers.isEmpty {
            compositeLayersBody(glowColor: glowColor, glow: glow, dark: dark)
        } else {
            switch skin.shape.rawValue {
            case "chevron":
                styledShape(AgentChevronShape(), fillStyle: fillStyle, edgeColor: edgeColor, shadowColor: shadowColor, glowColor: glowColor, glow: glow, dark: dark, isGlass: isGlass)
            case "spark":
                styledShape(AgentSparkShape(), fillStyle: fillStyle, edgeColor: edgeColor, shadowColor: shadowColor, glowColor: glowColor, glow: glow, dark: dark, isGlass: isGlass)
            case "path":
                styledShape(CustomNormalizedShape(segments: skin.pathSegments), fillStyle: fillStyle, edgeColor: edgeColor, shadowColor: shadowColor, glowColor: glowColor, glow: glow, dark: dark, isGlass: isGlass)
            case "ring":
                ZStack {
                    Circle()
                        .strokeBorder(fillStyle, lineWidth: 3.2)
                        .overlay(Circle().strokeBorder(edgeColor.opacity(isGlass ? 0.85 : 0.45), lineWidth: 0.75))
                    Circle()
                        .fill(fillStyle)
                        .frame(width: 5.5, height: 5.5)
                        .overlay(Circle().stroke(Color.white.opacity(0.75), lineWidth: 0.6))
                }
                .shadow(color: shadowColor, radius: 2.5, x: 0, y: 1.5)
                .shadow(color: glowColor.opacity((dark ? 0.55 : 0.38) * glow), radius: 8, x: 0, y: 4)
            case "orb":
                ZStack {
                    Circle()
                        .fill(fillStyle)
                    if isGlass {
                        Circle().fill(.ultraThinMaterial).opacity(0.45)
                    }
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [.white.opacity(0.72), .clear],
                                center: UnitPoint(x: 0.32, y: 0.28),
                                startRadius: 0.5,
                                endRadius: 9
                            )
                        )
                    Circle()
                        .strokeBorder(edgeColor.opacity(isGlass ? 0.9 : 0.65), lineWidth: isGlass ? 1.1 : 0.8)
                }
                .shadow(color: shadowColor, radius: 2.5, x: 0, y: 1.5)
                .shadow(color: glowColor.opacity((dark ? 0.60 : 0.42) * glow), radius: 9, x: 0, y: 4)
            case "symbol":
                Image(systemName: skin.symbolName)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(fillStyle)
                    .shadow(color: shadowColor, radius: 2.5, x: 0, y: 1.5)
                    .shadow(color: glowColor.opacity((dark ? 0.55 : 0.38) * glow), radius: 8, x: 0, y: 4)
            case "glyph":
                Text(skin.glyph)
                    .font(.system(size: 19))
                    .shadow(color: shadowColor, radius: 2.5, x: 0, y: 1.5)
                    .shadow(color: glowColor.opacity((dark ? 0.55 : 0.38) * glow), radius: 8, x: 0, y: 4)
            default:
                styledShape(AgentPointerShape(), fillStyle: fillStyle, edgeColor: edgeColor, shadowColor: shadowColor, glowColor: glowColor, glow: glow, dark: dark, isGlass: isGlass)
            }
        }
    }

    @ViewBuilder
    private func compositeLayersBody(glowColor: Color, glow: Double, dark: Bool) -> some View {
        ZStack {
            ForEach(Array(skin.layers.enumerated()), id: \.offset) { _, layer in
                let opacity = layer.opacity ?? 0.9
                let radius = CGFloat(layer.radiusPx ?? 14.0)
                let strokeW = CGFloat(layer.strokeWidthPx ?? 2.0)
                let layerColor = layer.color.flatMap { CursorColorParser.parse($0)?.swiftUI } ?? glowColor
                switch layer.kind.lowercased() {
                case "radial_glow":
                    let palette = (layer.colors ?? []).compactMap { CursorColorParser.parse($0)?.swiftUI }
                    let colors = palette.isEmpty ? [layerColor, .clear] : (palette + [.clear])
                    Circle()
                        .fill(RadialGradient(colors: colors, center: .center, startRadius: 1, endRadius: radius))
                        .frame(width: radius * 2, height: radius * 2)
                        .opacity(opacity)
                case "ring":
                    Circle()
                        .strokeBorder(layerColor, lineWidth: strokeW)
                        .frame(width: radius * 2, height: radius * 2)
                        .opacity(opacity)
                case "dot":
                    let strokeColor = layer.strokeColor.flatMap { CursorColorParser.parse($0)?.swiftUI }
                    Circle()
                        .fill(layerColor)
                        .frame(width: radius * 2, height: radius * 2)
                        .overlay(
                            Circle()
                                .stroke(strokeColor ?? .clear, lineWidth: strokeColor != nil ? strokeW : 0)
                        )
                        .opacity(opacity)
                case "crosshair":
                    ZStack {
                        Rectangle().fill(layerColor).frame(width: radius * 2, height: strokeW)
                        Rectangle().fill(layerColor).frame(width: strokeW, height: radius * 2)
                    }
                    .opacity(opacity)
                default:
                    EmptyView()
                }
            }
        }
        .shadow(color: glowColor.opacity((dark ? 0.55 : 0.35) * glow), radius: 6, x: 0, y: 2)
    }

    @ViewBuilder
    private func styledShape<S: Shape>(
        _ shape: S,
        fillStyle: AnyShapeStyle,
        edgeColor: Color,
        shadowColor: Color,
        glowColor: Color,
        glow: Double,
        dark: Bool,
        isGlass: Bool
    ) -> some View {
        ZStack {
            if isGlass {
                shape.fill(.ultraThinMaterial)
                shape.fill(fillStyle)
                // Prismatic specular highlight across the glass surface
                shape.fill(
                    LinearGradient(
                        colors: [.white.opacity(0.55), .clear, .white.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                shape.stroke(Color.white.opacity(0.88), lineWidth: 1.1)
            } else {
                shape.fill(fillStyle)
                shape.stroke(edgeColor, lineWidth: 0.75)
            }
        }
        .shadow(color: shadowColor, radius: 2.5, x: 0, y: 1.5)
        .shadow(color: glowColor.opacity((dark ? 0.55 : 0.38) * glow), radius: 8, x: 0, y: 4)
    }
}
