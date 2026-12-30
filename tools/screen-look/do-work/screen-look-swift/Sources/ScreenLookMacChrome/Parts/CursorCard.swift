import SwiftUI

/// What hangs from somebody's pointer. Closed it is only their face: no card, no edge. Open the card is there and says their
/// name and, in a word or two, what they do now, with `lines` under it and then what they did before. While they say something,
/// that stands there instead of the word. On the left of its pointer it opens to the left, so the face stays.
public struct CursorCard<Face: View>: View {
    public var name: String
    public var word: String?
    public var says: String?
    public var lines: [String]
    public var past: [String]
    public var open: Bool
    /// The name is there while the card is closed, too.
    public var showsName: Bool
    /// Zero: there is no face.
    public var faceWidth: Double
    public var onLeft: Bool
    /// Fixed outer card width when set, so changing words never shift controls.
    public var fixedWidth: CGFloat?
    /// Extra text appended to the accessibility label.
    public var extraAccessibility: String?
    /// Optional trailing controls on the single header line, and detail below it.
    public var trailing: AnyView?
    public var detail: AnyView?
    /// What the face does now.
    public var plays: MotionCall?
    public var light: Color
    @ViewBuilder public var face: Face

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cursorSize) private var size
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(name: String, word: String? = nil, says: String? = nil, lines: [String] = [], past: [String] = [], open: Bool = false,
                showsName: Bool = false, faceWidth: Double, onLeft: Bool = false, fixedWidth: CGFloat? = nil, extraAccessibility: String? = nil,
                trailing: AnyView? = nil, detail: AnyView? = nil, plays: MotionCall? = nil, light: Color = .white,
                @ViewBuilder face: () -> Face) {
        (self.name, self.word, self.says, self.lines, self.past) = (name, says == nil ? word : nil, says, lines, past)
        (self.open, self.showsName, self.faceWidth, self.onLeft) = (open, showsName, faceWidth, onLeft)
        (self.fixedWidth, self.extraAccessibility, self.trailing, self.detail) = (fixedWidth, extraAccessibility, trailing, detail)
        (self.plays, self.light, self.face) = (plays, light, face())
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self).sized(size)
        let card = rows.card, isThere = open || showsName, high = card.height - card.padding * 2
        let now = [word, says, extraAccessibility].compactMap { $0 }
        HStack(alignment: .top, spacing: 0) {
            if isThere, onLeft { words(rows) }
            Color.clear.frame(width: faceWidth, height: high)
            if isThere, !onLeft { words(rows) }
        }
        .padding(card.padding)
        .frame(width: isThere ? fixedWidth : nil, alignment: onLeft ? .trailing : .leading)
        .modifier(CursorCardSurface(rows: card, isThere: isThere))
        // Over the card, not in it: a face that hops is never cut off.
        .overlay(alignment: onLeft ? .topTrailing : .topLeading) {
            if faceWidth > 0 {
                face
                    .frame(height: high)
                    .shadow(color: look.colour(card.faceShadow.colour, scheme: scheme).opacity(isThere ? 0 : 1), radius: card.faceShadow.radius, y: card.faceShadow.y)
                    .plays(plays, light: light)
                    .padding(card.padding)
            }
        }
        .coordinateSpace(name: "cursorCard")
        .animation((open ? rows.motion.open : rows.motion.close).animation(reduceMotion: reduceMotion), value: isThere)
        .animation(rows.motion.word.animation(reduceMotion: reduceMotion), value: [open ? "open" : ""] + now + lines + past)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([name] + now + lines).joined(separator: ", "))
    }

    private func words(_ rows: CursorLook) -> some View {
        let card = rows.card, travel = reduceMotion ? 0 : rows.motion.wordTravel
        return VStack(alignment: .leading, spacing: card.lineGap) {
            HStack(spacing: card.gap) {
                text(name, card.name).fixedSize(horizontal: true, vertical: false)
                if open, let word {
                    let work = text(word, card.word).truncationMode(.tail)
                    Group {
                        if trailing == nil {
                            work
                        } else {
                            // Three letters and a point say nothing: too little room, and the word goes.
                            ViewThatFits(in: .horizontal) {
                                AskForAtMost(width: CGFloat(card.wordMinWidth)) { work }
                                Color.clear.frame(width: 0, height: 1)
                            }
                        }
                    }
                        .layoutPriority(trailing == nil ? 1 : 0)
                        .id(word)
                        .transition(.asymmetric(insertion: .offset(y: travel), removal: .offset(y: -travel)).combined(with: .opacity))
                }
                // The gap takes what the word leaves. Were they equals, each would get half, and the word would be cut beside empty room.
                if let trailing { Spacer(minLength: 4).layoutPriority(-1); trailing.layoutPriority(1) }
            }
            .frame(maxWidth: fixedWidth != nil ? .infinity : nil, alignment: .leading)
            .frame(height: card.height - card.padding * 2)
            if open, let detail { detail.padding(.bottom, card.lineBottom - card.padding).transition(coming(rows.motion)) }
            if open, says != nil || !lines.isEmpty || !past.isEmpty {
                VStack(alignment: .leading, spacing: card.lineGap) {
                    if let says { text(says, card.says, lines: card.saysLines).minimumScaleFactor(min(1, 1 / size)).fixedSize(horizontal: false, vertical: true) }
                    ForEach(lines, id: \.self) { text($0, card.line) }
                    ForEach(past, id: \.self) { text($0, card.past) }
                }
                .padding(.bottom, card.lineBottom - card.padding)
                .transition(coming(rows.motion))
            }
        }
        .padding(onLeft ? .trailing : .leading, card.wordsLeading)
        .padding(onLeft ? .leading : .trailing, card.wordsTrailing)
        .transition(coming(rows.motion))
    }

    private func coming(_ motion: CursorMotionRows) -> AnyTransition {
        .asymmetric(insertion: .opacity.animation(motion.wordsCome.animation(reduceMotion: reduceMotion)),
                    removal: .opacity.animation(motion.wordsGo.animation(reduceMotion: reduceMotion)))
    }

    private func text(_ words: String, _ rows: CursorTextRows, lines: Int = 1) -> some View {
        Text(words)
            .font(.system(size: rows.size, weight: .named(rows.weight)))
            .foregroundStyle(look.colour(rows.colour, scheme: scheme))
            .lineLimit(lines)
    }
}

/// How many more there are. The number stands alone, without a card: it has the arrow's edge, so it reads on any window.
public struct CursorMore: View {
    public var count: Int

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cursorSize) private var size

    public init(count: Int) {
        self.count = count
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self).sized(size), (edge, words) = (rows.pointer, rows.card.more)
        let shape = WordShape("+\(count)", size: words.size, weight: words.weight)
        ZStack {
            shape.stroke(look.colour(edge.outline, scheme: scheme), style: StrokeStyle(lineWidth: edge.outlineWidth * edge.scale * 2, lineCap: .round, lineJoin: .round))
            shape.fill(look.colour(words.colour, scheme: scheme))
        }
        .frame(width: shape.width, height: rows.card.height)
        .shadow(color: look.colour(edge.shadow.colour, scheme: scheme), radius: edge.shadow.radius, y: edge.shadow.y)
        .padding(.horizontal, rows.card.padding)
        .accessibilityElement()
        .accessibilityLabel("\(count) more")
    }
}

/// The outlines of one word, in the middle of its frame, so that it can have an edge around it.
struct WordShape: Shape {
    private let line: CTLine
    private let height: Double
    let width: Double

    init(_ word: String, size: Double, weight: String) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .named(weight))
        line = CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: [.font: font]))
        width = CTLineGetTypographicBounds(line, nil, nil, nil)
        height = font.capHeight
    }

    func path(in rect: CGRect) -> Path {
        let out = CGMutablePath()
        // Letters count up from their line, a screen counts down.
        let place = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.midX - width / 2, ty: rect.midY + height / 2)
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run), all = CFRange(location: 0, length: 0)
            guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
            var letters = [CGGlyph](repeating: 0, count: count), spots = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, all, &letters)
            CTRunGetPositions(run, all, &spots)
            for (letter, spot) in zip(letters, spots) {
                if let path = CTFontCreatePathForGlyph(font as! CTFont, letter, nil) { out.addPath(path, transform: place.translatedBy(x: spot.x, y: spot.y)) }
            }
        }
        return Path(out)
    }
}

/// One line that a cursor leaves behind, and what you can do about it: "Juno is hidden", "Undo".
public struct CursorNote: View {
    public var words: String
    public var action: String?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ words: String, action: String? = nil) {
        self.words = words
        self.action = action
    }

    public var body: some View {
        let card = look.rows(CursorLook.self).card
        HStack(spacing: card.gap * 2) {
            Text(words)
                .font(.system(size: card.word.size, weight: .named(card.word.weight)))
                .foregroundStyle(look.colour(card.word.colour, scheme: scheme))
            if let action {
                Text(action)
                    .font(.system(size: card.name.size, weight: .named(card.name.weight)))
                    .foregroundStyle(look.colour(card.name.colour, scheme: scheme))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, card.padding + card.wordsLeading)
        .frame(height: card.height)
        .modifier(CursorCardSurface(rows: card))
        .fixedSize()
    }
}

/// The face of the card: one surface, one hairline, a soft shadow. Its corners run around the face, so closing it leaves a circle.
struct CursorCardSurface: ViewModifier {
    var rows: CursorCardRows
    var isThere = true
    /// Its edge in a colour, for the words at a mark.
    var chosen: Color?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let card = rows
        // Round as the face is: the smoother corner breaks when it is as big as half the card.
        let shape = RoundedRectangle(cornerRadius: card.cornerRadius, style: .circular)
        // The words are cut to the card while it opens; its shadows are not.
        content
            .clipShape(shape)
            .background {
                ForEach(card.shadows.indices, id: \.self) { at in
                    let shadow = card.shadows[at]
                    shape.fill(look.colour(card.surface, scheme: scheme))
                        .shadow(color: look.colour(shadow.colour, scheme: scheme), radius: shadow.radius, y: shadow.y)
                        .opacity(isThere ? 1 : 0)
                }
            }
            .overlay {
                shape.strokeBorder(chosen ?? look.colour(card.border, scheme: scheme), lineWidth: chosen == nil ? card.borderWidth : card.chosenBorderWidth)
                    .opacity(isThere ? 1 : 0)
            }
    }
}

/// A pointer with its card. The view has no size: it draws around its own place, and that place is the arrow's tip.
public struct CursorWithCard<Face: View>: View {
    /// None: only the face, and it stands where the arrow would point.
    public var pointer: CursorPointer?
    public var card: CursorCard<Face>
    /// How many times as big as its rows say.
    public var size: Double
    /// False just before it comes and just after it goes: it grows out of its point and shrinks back into it.
    public var here: Bool
    /// How far its card stands above its usual place, and sideways to stay on screen.
    public var up: Double
    public var over: Double
    /// Called with the card's size, so an app knows what can be touched (`CursorLook.card(of:onLeft:)`).
    public var onCardSize: ((CGSize) -> Void)?

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(pointer: CursorPointer?, card: CursorCard<Face>, size: Double = 1, here: Bool = true, up: Double = 0, over: Double = 0, onCardSize: ((CGSize) -> Void)? = nil) {
        self.pointer = pointer
        self.card = card
        self.size = size
        self.here = here
        self.up = up
        self.over = over
        self.onCardSize = onCardSize
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self).sized(size)
        let near = rows.card(of: .zero, onLeft: card.onLeft, hasArrow: pointer != nil).origin
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: card.onLeft ? .topTrailing : .topLeading) {
                card
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onCardSize?($0) }
                    .frame(width: card.fixedWidth ?? rows.card.maxWidth, alignment: card.onLeft ? .trailing : .leading)
                    .fixedSize()
                    .offset(x: near.x + over, y: near.y - up)
            }
            .overlay(alignment: .topLeading) {
                pointer.offset(x: -rows.pointer.tip.x, y: -rows.pointer.tip.y)
            }
            .environment(\.cursorSize, size)
            .animation(rows.motion.size.animation(reduceMotion: reduceMotion), value: size)
            .scaleEffect(here || reduceMotion ? 1 : rows.motion.appearScale, anchor: .topLeading)
            .opacity(here ? 1 : 0)
            .animation(rows.motion.appear.animation(reduceMotion: reduceMotion), value: here)
    }
}
