import SwiftUI

/// One size of the option row. Row path: `option-row.sizes.regular` or `option-row.sizes.compact`.
public struct OptionRowSize: Codable, Sendable, Equatable {
    public var height: Double
    public var horizontalPadding: Double
    /// Space between the symbol, the words, the tag and the trailing control.
    public var spacing: Double
    public var symbolSize: Double
    public var symbolWeight: PartTextWeight
    public var symbolFrame: Double
    public var labelSize: Double
    public var checkSize: Double
    public var checkWeight: PartTextWeight
}

public struct OptionRowSizes: Codable, Sendable, Equatable {
    public var regular: OptionRowSize
    public var compact: OptionRowSize
}

/// The small words tag beside the label. Its colours come from the caller.
public struct OptionRowTagRows: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var horizontalPadding: Double
    public var verticalPadding: Double
    public var cornerRadius: Double
}

public struct OptionRowFills: Codable, Sendable, Equatable {
    public var rest: LookColour
    public var hover: LookColour
    /// The fill of the chosen row. It wins over hover.
    public var selected: LookColour
}

/// One option row's numbers. Row path: `option-row`.
public struct OptionRowLook: LookRows {
    public static var key: String { "option-row" }

    public var sizes: OptionRowSizes
    public var cornerRadius: Double
    /// The least space between the words and the check mark or the trailing control.
    public var spacerMinimum: Double
    public var labelWeight: PartTextWeight
    public var selectedLabelWeight: PartTextWeight
    public var labelColour: LookColour
    public var checkColour: LookColour
    public var fill: OptionRowFills
    public var tag: OptionRowTagRows
    public var hoverMotion: AnimationLook
}

public enum OptionRowSizeKind: Sendable {
    case regular
    case compact
}

/// A words tag beside the label, in the caller's colours.
public struct OptionRowTag: Sendable {
    public var text: String
    public var tint: Color
    public var fill: Color

    public init(text: String, tint: Color, fill: Color) {
        self.text = text
        self.tint = tint
        self.fill = fill
    }
}

/// One choosable row: a symbol, its words, an optional tag, a check mark when chosen, and an optional trailing control.
/// `accessory` is given whether the row is lit (hovered or chosen), so the control's well can follow the row.
public struct ScreenLookOptionRow: View {
    public var label: String
    public var symbol: String
    public var symbolTint: Color
    public var tag: OptionRowTag?
    public var isSelected: Bool
    public var size: OptionRowSizeKind
    public var accessory: ((Bool) -> AnyView)?
    public var action: () -> Void

    @State private var hovered = false

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        label: String,
        symbol: String,
        symbolTint: Color,
        tag: OptionRowTag? = nil,
        isSelected: Bool,
        size: OptionRowSizeKind = .regular,
        accessory: ((Bool) -> AnyView)? = nil,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.symbol = symbol
        self.symbolTint = symbolTint
        self.tag = tag
        self.isSelected = isSelected
        self.size = size
        self.accessory = accessory
        self.action = action
    }

    public var body: some View {
        let rows = look.rows(OptionRowLook.self)
        let row = size == .regular ? rows.sizes.regular : rows.sizes.compact
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        let fill = isSelected ? rows.fill.selected : (hovered ? rows.fill.hover : rows.fill.rest)

        HStack(spacing: CGFloat(row.spacing)) {
            Button(action: action) {
                HStack(spacing: CGFloat(row.spacing)) {
                    Image(systemName: symbol)
                        .font(.system(size: CGFloat(row.symbolSize), weight: row.symbolWeight.value))
                        .foregroundStyle(symbolTint)
                        .frame(width: CGFloat(row.symbolFrame))

                    Text(label)
                        .font(.system(size: CGFloat(row.labelSize), weight: isSelected ? rows.selectedLabelWeight.value : rows.labelWeight.value))
                        .foregroundStyle(look.colour(rows.labelColour, scheme: scheme))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let tag {
                        Text(tag.text)
                            .font(.system(size: CGFloat(rows.tag.size), weight: rows.tag.weight.value))
                            .foregroundStyle(tag.tint)
                            .padding(.horizontal, CGFloat(rows.tag.horizontalPadding))
                            .padding(.vertical, CGFloat(rows.tag.verticalPadding))
                            .background(
                                RoundedRectangle(cornerRadius: CGFloat(rows.tag.cornerRadius), style: .continuous)
                                    .fill(tag.fill)
                            )
                    }

                    Spacer(minLength: CGFloat(rows.spacerMinimum))

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: CGFloat(row.checkSize), weight: row.checkWeight.value))
                            .foregroundStyle(look.colour(rows.checkColour, scheme: scheme))
                    }
                }
                // The whole row up to the trailing control can be clicked, its edges too
                .padding(.leading, CGFloat(row.horizontalPadding))
                .padding(.trailing, accessory == nil ? CGFloat(row.horizontalPadding) : 0)
                .frame(height: CGFloat(row.height))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let accessory {
                accessory(hovered || isSelected)
                    .padding(.trailing, CGFloat(row.horizontalPadding))
            }
        }
        .background(shape.fill(look.colour(fill, scheme: scheme)))
        .animation(look.partAnimation(rows.hoverMotion, reduceMotion: reduceMotion), value: hovered)
        .onHover { hovered = $0 }
    }
}
