import SwiftUI

/// What a pointer says and asks for, one thing at a time: a heading, a sentence or two, something to show with it, one button, and
/// a quiet way out. It hangs where the card of a cursor hangs (`CursorLook.card(of:onLeft:)`) and looks like it. Row path: `cursor.ask`.
public struct CursorAsk<Shows: View>: View {
    public var title: String
    public var text: String?
    /// Under what it shows: what the button does that nobody would guess.
    public var note: String?
    /// The words on the button. Nil: what it asks for happens somewhere else.
    public var press: String?
    public var later: String?
    public var isBusy: Bool
    public var onPress: () -> Void
    public var onLater: () -> Void
    @ViewBuilder public var shows: Shows

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(title: String, text: String? = nil, note: String? = nil, press: String? = nil, later: String? = nil, isBusy: Bool = false,
                onPress: @escaping () -> Void = {}, onLater: @escaping () -> Void = {}, @ViewBuilder shows: () -> Shows) {
        (self.title, self.text, self.note, self.press, self.later, self.isBusy) = (title, text, note, press, later, isBusy)
        (self.onPress, self.onLater) = (onPress, onLater)
        self.shows = shows()
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self), ask = rows.ask
        var card = rows.card
        card.cornerRadius = ask.cornerRadius
        return VStack(alignment: .leading, spacing: ask.gap) {
            words(title, ask.title).accessibilityAddTraits(.isHeader)
            if let text { words(text, ask.text) }
            shows.padding(.top, ask.above)
            if let note { words(note, ask.note) }
            if press != nil || later != nil {
                HStack(spacing: ask.gap) {
                    if let press { IconButton(name: press, title: press, variant: .primary, isBusy: isBusy, action: onPress).keyboardShortcut(.defaultAction) }
                    if let later { IconButton(name: later, title: later, variant: .subtle, action: onLater) }
                }
                .padding(.top, ask.above)
            }
        }
        .padding(ask.padding)
        .frame(width: ask.width, alignment: .leading)
        .modifier(CursorCardSurface(rows: card))
        .accessibilityElement(children: .contain)
    }

    private func words(_ words: String, _ rows: CursorTextRows) -> some View {
        Text(words)
            .font(.system(size: rows.size, weight: .named(rows.weight)))
            .foregroundStyle(look.colour(rows.colour, scheme: scheme))
            .fixedSize(horizontal: false, vertical: true)
    }
}

public extension CursorAsk where Shows == EmptyView {
    init(title: String, text: String? = nil, note: String? = nil, press: String? = nil, later: String? = nil, isBusy: Bool = false,
         onPress: @escaping () -> Void = {}, onLater: @escaping () -> Void = {}) {
        self.init(title: title, text: text, note: note, press: press, later: later, isBusy: isBusy, onPress: onPress, onLater: onLater) {}
    }
}

public struct CursorAskRows: Codable, Sendable, Equatable {
    public var width: Double
    public var padding: Double
    /// Between two lines and two buttons, and the bit more above what it shows and above the buttons.
    public var gap: Double
    public var above: Double
    public var cornerRadius: Double
    public var title: CursorTextRows
    public var text: CursorTextRows
    public var note: CursorTextRows
}
