import SwiftUI

/// Unified popover silhouette: continuous rounded rectangle seamlessly joined to
/// a smooth Apple-curve rounded arrow caret (rounded apex + concave base fillets)
/// on either the `.top` or `.bottom` edge.
///
/// Using one `InsettableShape` for the backing fill, refraction, specular border,
/// and WindowServer shadow guarantees the arrow nub is 100% the exact same color
/// as the popover body with zero AppKit `NSPopover` gray triangle seam.
public struct PopoverBubbleShape: InsettableShape {
    public static let defaultCornerRadius: CGFloat = 18
    public static let defaultArrowWidth: CGFloat = 24
    public static let defaultArrowHeight: CGFloat = 10
    public static let defaultApexRadius: CGFloat = 3
    public static let defaultBaseFilletRadius: CGFloat = 5

    public var cornerRadius: CGFloat
    public var arrowWidth: CGFloat
    public var arrowHeight: CGFloat
    /// Horizontal center of the arrow caret in local coordinates (`0...rect.width`).
    /// `nil` centers the arrow at `rect.midX`. Clamped safely inside the corner radii.
    public var arrowOffsetX: CGFloat?
    public var apexRadius: CGFloat
    public var baseFilletRadius: CGFloat
    /// Edge where the arrow caret protrudes (`.top` points up; `.bottom` points down).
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

    /// Clamps a requested arrow X center so the arrow base and concave fillets
    /// always sit cleanly on the flat edge between the left and right corners.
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

        // Solve exact tangent flanks from (ax ± halfW, bodyTop) to the apex circle
        // centered at (ax, r.minY + apexR) so the rounded apex peaks at EXACTLY y = r.minY.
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

        // Left concave base fillet -> left flank -> rounded apex -> right flank -> right concave base fillet
        path.addArc(
            tangent1End: CGPoint(x: ax - halfW, y: bodyTop),
            tangent2End: CGPoint(x: ax, y: yVirtual),
            radius: baseFillet
        )
        path.addArc(
            tangent1End: CGPoint(x: ax, y: yVirtual),
            tangent2End: CGPoint(x: ax + halfW, y: bodyTop),
            radius: apexR
        )
        path.addArc(
            tangent1End: CGPoint(x: ax + halfW, y: bodyTop),
            tangent2End: CGPoint(x: r.maxX - cr, y: bodyTop),
            radius: baseFillet
        )

        // Four rounded body corners
        path.addArc(
            tangent1End: CGPoint(x: r.maxX, y: bodyTop),
            tangent2End: CGPoint(x: r.maxX, y: r.maxY - cr),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.maxX, y: r.maxY),
            tangent2End: CGPoint(x: r.minX + cr, y: r.maxY),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.minX, y: r.maxY),
            tangent2End: CGPoint(x: r.minX, y: bodyTop + cr),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.minX, y: bodyTop),
            tangent2End: CGPoint(x: r.minX + cr, y: bodyTop),
            radius: cr
        )
        path.closeSubpath()

        if arrowEdge == .bottom {
            let flip = CGAffineTransform(translationX: 0, y: rect.minY + rect.maxY).scaledBy(x: 1, y: -1)
            return path.applying(flip)
        }
        return path
    }
}
