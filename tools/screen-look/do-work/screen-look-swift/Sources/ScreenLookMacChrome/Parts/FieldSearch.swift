import SwiftUI

/// A search field: a magnifier, the text (or a still prompt), and a clear button while there is text.
/// Its numbers are rows (`field.search`, the clear button under `field.search.clear`).
public struct ScreenLookSearchField: View {
    public var prompt: String
    @Binding public var text: String
    /// Shows the prompt or the text as plain words, not an editable field.
    public var isStatic: Bool
    public var height: CGFloat?
    /// Says whether somebody types in it, and puts the cursor there.
    public var isTyping: FocusState<Bool>.Binding?
    public var onSubmit: (() -> Void)?
    /// For a field that only comes when somebody looks for something: its clear button is always there and ends the search.
    public var onClose: (() -> Void)?

    public init(
        prompt: String,
        text: Binding<String>,
        isStatic: Bool = false,
        height: CGFloat? = nil,
        isTyping: FocusState<Bool>.Binding? = nil,
        onSubmit: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.prompt = prompt
        self._text = text
        self.isStatic = isStatic
        self.height = height
        self.isTyping = isTyping
        self.onSubmit = onSubmit
        self.onClose = onClose
    }

    public var body: some View {
        FieldSearchFace(
            prompt: prompt,
            text: $text,
            isStatic: isStatic,
            height: height,
            isTyping: isTyping,
            onSubmit: onSubmit,
            onClose: onClose
        )
    }
}

/// The drawing of the search field.
struct FieldSearchFace: View {
    let prompt: String
    @Binding var text: String
    var isStatic = false
    var height: CGFloat?
    var isTyping: FocusState<Bool>.Binding?
    var onSubmit: (() -> Void)?
    var onClose: (() -> Void)?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @FocusState private var localTyping: Bool

    var body: some View {
        let rows = look.rows(FieldLook.self).search
        let well = look.rows(SurfaceLook.self).well
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        let focused = isTyping?.wrappedValue ?? localTyping
        let fillColour = focused
            ? look.colour(well.focused, scheme: scheme)
            : look.colour(rows.fill, scheme: scheme)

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
                let field = TextField(prompt, text: $text, prompt: Text(verbatim: ""))
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .font(rows.font.font)
                    .foregroundStyle(look.colour(rows.textColour, scheme: scheme))
                    .fieldHint(prompt, isEmpty: text.isEmpty, font: rows.font.font, colour: look.colour(rows.placeholderColour, scheme: scheme))
                    .onSubmit { onSubmit?() }
                if let isTyping { field.focused(isTyping) } else { field.focused($localTyping) }
            }

            if !text.isEmpty || onClose != nil {
                IconButton(
                    name: rows.clear.label,
                    symbol: rows.clear.symbol,
                    variant: .subtle,
                    tint: look.colour(rows.clear.colour, scheme: scheme)
                ) { if let onClose { onClose() } else { text = "" } }
            }
        }
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .frame(height: height ?? CGFloat(rows.height))
        .background(shape.fill(fillColour))
        .overlay {
            if let stroke = rows.stroke {
                shape.strokeBorder(look.colour(stroke, scheme: scheme), lineWidth: CGFloat(rows.strokeWidth))
            } else if focused {
                shape.strokeBorder(look.colour(LookColour(both: "hairline_strong"), scheme: scheme), lineWidth: 0.75)
            }
        }
    }
}
