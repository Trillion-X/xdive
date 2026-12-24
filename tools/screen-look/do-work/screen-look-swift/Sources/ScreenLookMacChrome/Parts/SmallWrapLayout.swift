import SwiftUI

/// Places children left to right and starts a new line when the next child would pass the width. Spacing and the three
/// choices the apps differ in come from the `small.wrap` row (`WrapRows`). Use it as `WrapLayout(look: look) { ... }`.
public struct WrapLayout: Layout {
    private let rows: WrapRows

    /// `spacing` replaces both gaps of the row, for a caller with its own gap. Nil keeps the row's.
    public init(look: MacLook, spacing: Double? = nil) {
        var wrap = look.rows(SmallLook.self).wrap
        if let spacing {
            wrap.horizontalSpacing = spacing
            wrap.verticalSpacing = spacing
        }
        rows = wrap
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let arranged = Self.arrange(sizes, limit: proposal.width ?? .infinity, tolerance: 0, rows: rows)
        let width: CGFloat
        if rows.fillsProposal {
            width = proposal.width ?? arranged.width
        } else {
            width = proposal.width.map { min($0, arranged.width) } ?? arranged.width
        }
        return CGSize(width: width, height: arranged.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let arranged = Self.arrange(sizes, limit: bounds.width, tolerance: CGFloat(rows.placementTolerance), rows: rows)
        for (index, subview) in subviews.enumerated() {
            let origin = arranged.origins[index]
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(sizes[index])
            )
        }
    }

    /// Each child's top left corner, relative to the layout's top left, and the width and height the lines take.
    /// A child starts a new line when a gap would push it past `limit + tolerance`, and a line with nothing on it never wraps.
    static func arrange(
        _ sizes: [CGSize], limit: CGFloat, tolerance: CGFloat, rows: WrapRows
    ) -> (origins: [CGPoint], width: CGFloat, height: CGFloat) {
        let gap = CGFloat(rows.horizontalSpacing)
        let lineGap = CGFloat(rows.verticalSpacing)
        var origins: [CGPoint] = []
        var lineEnd: CGFloat = 0
        var lineCount = 0
        var lineHeight: CGFloat = 0
        var top: CGFloat = 0
        var widest: CGFloat = 0

        for size in sizes {
            let gapFollows = rows.gapAfterEmpty ? lineCount > 0 : lineEnd > 0
            var start = gapFollows ? lineEnd + gap : 0
            if start > 0 && start + size.width > limit + tolerance {
                top += lineHeight + lineGap
                lineHeight = 0
                lineCount = 0
                start = 0
            }
            origins.append(CGPoint(x: start, y: top))
            lineEnd = start + size.width
            lineCount += 1
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, lineEnd)
        }
        return (origins, widest, top + lineHeight)
    }
}
