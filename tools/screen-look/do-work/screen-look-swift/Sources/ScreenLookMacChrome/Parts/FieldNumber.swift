import SwiftUI

/// A number field with an optional prefix and suffix (for example `$` and `USD`). Its numbers are rows (`field.number`).
public struct ScreenLookNumericField: View {
    public var title: String
    @Binding public var value: Double
    public var prefix: String?
    public var suffix: String?
    public var fieldWidth: CGFloat?
    public var accessibilityLabel: String

    public init(
        title: String,
        value: Binding<Double>,
        prefix: String? = nil,
        suffix: String? = nil,
        fieldWidth: CGFloat? = nil,
        accessibilityLabel: String = ""
    ) {
        self.title = title
        self._value = value
        self.prefix = prefix
        self.suffix = suffix
        self.fieldWidth = fieldWidth
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        FieldNumberFace(
            title: title,
            value: $value,
            prefix: prefix,
            suffix: suffix,
            fieldWidth: fieldWidth,
            accessibilityLabel: accessibilityLabel
        )
    }
}

/// The drawing of the number field.
struct FieldNumberFace: View {
    let title: String
    @Binding var value: Double
    var prefix: String?
    var suffix: String?
    var fieldWidth: CGFloat?
    var accessibilityLabel = ""

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let rows = look.rows(FieldLook.self).number
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)

        HStack(spacing: CGFloat(rows.spacing)) {
            if let prefix, !prefix.isEmpty {
                Text(prefix)
                    .font(rows.prefix.font.font)
                    .foregroundStyle(look.colour(rows.prefix.colour, scheme: scheme))
                    .fixedSize()
            }
            TextField(title, value: $value, format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.plain)
                .font(rows.font.font)
                .foregroundStyle(look.colour(rows.textColour, scheme: scheme))
                .multilineTextAlignment(.trailing)
                .frame(width: fieldWidth ?? CGFloat(rows.fieldWidth))
                .accessibilityLabel(accessibilityLabel.isEmpty ? title : accessibilityLabel)
            if let suffix, !suffix.isEmpty {
                Rectangle()
                    .fill(look.colour(rows.separator.colour, scheme: scheme))
                    .frame(width: CGFloat(rows.separator.width), height: CGFloat(rows.separator.height))
                Text(suffix)
                    .font(rows.suffix.font.font)
                    .foregroundStyle(look.colour(rows.suffix.colour, scheme: scheme))
                    .fixedSize()
            }
        }
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .frame(height: CGFloat(rows.height))
        .background(shape.fill(look.colour(rows.fill, scheme: scheme)))
        .overlay(shape.strokeBorder(look.colour(rows.stroke, scheme: scheme), lineWidth: CGFloat(rows.strokeWidth)))
        .opacity(isEnabled ? 1 : rows.disabledOpacity)
    }
}
