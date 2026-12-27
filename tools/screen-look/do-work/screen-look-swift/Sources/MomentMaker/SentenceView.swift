import ScreenLookMacChrome
import SwiftUI

/// One word on the screen, plain or of a piece that can be changed.
struct SentencePiece: Identifiable, Equatable {
    var id: Int
    var text: String
    /// The piece that can be changed. Nil for plain words.
    var word: MomentWord?
    /// A space comes before it.
    var gap: Bool
    /// It goes on with the piece of the word before.
    var goesOn = false

    /// Everything is cut at its spaces, so the lines break as in any text. A comma stays with the word before it.
    static func pieces(of sentence: [MomentWord]) -> [SentencePiece] {
        var pieces: [SentencePiece] = []
        var gap = false
        for word in sentence {
            for (index, text) in word.words.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace).enumerated() {
                let isPiece = word.at != nil
                pieces.append(SentencePiece(
                    id: pieces.count, text: String(text), word: isPiece ? word : nil, gap: index > 0 || gap || word.words.first?.isWhitespace == true, goesOn: isPiece && index > 0
                ))
                gap = false
            }
            gap = gap || word.words.last?.isWhitespace == true
        }
        return pieces
    }
}

/// Words on lines, all standing on the same baseline. What has no space before it never starts a line, and a short piece
/// stays together. Each word gets the space behind it when its piece goes on there, so the line under it has no holes.
struct SentenceFlow: Layout {
    var space: CGFloat
    var lineGap: CGFloat

    struct Gap: LayoutValueKey { static let defaultValue = true }
    struct GoesOn: LayoutValueKey { static let defaultValue = false }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let limit = proposal.width ?? .infinity
        let placed = place(subviews, limit: limit)
        return CGSize(width: limit.isFinite ? limit : placed.size.width, height: placed.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = place(subviews, limit: bounds.width)
        for (index, view) in subviews.enumerated() {
            let at = placed.origins[index]
            let after = index + 1
            let isJoined = after < subviews.count && subviews[after][GoesOn.self] && placed.origins[after].x > at.x
            view.place(
                at: CGPoint(x: bounds.minX + at.x, y: bounds.minY + at.y), anchor: .topLeading,
                proposal: ProposedViewSize(width: placed.widths[index] + (isJoined ? space : 0), height: nil)
            )
        }
    }

    private func place(_ views: Subviews, limit: CGFloat) -> (origins: [CGPoint], widths: [CGFloat], size: CGSize) {
        let sizes = views.map { view in
            let size = view.dimensions(in: .unspecified)
            return size.width > limit ? view.dimensions(in: ProposedViewSize(width: limit, height: nil)) : size
        }
        let placed = Self.arrange(
            sizes.map { Word(width: $0.width, height: $0.height, baseline: $0[VerticalAlignment.firstTextBaseline]) },
            gaps: views.map { $0[Gap.self] }, goesOn: views.map { $0[GoesOn.self] }, limit: limit, space: space, lineGap: lineGap
        )
        return (placed.origins, sizes.map(\.width), placed.size)
    }

    struct Word: Equatable {
        var width: CGFloat
        var height: CGFloat
        var baseline: CGFloat
    }

    /// A piece that needs more than this share of a line is broken like any text. A shorter one goes to the next line whole.
    private static let whole = 0.6

    static func arrange(_ words: [Word], gaps: [Bool], goesOn: [Bool] = [], limit: CGFloat, space: CGFloat, lineGap: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        func wide(_ range: Range<Int>) -> CGFloat { range.reduce(0) { $0 + words[$1].width + (gaps[$1] && $1 > range.lowerBound ? space : 0) } }
        /// Where the word or the short piece that starts here ends, with what hangs on it.
        func end(of start: Int) -> Int {
            var piece = start + 1
            while piece < words.count, !gaps[piece] || (goesOn.indices.contains(piece) && goesOn[piece]) { piece += 1 }
            var word = start + 1
            while word < words.count, !gaps[word] { word += 1 }
            // In the middle of a piece: it was too long to stay together.
            let isInside = goesOn.indices.contains(start) && goesOn[start]
            return !isInside && wide(start..<piece) <= limit * whole ? piece : word
        }
        // First which words share a line, then where the line's baseline is.
        var lines: [[(index: Int, x: CGFloat)]] = []
        var filled: CGFloat = 0
        var index = 0
        while index < words.count {
            let after = end(of: index)
            var x = lines.isEmpty ? 0 : filled + (gaps[index] ? space : 0)
            if lines.isEmpty || (x > 0 && x + wide(index..<after) > limit + 0.5) {
                lines.append([])
                x = 0
            }
            for one in index..<after {
                if one > index, gaps[one] { x += space }
                lines[lines.count - 1].append((one, x))
                x += words[one].width
            }
            filled = x
            index = after
        }
        var origins = [CGPoint](repeating: .zero, count: words.count)
        var top: CGFloat = 0
        var widest: CGFloat = 0
        for line in lines {
            let above = line.map { words[$0.index].baseline }.max() ?? 0
            let below = line.map { words[$0.index].height - words[$0.index].baseline }.max() ?? 0
            for one in line {
                origins[one.index] = CGPoint(x: one.x, y: top + above - words[one.index].baseline)
                widest = max(widest, one.x + words[one.index].width)
            }
            top += above + below + lineGap
        }
        return (origins, CGSize(width: widest, height: max(0, top - lineGap)))
    }
}

/// Words that say what the moment does, or what it is called. The pieces with a soft line under them can be changed.
struct SentenceView: View {
    @ObservedObject var card: MomentCardModel
    let words: [MomentWord]

    /// The piece the pointer is on, whichever of its words it touches.
    @State private var hovered: String?
    @Environment(\.macLook) private var look

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).sentence
        SentenceFlow(space: CGFloat(rows.space), lineGap: CGFloat(rows.lineGap)) {
            ForEach(SentencePiece.pieces(of: words)) { piece in
                Group {
                    if let word = piece.word, let at = word.at {
                        ChangeWord(text: piece.text, isOpen: card.open == at, isLit: hovered == at || card.word == at) { card.toggle(at) }
                            .onHover { if $0 { hovered = at } else if hovered == at { hovered = nil } }
                            // Read out once, as one piece.
                            .accessibilityLabel(word.words)
                            .accessibilityHidden(piece.goesOn)
                    } else {
                        PlainWord(text: piece.text)
                    }
                }
                .layoutValue(key: SentenceFlow.Gap.self, value: piece.gap)
                .layoutValue(key: SentenceFlow.GoesOn.self, value: piece.goesOn)
                .id(piece.goesOn ? "\(piece.id)" : piece.word?.at ?? "\(piece.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(words.map(\.words).joined())
    }
}

private struct PlainWord: View {
    let text: String
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).sentence
        Text(text)
            .font(.system(size: CGFloat(rows.size), weight: rows.weight.value))
            .foregroundStyle(look.colour(rows.ink, scheme: scheme))
            // The whole sentence is read as one, and the pieces that can be changed on their own.
            .accessibilityHidden(true)
    }
}

private struct ChangeWord: View {
    let text: String
    let isOpen: Bool
    let isLit: Bool
    let action: () -> Void

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).sentence
        Button(action: action) {
            Text(text)
                .font(.system(size: CGFloat(rows.size), weight: rows.changeWeight.value))
                .foregroundStyle(look.colour(rows.changeInk, scheme: scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(look.colour(isOpen ? rows.line.open : isLit ? rows.line.hover : rows.line.rest, scheme: scheme))
                        .frame(height: CGFloat(rows.line.tall))
                        .offset(y: CGFloat(rows.line.below))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}
