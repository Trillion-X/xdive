import SwiftUI

/// A search field: a magnifier, the text (or a still prompt), and a clear button while there is text.
/// Its numbers are rows (`field.search`, the clear button under `field.search.clear`).
public struct ScreenLookSearchField: View {
    public var prompt: String
    @Binding public var text: String
    /// Shows the prompt or the text as plain words, not an editable field.
    public var isStatic: Bool
    public var height: CGFloat?
    public var onSubmit: (() -> Void)?

    public init(
        prompt: String,
        text: Binding<String>,
        isStatic: Bool = false,
        height: CGFloat? = nil,
        onSubmit: (() -> Void)? = nil
    ) {
        self.prompt = prompt
        self._text = text
        self.isStatic = isStatic
        self.height = height
        self.onSubmit = onSubmit
    }

    public var body: some View {
        FieldSearchFace(
            prompt: prompt,
            text: $text,
            isStatic: isStatic,
            height: height,
            onSubmit: onSubmit
        )
    }
}

/// The drawing of the search field.
struct FieldSearchFace: View {
    let prompt: String
    @Binding var text: String
    var isStatic = false
    var height: CGFloat?
    var onSubmit: (() -> Void)?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(FieldLook.self).search
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)

        HStack(spacing: CGFloat(rows.spacing)) {
            Image(systemName: rows.icon.symbol)
                .font(rows.icon.font)
                .foregroundStyle(look.colour(rows.icon.colour, scheme: scheme))

            if isStatic {
                Text(text.isEmpty ? prompt : text)
                    .font(rows.font.font)
                    .foregroundStyle(look.colour(text.isEmpty ? rows.placeholderColour : rows.textColour, scheme: scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
            } else {
                TextField(prompt, text: $text, prompt: Text(verbatim: ""))
                    .textFieldStyle(.plain)
                    .font(rows.font.font)
                    .foregroundStyle(look.colour(rows.textColour, scheme: scheme))
                    .fieldHint(prompt, isEmpty: text.isEmpty, font: rows.font.font, colour: look.colour(rows.placeholderColour, scheme: scheme))
                    .onSubmit { onSubmit?() }
            }

            if !text.isEmpty {
                IconButton(
                    name: rows.clear.label,
                    symbol: rows.clear.symbol,
                    variant: .subtle,
                    tint: look.colour(rows.clear.colour, scheme: scheme)
                ) { text = "" }
            }
        }
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .frame(height: height ?? CGFloat(rows.height))
        .background(shape.fill(look.colour(rows.fill, scheme: scheme)))
        .overlay {
            if let stroke = rows.stroke {
                shape.strokeBorder(look.colour(stroke, scheme: scheme), lineWidth: CGFloat(rows.strokeWidth))
            }
        }
    }
}
