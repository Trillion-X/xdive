import SwiftUI

/// The folding header's words and chevron. Family `folding-header`: `read-data/mac-look/folding-header.json`.
public struct FoldingHeaderLook: LookRows {
    public static var key: String { "folding-header" }

    public var text: PartTextLook
    public var hover: LookColour
    public var gap: Double
    public var height: Double
    public var chevron: FieldSymbolLook
    /// How far the chevron is turned while the group is open, in degrees.
    public var openTurn: Double
    public var motion: AnimationLook
    /// What a screen reader says for each state.
    public var folded: String
    public var open: String
}

/// The name of a group. A click anywhere on its line folds the group or opens it; the caller keeps which.
public struct FoldingHeader: View {
    public var text: String
    public var isFolded: Bool
    public var action: () -> Void

    @State private var hovered = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(text: String, isFolded: Bool, action: @escaping () -> Void) {
        self.text = text
        self.isFolded = isFolded
        self.action = action
    }

    public var body: some View {
        let rows = look.rows(FoldingHeaderLook.self)
        Button(action: action) {
            HStack(spacing: CGFloat(rows.gap)) {
                Text(text)
                    .font(.system(size: CGFloat(rows.text.size), weight: rows.text.weight.value))
                    .foregroundStyle(look.colour(hovered ? rows.hover : rows.text.colour, scheme: scheme))
                    .lineLimit(1)
                Image(systemName: rows.chevron.symbol)
                    .font(rows.chevron.font)
                    .foregroundStyle(look.colour(rows.chevron.colour, scheme: scheme))
                    .rotationEffect(.degrees(isFolded ? 0 : rows.openTurn))
                Spacer(minLength: 0)
            }
            .frame(height: CGFloat(rows.height))
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .animation(look.partAnimation(rows.motion, reduceMotion: reduceMotion), value: isFolded)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityValue(isFolded ? rows.folded : rows.open)
        .accessibilityAddTraits([.isHeader, .isButton])
        .accessibilityAction { action() }
    }
}
