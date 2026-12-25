import SwiftUI

/// A colour in each state of a menu row piece. Destructive wins over selected, selected over lit, lit over rest.
public struct MenuRowTones: Codable, Sendable, Equatable {
    public var rest: LookColour
    public var hover: LookColour
    public var selected: LookColour
    public var destructive: LookColour

    func colour(isDestructive: Bool, isSelected: Bool, isLit: Bool) -> LookColour {
        if isDestructive { return destructive }
        if isSelected { return selected }
        return isLit ? hover : rest
    }
}

/// A row's fill in each state. A lit row (hovered or highlighted) takes hover, or destructive hover; a selected one, selected.
public struct MenuRowFills: Codable, Sendable, Equatable {
    public var rest: LookColour
    public var hover: LookColour
    public var selected: LookColour
    public var destructiveHover: LookColour

    func colour(isDestructive: Bool, isSelected: Bool, isLit: Bool) -> LookColour {
        if isLit { return isDestructive ? destructiveHover : hover }
        return isSelected ? selected : rest
    }
}

/// The menu and option row's numbers. Row path: `menu`. The base rows are the option row's values; an app's folder overrides what differs.
public struct MenuRowLook: LookRows {
    public static var key: String { "menu" }
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var verticalPadding: Double
    public var verticalPaddingWithSubtitle: Double
    /// Minimum height of a row without a second line, or null for none.
    public var minHeight: Double?
    public var minHeightWithSubtitle: Double?
    public var spacing: Double
    public var textSpacing: Double
    /// Space between the text and the trailing check mark or text.
    public var trailingGap: Double
    public var dot: MenuRowDotRows
    public var symbol: MenuRowSymbolRows
    public var label: MenuRowLabelRows
    public var subtitle: MenuRowSubtitleRows
    /// The check mark shown on the selected row, or null for none (the row then shows only its fill).
    public var checkmark: FieldSymbolLook?
    public var trailing: FieldLabelLook
    public var fill: MenuRowFills
    public var hoverMotion: AnimationLook?
    public var disabledOpacity: Double
}

public struct MenuRowDotRows: Codable, Sendable, Equatable {
    public var size: Double
    /// The width the dot is set in, so the text lines up.
    public var frame: Double
}

public struct MenuRowSymbolRows: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var frame: Double
    public var tones: MenuRowTones
}

public struct MenuRowLabelRows: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var selectedWeight: PartTextWeight
    public var tones: MenuRowTones
}

public struct MenuRowSubtitleRows: Codable, Sendable, Equatable {
    public var size: Double
    public var lines: Int
    public var colour: LookColour
}

/// One menu or option row: an optional dot or symbol, a label, an optional second line, and on the right a check mark
/// (when selected, if the rows show one) or trailing text. Hover, keyboard highlight and selection each have their own fill.
public struct ScreenLookMenuRow: View {
    public var label: String
    public var subtitle: String?
    public var dotColor: Color?
    public var symbol: String?
    /// A mark before the label in place of a symbol: a PlaceMark or a FaceTile.
    public var mark: AnyView?
    public var destructive: Bool
    public var trailingText: String?
    /// A symbol at the end that says how it stands: a speaker, crossed out when it is quiet.
    public var trailingSymbol: String?
    public var isSelected: Bool
    /// Shown as hovered: the keyboard's highlight in a dropdown.
    public var isHighlighted: Bool
    public var action: () -> Void

    @State private var hovered = false

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.menuRowMarksChoice) private var marksChoice
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        label: String,
        subtitle: String? = nil,
        dotColor: Color? = nil,
        symbol: String? = nil,
        mark: AnyView? = nil,
        destructive: Bool = false,
        trailingText: String? = nil,
        trailingSymbol: String? = nil,
        isSelected: Bool = false,
        isHighlighted: Bool = false,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.subtitle = subtitle
        self.dotColor = dotColor
        self.symbol = symbol
        self.mark = mark
        self.destructive = destructive
        self.trailingText = trailingText
        self.trailingSymbol = trailingSymbol
        self.isSelected = isSelected
        self.isHighlighted = isHighlighted
        self.action = action
    }

    public var body: some View {
        let rows = look.rows(MenuRowLook.self)
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        let hasSubtitle = !(subtitle ?? "").isEmpty
        let isLit = hovered || isHighlighted
        let isMarked = isSelected && marksChoice
        let labelWeight = isMarked ? rows.label.selectedWeight : rows.label.weight
        let labelFont = Font.system(size: CGFloat(rows.label.size), weight: labelWeight.value)
        let labelColour = rows.label.tones.colour(isDestructive: destructive, isSelected: isMarked, isLit: isLit)
        let symbolColour = rows.symbol.tones.colour(isDestructive: destructive, isSelected: isMarked, isLit: isLit)
        let fillColour = rows.fill.colour(isDestructive: destructive, isSelected: isSelected, isLit: isLit)

        Button(action: action) {
            HStack(spacing: CGFloat(rows.spacing)) {
                if let mark {
                    mark.accessibilityHidden(true)
                } else if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: CGFloat(rows.dot.size), height: CGFloat(rows.dot.size))
                        .frame(width: CGFloat(rows.dot.frame))
                        .accessibilityHidden(true)
                } else if let symbol {
                    image(symbol, rows: rows.symbol, colour: symbolColour)
                }

                VStack(alignment: .leading, spacing: CGFloat(rows.textSpacing)) {
                    Text(label)
                        .font(labelFont)
                        .foregroundStyle(look.colour(labelColour, scheme: scheme))
                        .lineLimit(1)
                    if let subtitle, hasSubtitle {
                        Text(subtitle)
                            .font(.system(size: CGFloat(rows.subtitle.size)))
                            .foregroundStyle(look.colour(rows.subtitle.colour, scheme: scheme))
                            .lineLimit(rows.subtitle.lines)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: CGFloat(rows.trailingGap))

                if isMarked, let check = rows.checkmark {
                    Image(systemName: check.symbol)
                        .font(check.font)
                        .foregroundStyle(look.colour(check.colour, scheme: scheme))
                }
                if let trailingText {
                    Text(trailingText)
                        .font(rows.trailing.font.font)
                        .foregroundStyle(look.colour(rows.trailing.colour, scheme: scheme))
                }
                if let trailingSymbol {
                    image(trailingSymbol, rows: rows.symbol, colour: symbolColour)
                }
            }
            .padding(.horizontal, CGFloat(rows.horizontalPadding))
            .modifier(MinimumHeight(height: hasSubtitle ? rows.minHeightWithSubtitle : rows.minHeight))
            .padding(.vertical, CGFloat(hasSubtitle ? rows.verticalPaddingWithSubtitle : rows.verticalPadding))
            .background(shape.fill(look.colour(fillColour, scheme: scheme)))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : rows.disabledOpacity)
            .animation(look.partAnimation(rows.hoverMotion, reduceMotion: reduceMotion), value: isLit)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovered = $0 }
    }

    private func image(_ name: String, rows: MenuRowSymbolRows, colour: LookColour) -> some View {
        Image(systemName: name)
            .font(.system(size: CGFloat(rows.size), weight: rows.weight.value))
            .foregroundStyle(look.colour(colour, scheme: scheme))
            .frame(width: CGFloat(rows.frame))
            .accessibilityHidden(true)
    }
}

public extension EnvironmentValues {
    /// Whether a chosen row also has a check mark and letters and a symbol of their own. Off where its ground alone says it (`MenuCardLines`).
    @Entry var menuRowMarksChoice = true
}

/// A minimum height only when the rows name one (a row with no minimum names none).
private struct MinimumHeight: ViewModifier {
    let height: Double?

    func body(content: Content) -> some View {
        if let height {
            content.frame(minHeight: CGFloat(height))
        } else {
            content
        }
    }
}
