import SwiftUI

/// Places children left to right and starts a new line when the next child would pass the width. Spacing and the three
/// choices the apps differ in come from the `small.wrap` row (`WrapRows`). Use it as `WrapLayout(look: look) { ... }`.
public struct WrapLayout: Layout {
    private let rows: WrapRows
    private let isCentred: Bool

    /// `spacing` replaces both gaps of the row, for a caller with its own gap, and `lineSpacing` the one between lines. Nil keeps the
    /// row's. `isCentred`: every line stands in the middle, and all are about as long, so no word is left alone.
    public init(look: MacLook, spacing: Double? = nil, lineSpacing: Double? = nil, isCentred: Bool = false) {
        var wrap = look.rows(SmallLook.self).wrap
        if let spacing {
            wrap.horizontalSpacing = spacing
            wrap.verticalSpacing = spacing
        }
        if let lineSpacing { wrap.verticalSpacing = lineSpacing }
        self.isCentred = isCentred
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
        var arranged = Self.arrange(sizes, limit: bounds.width, tolerance: CGFloat(rows.placementTolerance), rows: rows)
        while isCentred {
            let closer = Self.arrange(sizes, limit: arranged.width - 1, tolerance: 0, rows: rows)
            guard closer.height == arranged.height, closer.width < arranged.width else { break }
            arranged = closer
        }
        for (index, subview) in subviews.enumerated() {
            var origin = arranged.origins[index]
            if isCentred, let last = arranged.origins.lastIndex(where: { $0.y == origin.y }) {
                origin.x += max(bounds.width - arranged.origins[last].x - sizes[last].width, 0) / 2
            }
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

/// Words in the middle, in lines about as long as each other, so no short rest stands alone in the last one. It takes no more lines than they need.
public struct EvenLines: Layout {
    public init() {}

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let words = subviews.first, let wide = proposal.width, wide.isFinite else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        let whole = words.sizeThatFits(.init(width: wide, height: nil))
        var tooNarrow = whole.width / 2, fits = whole.width
        while fits - tooNarrow > 1 {
            let middle = (tooNarrow + fits) / 2
            if words.sizeThatFits(.init(width: middle, height: nil)).height > whole.height + 0.5 { tooNarrow = middle } else { fits = middle }
        }
        return CGSize(width: fits.rounded(.up), height: whole.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}
