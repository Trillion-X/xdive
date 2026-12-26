import SwiftUI

/// ONE canonical rounded-apex + concave-fillet Liquid Glass popover bubble shape supporting
/// ALL 4 edges (`.top`, `.bottom`, `.leading`, `.trailing`) at ANY offset along that edge.
/// Shared by `xdive` and `stream-operator-cockpit` via `tools/screen-look/do-work/swift`.
public struct PopoverBubbleShape: InsettableShape {
    public static let defaultCornerRadius: CGFloat = 14
    public static let defaultArrowWidth: CGFloat = 20
    public static let defaultArrowHeight: CGFloat = 8
    public static let defaultApexRadius: CGFloat = 2.5
    public static let defaultBaseFilletRadius: CGFloat = 4
    /// What a bubble keeps free at each edge around whatever is in it, without the room for its triangle.
    public static let insets = EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)

    public var cornerRadius: CGFloat
    public var arrowWidth: CGFloat
    public var arrowHeight: CGFloat
    public var arrowOffsetX: CGFloat?
    public var apexRadius: CGFloat
    public var baseFilletRadius: CGFloat
    public var arrowEdge: Edge
    public var insetAmount: CGFloat

    public init(
        cornerRadius: CGFloat = defaultCornerRadius,
        arrowWidth: CGFloat = defaultArrowWidth,
        arrowHeight: CGFloat = defaultArrowHeight,
        arrowOffsetX: CGFloat? = nil,
        apexRadius: CGFloat = defaultApexRadius,
        baseFilletRadius: CGFloat = defaultBaseFilletRadius,
        arrowEdge: Edge = .top,
        insetAmount: CGFloat = 0
    ) {
        self.cornerRadius = cornerRadius
        self.arrowWidth = arrowWidth
        self.arrowHeight = arrowHeight
        self.arrowOffsetX = arrowOffsetX
        self.apexRadius = apexRadius
        self.baseFilletRadius = baseFilletRadius
        self.arrowEdge = arrowEdge
        self.insetAmount = insetAmount
    }

    public func inset(by amount: CGFloat) -> PopoverBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    public static func clampedArrowOffsetX(
        _ proposed: CGFloat?,
        in width: CGFloat,
        cornerRadius: CGFloat = defaultCornerRadius,
        arrowWidth: CGFloat = defaultArrowWidth,
        baseFilletRadius: CGFloat = defaultBaseFilletRadius
    ) -> CGFloat {
        let halfFootprint = arrowWidth / 2 + baseFilletRadius
        let minX = cornerRadius + halfFootprint
        let maxX = width - cornerRadius - halfFootprint
        guard minX <= maxX else { return width / 2 }
        let target = proposed ?? (width / 2)
        return min(max(target, minX), maxX)
    }

    public func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        // Generalized 4-edge support: compute ONE canonical top-arrow path in canonical (or transposed)
        // coordinates, then map cleanly onto .top, .bottom, .leading, or .trailing at ANY offset!
        if arrowEdge == .leading || arrowEdge == .trailing {
            let transposed = CGRect(x: 0, y: 0, width: rect.height, height: rect.width)
            let basePath = topArrowPath(in: transposed)
            let xf: CGAffineTransform = (arrowEdge == .leading)
                ? CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: rect.minX, ty: rect.minY)
                : CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: rect.maxX, ty: rect.minY)
            return basePath.applying(xf)
        }
        let basePath = topArrowPath(in: rect)
        if arrowEdge == .bottom {
            let flip = CGAffineTransform(translationX: 0, y: rect.minY + rect.maxY).scaledBy(x: 1, y: -1)
            return basePath.applying(flip)
        }
        return basePath
    }

    private func topArrowPath(in rect: CGRect) -> Path {
        let inset = max(0, insetAmount)
        let r = rect.insetBy(dx: inset, dy: inset)
        guard r.width > 0, r.height > 0 else { return Path() }

        let effCR = max(0, cornerRadius - inset)
        guard arrowHeight > 0, arrowWidth > 0 else {
            return RoundedRectangle(cornerRadius: min(effCR, min(r.width, r.height) / 2), style: .continuous)
                .path(in: r)
        }

        let ah = min(arrowHeight, r.height * 0.45)
        let bodyTop = r.minY + ah
        let bodyHeight = max(0, r.maxY - bodyTop)
        let cr = max(0, min(effCR, min(r.width / 2, bodyHeight / 2)))
        let halfW = min(arrowWidth / 2, max(1, (r.width - cr * 2) / 2))
        let baseFillet = min(baseFilletRadius, max(0, (r.width - cr * 2 - halfW * 2) / 2))

        let localArrowX = Self.clampedArrowOffsetX(
            arrowOffsetX,
            in: rect.width,
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            baseFilletRadius: baseFilletRadius
        )
        let minAllowedX = r.minX + cr + halfW + baseFillet
        let maxAllowedX = r.maxX - cr - halfW - baseFillet
        let ax = minAllowedX <= maxAllowedX
            ? min(max(rect.minX + localArrowX, minAllowedX), maxAllowedX)
            : r.midX

        let apexR = min(max(0.5, apexRadius), ah * 0.45, halfW * 0.45)
        let dyCenter = ah - apexR
        let distCenter = hypot(halfW, dyCenter)
        let yVirtual: CGFloat
        if distCenter > apexR + 0.01 {
            let phi = atan2(dyCenter, halfW)
            let beta = asin(min(1, apexR / distCenter))
            let theta = phi + beta
            yVirtual = bodyTop - halfW * tan(theta)
        } else {
            yVirtual = r.minY
        }

        var path = Path()
        path.move(to: CGPoint(x: r.minX + cr, y: bodyTop))
        path.addArc(tangent1End: CGPoint(x: ax - halfW, y: bodyTop), tangent2End: CGPoint(x: ax, y: yVirtual), radius: baseFillet)
        path.addArc(tangent1End: CGPoint(x: ax, y: yVirtual), tangent2End: CGPoint(x: ax + halfW, y: bodyTop), radius: apexR)
        path.addArc(tangent1End: CGPoint(x: ax + halfW, y: bodyTop), tangent2End: CGPoint(x: r.maxX - cr, y: bodyTop), radius: baseFillet)
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: bodyTop), tangent2End: CGPoint(x: r.maxX, y: r.maxY - cr), radius: cr)
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX + cr, y: r.maxY), radius: cr)
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: bodyTop + cr), radius: cr)
        path.addArc(tangent1End: CGPoint(x: r.minX, y: bodyTop), tangent2End: CGPoint(x: r.minX + cr, y: bodyTop), radius: cr)
        path.closeSubpath()
        return path
    }
}

/// Canonical bottom-right corner resize hatch glyph for dockable & floating Screen Look popovers.
public struct PopoverResizeCornerGlyph: View {
    public var hovered: Bool
    public var restingColor: Color
    public var hoveredColor: Color

    public init(
        hovered: Bool = false,
        restingColor: Color = Color.primary.opacity(0.28),
        hoveredColor: Color = Color.primary.opacity(0.62)
    ) {
        self.hovered = hovered
        self.restingColor = restingColor
        self.hoveredColor = hoveredColor
    }

    public var body: some View {
        Canvas { ctx, size in
            var path = Path()
            path.move(to: CGPoint(x: size.width - 1.5, y: size.height - 7.5))
            path.addLine(to: CGPoint(x: size.width - 7.5, y: size.height - 1.5))
            path.move(to: CGPoint(x: size.width - 1.5, y: size.height - 3.5))
            path.addLine(to: CGPoint(x: size.width - 3.5, y: size.height - 1.5))
            ctx.stroke(
                path,
                with: .color(hovered ? hoveredColor : restingColor),
                style: StrokeStyle(lineWidth: 1.1, lineCap: .round)
            )
        }
        .frame(width: 10, height: 10)
    }
}
