import SwiftUI

/// Family `menu-card`: `read-data/mac-look/menu-card.json`.
public struct MenuCardLook: LookRows {
    public static var key: String { "menu-card" }

    /// How wide a card is, and one with a few short lines only.
    public var wide, narrow: Double
    /// From the card's edge to what is in it: at the sides, and at the top and the bottom.
    public var side, end: Double
    /// From the card's edge to a line that can be pressed. The line's own padding brings its words back to the edge of all others.
    public var lineEdge: Double
    /// Between two lines, and above lines that stand apart.
    public var lineGap, apart: Double
    /// Between the name, and each group of what is in the card.
    public var gap: Double
    public var nameSize: Double
    public var nameWeight: String
    public var nameHeight: Double
    public var ink: LookColour
}

/// What hangs at a button: its name, but only where the button doesn't say it, one control at the end of that line if it needs one, then what
/// is in it. It draws no ground: that is the bubble's, and what the bubble keeps free counts as the card's own edge. Lines that can be
/// pressed stand in `MenuCardLines`.
public struct MenuCard<End: View, Content: View>: View {
    private let name: String?, isNarrow: Bool, end: End, content: Content

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.bubbleInsets) private var bubble

    public init(_ name: String? = nil, isNarrow: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder end: () -> End) {
        (self.name, self.isNarrow, self.content, self.end) = (name, isNarrow, content(), end())
    }

    public var body: some View {
        let rows = look.rows(MenuCardLook.self)
        VStack(alignment: .leading, spacing: rows.gap) {
            if let name {
                HStack(spacing: rows.gap) {
                    Text(name).font(.system(size: rows.nameSize, weight: .named(rows.nameWeight))).foregroundStyle(look.colour(rows.ink, scheme: scheme))
                        .lineLimit(1).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    end
                }
                .frame(minHeight: rows.nameHeight)
            }
            content
        }
        .padding(EdgeInsets(top: rows.end - bubble.top, leading: rows.side - bubble.leading, bottom: rows.end - bubble.bottom, trailing: rows.side - bubble.trailing))
        .frame(width: (isNarrow ? rows.narrow : rows.wide) - bubble.leading - bubble.trailing, alignment: .leading)
    }
}

public extension MenuCard where End == EmptyView {
    init(_ name: String? = nil, isNarrow: Bool = false, @ViewBuilder content: () -> Content) {
        self.init(name, isNarrow: isNarrow, content: content) { EmptyView() }
    }
}

/// Lines of a card that can be pressed (`ScreenLookMenuRow`). They reach out to the card's edge, and what is chosen shows by its ground alone.
public struct MenuCardLines<Lines: View>: View {
    private let high: CGFloat?, isApart: Bool, lines: Lines

    @Environment(\.macLook) private var look

    /// - Parameters:
    ///   - high: From this height on the lines scroll.
    ///   - isApart: They do something else than the lines above them.
    public init(high: CGFloat? = nil, isApart: Bool = false, @ViewBuilder lines: () -> Lines) { (self.high, self.isApart, self.lines) = (high, isApart, lines()) }

    public var body: some View {
        let rows = look.rows(MenuCardLook.self)
        let all = VStack(alignment: .leading, spacing: rows.lineGap) { lines }
        Group {
            if let high {
                ScrollView { all }.frame(maxHeight: high).fixedSize(horizontal: false, vertical: true)
            } else {
                all
            }
        }
        .environment(\.menuRowMarksChoice, false)
        .padding(.horizontal, rows.lineEdge - rows.side)
        .padding(.vertical, rows.lineEdge - rows.end)
        .padding(.top, isApart ? rows.apart : 0)
    }
}

public extension EnvironmentValues {
    /// What the bubble around this already keeps free at its edges.
    @Entry var bubbleInsets = EdgeInsets()
}
