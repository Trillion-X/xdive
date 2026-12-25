import SwiftUI

/// A text field: plain, secret or monospaced, with a still mode for pictures. Its numbers are rows (`field.text`).
/// A call passes a font size, height, radius or padding only where it differs from the rows.
public struct ScreenLookTextField: View {
    public var placeholder: String
    @Binding public var text: String
    public var monospaced: Bool
    public var isSecure: Bool
    /// Shows the text as plain words, not an editable field (a picture of the text uses this).
    public var isStill: Bool
    public var fontSize: CGFloat?
    public var height: CGFloat?
    public var cornerRadius: CGFloat?
    public var horizontalPadding: CGFloat?
    public var onSubmit: (() -> Void)?

    @State private var hovered = false

    public init(
        placeholder: String,
        text: Binding<String>,
        monospaced: Bool = false,
        isSecure: Bool = false,
        isStill: Bool = false,
        fontSize: CGFloat? = nil,
        height: CGFloat? = nil,
        cornerRadius: CGFloat? = nil,
        horizontalPadding: CGFloat? = nil,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.monospaced = monospaced
        self.isSecure = isSecure
        self.isStill = isStill
        self.fontSize = fontSize
        self.height = height
        self.cornerRadius = cornerRadius
        self.horizontalPadding = horizontalPadding
        self.onSubmit = onSubmit
    }

    public var body: some View {
        FieldTextFace(
            placeholder: placeholder,
            text: $text,
            hovered: $hovered,
            monospaced: monospaced,
            isSecure: isSecure,
            isStill: isStill,
            fontSize: fontSize,
            height: height,
            cornerRadius: cornerRadius,
            horizontalPadding: horizontalPadding,
            onSubmit: onSubmit
        )
    }
}

/// The drawing of the text field, with hover as an input so a picture can set it.
struct FieldTextFace: View {
    let placeholder: String
    @Binding var text: String
    @Binding var hovered: Bool
    var monospaced = false
    var isSecure = false
    var isStill = false
    var fontSize: CGFloat?
    var height: CGFloat?
    var cornerRadius: CGFloat?
    var horizontalPadding: CGFloat?
    var onSubmit: (() -> Void)?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rows = look.rows(FieldLook.self).text
        let font = fontStyle(rows)
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? CGFloat(rows.cornerRadius), style: .continuous)

        Group {
            if isStill {
                Text(text.isEmpty ? placeholder : text)
                    .font(font.font)
                    .foregroundStyle(look.colour(text.isEmpty ? rows.placeholderColour : rows.textColour, scheme: scheme))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Group {
                    if isSecure {
                        SecureField(placeholder, text: $text, prompt: Text(verbatim: ""))
                    } else {
                        TextField(placeholder, text: $text, prompt: Text(verbatim: ""))
                    }
                }
                .textFieldStyle(.plain)
                .font(font.font)
                .onSubmit { onSubmit?() }
                .fieldHint(placeholder, isEmpty: text.isEmpty, font: font.font, colour: look.colour(rows.placeholderColour, scheme: scheme))
            }
        }
        .foregroundStyle(look.colour(rows.textColour, scheme: scheme))
        .padding(.horizontal, horizontalPadding ?? CGFloat(rows.horizontalPadding))
        .frame(height: height ?? CGFloat(rows.height))
        .background(shape.fill(look.colour(rows.fill.value(hovered: hovered, pressed: false), scheme: scheme)))
        .overlay {
            if let stroke = rows.stroke {
                shape.strokeBorder(look.colour(stroke, scheme: scheme), lineWidth: CGFloat(rows.strokeWidth))
            }
        }
        .animation(look.partAnimation(rows.hoverMotion, reduceMotion: reduceMotion), value: hovered)
        .onHover { hovered = $0 }
    }

    private func fontStyle(_ rows: FieldTextRows) -> FieldFontLook {
        if monospaced { return rows.monospaced }
        var style = rows.font
        if let fontSize { style.size = Double(fontSize) }
        return style
    }
}
