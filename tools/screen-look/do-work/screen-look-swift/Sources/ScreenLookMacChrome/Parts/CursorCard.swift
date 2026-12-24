import SwiftUI

/// The card that hangs from somebody's pointer. Closed it is only their face. Open it says their name and, in a word or
/// two, what they do now, with `lines` under it. On the left of its pointer it opens to the left, so the face stays.
public struct CursorCard<Face: View>: View {
    public var name: String
    public var word: String?
    public var lines: [String]
    public var open: Bool
    public var onLeft: Bool
    /// Their colour around the card while you talk to them.
    public var chosen: Color?
    @ViewBuilder public var face: Face

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(name: String, word: String? = nil, lines: [String] = [], open: Bool = false, onLeft: Bool = false,
                chosen: Color? = nil, @ViewBuilder face: () -> Face) {
        self.name = name
        self.word = word
        self.lines = lines
        self.open = open
        self.onLeft = onLeft
        self.chosen = chosen
        self.face = face()
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self)
        let card = rows.card
        HStack(alignment: .top, spacing: 0) {
            if open, onLeft { words(rows) }
            face.frame(height: card.height - card.padding * 2)
            if open, !onLeft { words(rows) }
        }
        .padding(card.padding)
        .modifier(CursorCardSurface(chosen: chosen))
        .animation((open ? rows.motion.open : rows.motion.close).animation(reduceMotion: reduceMotion), value: open)
        .animation(rows.motion.word.animation(reduceMotion: reduceMotion), value: [word ?? ""] + lines)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([name] + [word].compactMap { $0 } + lines).joined(separator: ", "))
    }

    private func words(_ rows: CursorLook) -> some View {
        let card = rows.card
        let travel = reduceMotion ? 0 : rows.motion.wordTravel
        return VStack(alignment: .leading, spacing: card.lineGap) {
            HStack(spacing: card.gap) {
                text(name, card.name)
                if let word {
                    text(word, card.word)
                        .layoutPriority(1)
                        .id(word)
                        .transition(.asymmetric(insertion: .offset(y: travel), removal: .offset(y: -travel)).combined(with: .opacity))
                }
            }
            .frame(height: card.height - card.padding * 2)
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: card.lineGap) {
                    ForEach(lines, id: \.self) { text($0, card.line) }
                }
                .padding(.bottom, card.lineBottom - card.padding)
                .transition(.opacity)
            }
        }
        .padding(onLeft ? .trailing : .leading, card.wordsLeading)
        .padding(onLeft ? .leading : .trailing, card.wordsTrailing)
        .transition(.opacity)
    }

    private func text(_ words: String, _ rows: CursorTextRows) -> some View {
        Text(words)
            .font(.system(size: rows.size, weight: .named(rows.weight)))
            .foregroundStyle(look.colour(rows.colour, scheme: scheme))
            .lineLimit(1)
    }
}

/// How many more there are, on the same card.
public struct CursorMore: View {
    public var count: Int

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(count: Int) {
        self.count = count
    }

    public var body: some View {
        let card = look.rows(CursorLook.self).card
        Text("+\(count)")
            .font(.system(size: card.name.size, weight: .named(card.name.weight)).monospacedDigit())
            .foregroundStyle(look.colour(card.name.colour, scheme: scheme))
            .padding(.horizontal, card.padding + card.wordsLeading)
            .frame(height: card.height)
            .modifier(CursorCardSurface())
            .accessibilityLabel("\(count) more")
    }
}

/// The face of the card: one surface, one hairline, a soft shadow.
struct CursorCardSurface: ViewModifier {
    var chosen: Color?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let card = look.rows(CursorLook.self).card
        let shape = RoundedRectangle(cornerRadius: card.cornerRadius, style: .continuous)
        // The words are cut to the card while it opens; its shadows are not.
        content
            .clipShape(shape)
            .background {
                ForEach(card.shadows.indices, id: \.self) { at in
                    let shadow = card.shadows[at]
                    shape.fill(look.colour(card.surface, scheme: scheme))
                        .shadow(color: look.colour(shadow.colour, scheme: scheme), radius: shadow.radius, y: shadow.y)
                }
            }
            .overlay {
                shape.strokeBorder(chosen ?? look.colour(card.border, scheme: scheme), lineWidth: chosen == nil ? card.borderWidth : card.chosenBorderWidth)
            }
    }
}

/// A pointer with its card. The view has no size: it draws around its own place, and that place is the arrow's tip.
public struct CursorWithCard<Face: View>: View {
    public var pointer: CursorPointer
    public var card: CursorCard<Face>
    /// False just before it comes and just after it goes: it grows out of its point and shrinks back into it.
    public var here: Bool
    /// Called with the card's size, so an app knows what can be touched (`CursorLook.card(of:onLeft:)`).
    public var onCardSize: ((CGSize) -> Void)?

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(pointer: CursorPointer, card: CursorCard<Face>, here: Bool = true, onCardSize: ((CGSize) -> Void)? = nil) {
        self.pointer = pointer
        self.card = card
        self.here = here
        self.onCardSize = onCardSize
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self)
        let near = rows.card(of: .zero, onLeft: card.onLeft).origin
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: card.onLeft ? .topTrailing : .topLeading) {
                card
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onCardSize?($0) }
                    .frame(width: rows.card.maxWidth, alignment: card.onLeft ? .trailing : .leading)
                    .fixedSize()
                    .offset(x: near.x, y: near.y)
            }
            .overlay(alignment: .topLeading) {
                pointer.offset(x: -rows.pointer.tip.x, y: -rows.pointer.tip.y)
            }
            .scaleEffect(here || reduceMotion ? 1 : rows.motion.appearScale, anchor: .topLeading)
            .opacity(here ? 1 : 0)
            .animation(rows.motion.appear.animation(reduceMotion: reduceMotion), value: here)
    }
}
