import SwiftUI

/// A mark's ink, as much of it as is drawn (0...1). It stands in the top left corner of its container and draws in the
/// container's own points. The ink is a pen's: round at its ends and corners, a little thinner where it starts and stops,
/// and its width breathes. It reads on any window: first a casing, then the colour, over one soft shadow.
public struct MarkInk: View {
    public var shape: MarkShape
    public var colour: Color
    /// How much is drawn. Under Reduce Motion the whole mark fades in instead.
    public var drawn: Double

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ shape: MarkShape, colour: Color, drawn: Double = 1) {
        self.shape = shape
        self.colour = colour
        self.drawn = drawn
    }

    public var body: some View {
        let rows = look.rows(MarkLook.self)
        let part = drawn.isFinite ? min(max(drawn, 0), 1) : 1
        // The picture is only as large as the mark and its shadow, however large the screen is.
        let air = rows.ink.shadow.radius * 2 + abs(rows.ink.shadow.y)
        let room = shape.bounds.insetBy(dx: -air, dy: -air)
        Canvas { context, _ in
            context.translateBy(x: -room.minX, y: -room.minY)
            if shape.areas.isEmpty {
                drawInk(&context, rows, CGFloat(reduceMotion ? 1 : part))
            } else {
                drawAreas(&context, rows, CGFloat(reduceMotion ? 1 : part))
            }
        }
        .frame(width: room.width, height: room.height)
        .offset(x: room.minX, y: room.minY)
        .opacity(reduceMotion ? part : 1)
        .accessibilityHidden(true)
    }

    // MARK: - Ink

    private func drawInk(_ context: inout GraphicsContext, _ rows: MarkLook, _ part: CGFloat) {
        var left = part * shape.length
        var pieces: [(line: [CGPoint], halves: [CGFloat])] = []
        for stroke in shape.strokes where !stroke.isEmpty {
            // A dot has no length: it is there as soon as the pen comes to it.
            guard left > 0 || part == 1 else { break }
            let full = MarkShape.length(of: stroke)
            let line = left < full ? MarkInk.cut(stroke, to: left) : stroke
            pieces.append((line, MarkInk.halves(line, of: full, rows.ink)))
            left -= full
        }
        let shadow = rows.ink.shadow
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: look.colour(shadow.colour, scheme: scheme), radius: shadow.radius, x: 0, y: shadow.y))
            for piece in pieces {
                layer.fill(MarkInk.ribbon(piece.line, piece.halves, wider: rows.ink.casingWidth), with: .color(look.colour(rows.ink.casing, scheme: scheme)))
            }
            for piece in pieces { layer.fill(MarkInk.ribbon(piece.line, piece.halves, wider: 0), with: .color(colour)) }
        }
    }

    /// Half the pen's width at each point of a stroke. It breathes with the way the pen has gone, so what is drawn never
    /// changes, and it is thinner near both ends of the finished stroke.
    static func halves(_ line: [CGPoint], of full: CGFloat, _ ink: MarkInkRows) -> [CGFloat] {
        let taper = min(CGFloat(ink.taper), full / 3)
        var gone: CGFloat = 0
        return line.indices.map { at in
            if at > 0 { gone += MarkShape.distance(line[at - 1], line[at]) }
            let breath = 1 + CGFloat(ink.pressure) * 0.5 * (sin(gone / 23 + 0.7) + 0.5 * sin(gone / 9 + 2.1))
            let thin = taper > 0 ? MarkShape.smoothstep(0, taper, min(gone, full - gone)) : 1
            return CGFloat(ink.width) / 2 * breath * (CGFloat(ink.thinEnds) + (1 - CGFloat(ink.thinEnds)) * thin)
        }
    }

    /// The outline of a stroke with round ends. Where the line turns sharply it is two pieces, and their round ends make a
    /// round corner. All pieces go round the same way, so where they lie over each other nothing is cut out.
    static func ribbon(_ line: [CGPoint], _ halves: [CGFloat], wider: CGFloat) -> Path {
        var path = Path()
        var from = 0
        for at in line.indices where at == line.count - 1 || (at > 0 && turnsSharply(line[at - 1], line[at], line[at + 1])) {
            var there: [CGPoint] = [], back: [CGPoint] = []
            /// The point beside the line at `index`, on the side that lies `angle` from the way the line goes.
            func beside(_ index: Int, _ angle: CGFloat) -> CGPoint {
                let half = halves[index] + wider
                return CGPoint(x: line[index].x + cos(angle) * half, y: line[index].y + sin(angle) * half)
            }
            for index in from...at {
                let before = line[max(index - 1, from)], after = line[min(index + 1, at)]
                let way = atan2(after.y - before.y, after.x - before.x)
                if index == from { there += (0..<8).map { beside(index, way - .pi / 2 - .pi * CGFloat($0) / 8) } }
                there.append(beside(index, way + .pi / 2))
                back.append(beside(index, way - .pi / 2))
                if index == at { there += (1..<8).map { beside(index, way + .pi / 2 - .pi * CGFloat($0) / 8) } }
            }
            path.addLines(there + back.reversed())
            path.closeSubpath()
            from = at
        }
        return path
    }

    /// True where a line turns by more than about 30 degrees from one point to the next.
    private static func turnsSharply(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        let x = b.x - a.x, y = b.y - a.y, nextX = c.x - b.x, nextY = c.y - b.y
        return x * nextX + y * nextY < 0.866 * hypot(x, y) * hypot(nextX, nextY)
    }

    /// The first `limit` points of a line's length.
    private static func cut(_ line: [CGPoint], to limit: CGFloat) -> [CGPoint] {
        var gone: CGFloat = 0
        for index in line.indices.dropFirst() {
            let step = MarkShape.distance(line[index - 1], line[index])
            if gone + step >= limit { return line[..<index] + [MarkShape.mix(line[index - 1], line[index], step > 0 ? (limit - gone) / step : 0)] }
            gone += step
        }
        return line
    }

    // MARK: - Areas

    /// A highlight's swipes, or a cover: each comes from left to right, one after another.
    private func drawAreas(_ context: inout GraphicsContext, _ rows: MarkLook, _ part: CGFloat) {
        for (index, area) in shape.areas.enumerated() {
            let share = min(max(part * CGFloat(shape.areas.count) - CGFloat(index), 0), 1)
            guard share > 0 else { break }
            let shown = CGRect(x: area.minX, y: area.minY, width: area.width * share, height: area.height)
            guard shape.covers else {
                context.fill(Path(roundedRect: shown, cornerRadius: rows.highlight.cornerRadius, style: .continuous), with: .color(colour.opacity(rows.highlight.opacity)))
                continue
            }
            let cover = rows.cover
            context.fill(Path(roundedRect: shown, cornerRadius: cover.cornerRadius, style: .continuous), with: .color(look.colour(cover.surface, scheme: scheme)))
            // What is hidden says so, where there is room for it.
            if share == 1, area.height > cover.symbolSize * 1.3, area.width > cover.symbolSize * 2 {
                context.draw(Text(Image(systemName: cover.symbol)).font(.system(size: cover.symbolSize, weight: .medium)).foregroundStyle(look.colour(cover.symbolColour, scheme: scheme)),
                             at: CGPoint(x: area.midX, y: area.midY))
            }
        }
    }
}

/// The words that belong to a mark, on the same card as a cursor's, with a line round it in the person's colour.
public struct MarkLabel: View {
    public var text: String
    public var colour: Color

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ text: String, colour: Color) {
        self.text = text
        self.colour = colour
    }

    public var body: some View {
        let card = look.rows(CursorLook.self).card
        let sides = card.padding + card.wordsLeading
        AsWideAsItsWords(most: card.maxWidth - sides * 2) {
            Text(text)
                .font(.system(size: card.name.size, weight: .named(card.word.weight)))
                .foregroundStyle(look.colour(card.name.colour, scheme: scheme))
                .lineLimit(look.rows(MarkLook.self).label.lines)
        }
        .padding(.horizontal, sides)
        .padding(.vertical, card.wordsLeading)
        .frame(minHeight: card.height)
        .modifier(CursorCardSurface(rows: card, chosen: colour))
        .fixedSize()
        .accessibilityLabel(text)
    }
}

/// Words on one line while they fit, and on more lines from there.
private struct AsWideAsItsWords: Layout {
    var most: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let oneLine = subviews[0].sizeThatFits(.unspecified)
        return oneLine.width <= most ? oneLine : subviews[0].sizeThatFits(ProposedViewSize(width: most, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A number in a round badge: step 1, 2, 3.
public struct MarkStep: View {
    public var number: Int
    public var colour: Color

    @Environment(\.self) private var environment

    public init(_ number: Int, colour: Color) {
        self.number = number
        self.colour = colour
    }

    public var body: some View {
        let look = environment.macLook, scheme = environment.colorScheme
        let step = look.rows(MarkLook.self).step
        let on = colour.resolve(in: environment)
        // White does not read on a light colour, such as amber.
        let isLight = 0.2126 * on.linearRed + 0.7152 * on.linearGreen + 0.0722 * on.linearBlue > Float(step.lightAbove)
        Text("\(number)")
            .font(.system(size: step.size * step.text, weight: .bold).monospacedDigit())
            .minimumScaleFactor(0.5)
            .foregroundStyle(look.colour(isLight ? step.onLight : step.onDark, scheme: scheme))
            .frame(width: step.size, height: step.size)
            .background { Circle().fill(colour) }
            .overlay { Circle().strokeBorder(look.colour(step.outline, scheme: scheme), lineWidth: step.outlineWidth) }
            .shadow(color: look.colour(step.shadow.colour, scheme: scheme), radius: step.shadow.radius, y: step.shadow.y)
            .accessibilityLabel("Step \(number)")
    }
}
