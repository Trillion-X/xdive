import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

/// What the show borrows from its host: the logos and faces of its players.
struct ShowFaces {
    /// A product's logo or a friend's picture, by its key in the cast.
    var image: (String) -> NSImage?
}

/// Everything of one moment that is not light: the ink, the page, the cursors with their cards, and the words. The cursors, cards and
/// ink are the ones a person meets on their screen afterwards.
struct ShowPicture: View {
    let show: Show
    let now: ShowNow
    let faces: ShowFaces
    /// For a picture: motions are held where they are at this moment, and nothing runs by itself.
    var isStill = false

    private var unit: CGFloat { now.stage.unit }

    var body: some View {
        let look = MacLook.current
        ZStack(alignment: .topLeading) {
            // In the hall these are on the person's screen there.
            ShowWork(show: show, now: now).opacity(1 - (now.hall?.here ?? 0))
            if let hall = now.hall { names(hall) }
            ForEach(now.seen, id: \.who) { one in
                if let player = show.cast[one.who] { cursor(one, player) }
            }
            if let you = now.you { yours(you) }
            ForEach(Array(show.words.enumerated()), id: \.offset) { _, words in
                ShowWords(words: words, at: now.time, stage: now.stage, y: height(of: words))
            }
        }
        .frame(width: now.stage.size.width, height: now.stage.size.height, alignment: .topLeading)
        .environment(\.macLook, look)
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
    }

    /// The last line gives way to the person's own pointer.
    private func height(of words: Show.Words) -> Double {
        words == show.words.last && now.stage.isLow ? words.y - 0.6 : words.y
    }

    // MARK: Cursors

    @ViewBuilder private func cursor(_ one: Show.Seen, _ player: Show.Player) -> some View {
        let size = show.size * unit * one.scale, tint = Color(hex: player.colour), look: CursorLook = MacLook.current.rows()
        let calls = show.acts.filter { $0.who == one.who && $0.at <= now.time }
        let lean = min(max(one.speed.dx / unit / 90, -20), 20)
        let pointer = {
            var pointer = CursorPointer(colour: tint, plays: one.act?.does.map { MotionCall($0, much: one.act?.much ?? 1, run: calls.count) }, clicks: isStill ? 0 : calls.filter { $0.ring == true }.count)
            pointer.turn = one.turn + lean
            return pointer
        }()
        let face = ShowFace(image: faces.image(player.logo ?? player.picture ?? ""), isPerson: player.picture != nil, tint: tint, isSpeaking: one.speaks != nil)
        // An arrow that points at something has its face behind it, wherever it stands.
        let points = min(abs(one.turn) / 12, 1), isOpen = one.open > 0.02
        let side = now.hall == nil ? show.side(of: one.who, at: now.time, on: now.stage) { Self.wide(player.name, says: $0.says, look, size: show.size * unit) } : 0
        // On its way to the other side, or behind its arrow, the face is on no card.
        let isLoose = !isOpen && (points > 0 || (side > 0 && side < 1)), wide = look.card.face * size
        CursorWithCard(pointer: pointer, card: CursorCard(name: player.name, says: one.says, open: isOpen, faceWidth: isLoose ? 0 : wide, onLeft: side > 0.5, light: tint) { face.frame(width: wide) }, size: size, here: true)
            .environment(\.motionMoment, isStill ? one.since * 1000 : nil)
            .opacity(one.here)
            .position(one.tip)
        if isLoose {
            let out = (one.turn + 62) * .pi / 180, behind = CGPoint(x: cos(out) * 50 * size, y: sin(out) * 50 * size)
            let at = Show.mix(Show.mix(Self.face(look, size, onLeft: false), Self.face(look, size, onLeft: true), side), behind, points)
            face.frame(width: wide, height: wide).shadow(color: .black.opacity(0.3), radius: 4 * size, y: 1.5 * size)
                .opacity(one.here).position(x: one.tip.x + at.x, y: one.tip.y + at.y)
        }
    }

    /// Where a face hangs, from the tip.
    static func face(_ look: CursorLook, _ size: Double, onLeft: Bool) -> CGPoint {
        let rows = look.sized(size), card = rows.card(of: CGSize(width: rows.card.face + rows.card.padding * 2, height: rows.card.height), onLeft: onLeft)
        return CGPoint(x: card.midX, y: card.midY)
    }

    /// The room a card needs to the right of the tip, with all its words on it.
    static func wide(_ name: String, says: String? = nil, _ look: CursorLook, size: Double) -> CGFloat {
        let rows = look.sized(size).card
        func long(_ words: String, _ text: CursorTextRows) -> CGFloat { (words as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: text.size, weight: text.weight == "regular" ? .regular : .semibold)]).width }
        let words = max(long(name, rows.name), says.map { long($0, rows.says) } ?? 0)
        return rows.x + min(rows.padding * 2 + rows.face + rows.wordsLeading + words + rows.wordsTrailing, rows.maxWidth)
    }

    /// The person's own pointer has their name, on the side where there is room for it.
    private func yours(_ card: Show.Card) -> some View {
        let size = show.size * unit, open = Show.open(since: now.time - card.at, left: card.until - now.time), look: CursorLook = MacLook.current.rows(), at = now.stage.pointer
        let wide = Self.wide(now.name, look, size: size), high = (look.card.y + look.card.height) * size + 16 * size
        let isLeft = at.x + wide + 20 * size > now.stage.size.width, isUp = at.y + high > now.stage.size.height
        return CursorWithCard(pointer: nil, card: CursorCard(name: now.name, open: true, faceWidth: 0, onLeft: isLeft, light: .white) { EmptyView() }, size: size, here: true)
            .scaleEffect(max(open, 0.001), anchor: .topLeading)
            .offset(x: (isLeft ? -4 : 20) * size, y: isUp ? -high : 16 * size)
            .position(at)
    }

    // MARK: The hall

    /// Under each screen stands whose it is, as in the app's own room.
    private func names(_ hall: ShowNow.HallNow) -> some View {
        ForEach(hall.screens, id: \.who) { screen in
            let isYou = screen.who == "you", player = show.cast[screen.who], left = SIMD3(-cos(screen.yaw) * screen.half.width, -screen.half.height - 0.035, sin(screen.yaw) * screen.half.width)
            if let place = hall.seen(screen.at + left, on: now.stage.size) {
                let size = place.one * 0.036
                HStack(spacing: size * 0.45) {
                    if let player {
                        ShowFace(image: faces.image(player.logo ?? player.picture ?? ""), isPerson: player.picture != nil, tint: Color(hex: player.colour), isSpeaking: false).frame(width: size * 1.35, height: size * 1.35)
                    }
                    Text(isYou ? now.name : player?.name ?? "").font(.system(size: size, weight: .semibold)).foregroundStyle(.white)
                }
                .fixedSize()
                .frame(width: 0, height: 0, alignment: .leading)
                .position(place.at)
                .opacity((isYou ? min(max(hall.away * 3 - 0.6, 0), 1) : screen.lit * min(max(hall.away * 3 - 0.6, 0), 1)))
            }
        }
    }
}

/// A player's face: a friend's picture, or a product's logo on paper.
struct ShowFace: View {
    var image: NSImage?
    var isPerson: Bool
    var tint: Color
    var isSpeaking: Bool

    var body: some View {
        GeometryReader { space in
            let side = min(space.size.width, space.size.height)
            ZStack {
                Circle().fill(isPerson ? tint : .white)
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: isPerson ? .fill : .fit)
                        .frame(width: side * (isPerson ? 1 : 0.68), height: side * (isPerson ? 1 : 0.68))
                }
            }
            .frame(width: side, height: side)
            .clipShape(Circle())
            .overlay { Circle().strokeBorder(tint, lineWidth: side * (isSpeaking ? 0.09 : isPerson ? 0.06 : 0)) }
        }
    }
}

/// What everybody made: the page, and the lines they drew.
struct ShowWork: View {
    let show: Show
    let now: ShowNow

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let page = now.page { ShowPage(page: page, ink: colour("jen")).position(page.middle) }
            ForEach(Array(now.ink.enumerated()), id: \.offset) { _, ink in
                ShowInk(ink: ink, colour: colour(ink.who), wide: now.stage.unit * 0.9 * ink.wide, look: MacLook.current.rows())
            }
        }
        .frame(width: now.stage.size.width, height: now.stage.size.height, alignment: .topLeading)
    }

    private func colour(_ who: String) -> Color { Color(hex: show.cast[who]?.colour ?? "#FFFFFF") }
}

/// A line on the screen: the ink of the app, as wide as the stage asks for.
private struct ShowInk: View {
    let ink: Show.InkNow
    let colour: Color
    let wide: CGFloat
    let look: MarkLook

    var body: some View {
        // Drawn small and shown big, so that the pen grows with the stage.
        let shape = MarkShape.points(ink.points.map { CGPoint(x: $0.x / wide, y: $0.y / wide) }, look)
        MarkInk(shape, colour: colour, drawn: ink.drawn).scaleEffect(wide, anchor: .topLeading).opacity(ink.seen)
    }
}

/// One line of the film. Its words rise into place one after another and leave together.
struct ShowWords: View {
    let words: Show.Words
    let at: Double
    let stage: ShowStage
    let y: Double

    var body: some View {
        let gone = at - words.at, left = min(max((words.until - at) / 0.35, 0), 1)
        if gone >= 0, left > 0 {
            let size = words.size * stage.unit, all = words.say.split(separator: " ").map(String.init)
            HStack(spacing: size * 0.24) {
                ForEach(Array(all.enumerated()), id: \.offset) { index, word in
                    let part = ShowEase.out((gone - Double(index) * 0.07) / 0.7)
                    Text(word).font(ShowType.display(size)).tracking(-size * 0.012)
                        .opacity(part).blur(radius: (1 - part) * size * 0.12).offset(y: (1 - part) * size * 0.32)
                }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.55), radius: size * 0.35)
            .fixedSize()
            .opacity(left)
            .position(x: stage.size.width / 2, y: y * stage.size.height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(words.say)
        }
    }
}

enum ShowType {
    /// The brand's display type. Cal Sans comes with the app (Open Font License).
    static func display(_ size: CGFloat) -> Font { .custom("CalSans-Regular", fixedSize: size) }
}

// MARK: - The page

/// The page everybody works on: an invitation. Each part of it comes from another hand.
struct ShowPage: View {
    let page: Show.PageNow
    /// Whoever writes on it by hand.
    let ink: Color

    private static let title = "Friday dinner", lines = ["Pasta, the good one", "Lemon cake"]
    private func part(_ name: String) -> Double { page.parts[name] ?? 0 }
    private func typed(_ words: String, _ part: Double) -> String { String(words.prefix(Int((min(max(part, 0), 1) * Double(words.count)).rounded(.up)))) }

    var body: some View {
        let u = page.size.width / 236, shape = RoundedRectangle(cornerRadius: 15 * u, style: .continuous), picture = part("picture")
        VStack(alignment: .leading, spacing: 0) {
            ShowTable(size: CGSize(width: page.size.width - 20 * u, height: 124 * u)).clipShape(RoundedRectangle(cornerRadius: 9 * u, style: .continuous))
                .opacity(min(picture * 3, 1)).scaleEffect(0.8 + 0.2 * ShowEase.back(picture))
                .background { RoundedRectangle(cornerRadius: 9 * u, style: .continuous).fill(Color.black.opacity(0.045)) }
            Text(typed(Self.title, part("title"))).font(ShowType.display(28 * u)).foregroundStyle(Color(hex: "#17150F"))
                .frame(height: 36 * u, alignment: .leading).padding(.top, 10 * u)
            ForEach(Array(Self.lines.enumerated()), id: \.offset) { index, line in row(Text(typed(line, part("lines") * 3 - Double(index))), u) }
            time(u)
            Spacer(minLength: 0)
        }
        .padding(10 * u)
        .frame(width: page.size.width, height: page.size.height, alignment: .topLeading)
        .background { shape.fill(Color(hex: "#FFFDF8")) }
        .overlay(alignment: .topLeading) { note(u) }
        .overlay { shape.strokeBorder(.white.opacity(0.9), lineWidth: 1) }
        .shadow(color: .black.opacity(0.42), radius: 26 * u, y: 14 * u)
        .rotationEffect(.degrees(page.turn))
        .scaleEffect(max(page.here, 0.001))
    }

    private func row(_ text: some View, _ u: CGFloat) -> some View {
        text.font(.system(size: 15.5 * u, weight: .medium)).foregroundStyle(Color(hex: "#17150F").opacity(0.74)).frame(height: 25 * u, alignment: .leading)
    }

    /// The last line. Its seven becomes an eight.
    private func time(_ u: CGFloat) -> some View {
        let there = part("lines") * 3 - 2, eight = part("eight")
        return row(HStack(spacing: 0) {
            ZStack {
                Text("7").opacity(there > 0 ? 1 - min(eight * 2, 1) : 0).offset(y: -9 * u * eight)
                Text("8").foregroundStyle(Color(hex: "#17150F")).opacity(eight).scaleEffect(1 + 0.5 * sin(eight * .pi)).offset(y: 9 * u * (1 - ShowEase.back(eight)))
            }
            Text(String(typed("7 pm, my place", there).dropFirst()))
        }, u)
    }

    /// A friend has a better time, in their own hand.
    @ViewBuilder private func note(_ u: CGFloat) -> some View {
        let written = part("note")
        if written > 0 {
            Text("make it 8?").font(.custom("Noteworthy-Bold", fixedSize: 21 * u)).foregroundStyle(ink).fixedSize().padding(.vertical, 4 * u)
                .mask(alignment: .leading) { GeometryReader { space in Rectangle().frame(width: space.size.width * written) } }
                .rotationEffect(.degrees(-4)).offset(x: 119 * u, y: 221 * u)
        }
    }
}

/// A table set for everybody, seen from above.
struct ShowTable: View {
    let size: CGSize

    private static let food = [("#F6C453", "#D9861F"), ("#F0633F", "#B8321F"), ("#8FBF5A", "#4C7F2C"), ("#F6C453", "#D9861F"), ("#F28DA0", "#C24A66")]

    var body: some View {
        Canvas { context, _ in paint(&context) }.frame(width: size.width, height: size.height)
    }

    private func paint(_ context: inout GraphicsContext) {
        let h: CGFloat = size.height, r: CGFloat = h * 0.62, middle = CGPoint(x: size.width * 0.5, y: h * 0.56)
        let far = CGPoint(x: size.width, y: h)
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(Self.shades("#F3B27A", "#D9643F", "#8C2F39"), startPoint: .zero, endPoint: far))
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(0.35), radius: h * 0.09, y: h * 0.05))
            layer.fill(Self.oval(middle, r * 1.62, r * 0.92), with: .linearGradient(Self.shades("#FFF3DF", "#F1D6AE"), startPoint: .zero, endPoint: far))
        }
        for (index, food) in Self.food.enumerated() {
            let turn: Double = Double(index) / 5 * 2 * Double.pi - Double.pi / 2
            let at = CGPoint(x: middle.x + CGFloat(cos(turn)) * r * 1.08, y: middle.y + CGFloat(sin(turn)) * r * 0.55)
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: .black.opacity(0.22), radius: h * 0.03, y: h * 0.018))
                layer.fill(Self.oval(at, h * 0.155, h * 0.135), with: .color(.white))
            }
            ball(&context, at, h * 0.082, food.0, food.1)
        }
        // The candle in the middle lights it.
        let glow = Gradient(colors: [Color(hex: "#FFF6C9").opacity(0.95), Color(hex: "#FFD66B").opacity(0)])
        context.fill(Self.oval(middle, h * 0.4, h * 0.4), with: .radialGradient(glow, center: middle, startRadius: 0, endRadius: h * 0.34))
        ball(&context, middle, h * 0.05, "#FFFFFF", "#FFE9A6")
    }

    private func ball(_ context: inout GraphicsContext, _ at: CGPoint, _ r: CGFloat, _ from: String, _ to: String) {
        let lit = CGPoint(x: at.x - r * 0.35, y: at.y - r * 0.4)
        context.fill(Self.oval(at, r, r), with: .radialGradient(Self.shades(from, to), center: lit, startRadius: 0, endRadius: r * 1.5))
    }

    private static func oval(_ at: CGPoint, _ x: CGFloat, _ y: CGFloat) -> Path { Path(ellipseIn: CGRect(x: at.x - x, y: at.y - y, width: x * 2, height: y * 2)) }
    private static func shades(_ all: String...) -> Gradient { Gradient(colors: all.map { Color(hex: $0) }) }
}

extension Color {
    /// `#RRGGBB`.
    init(hex: String) {
        let light = ShowNow.light(hex)
        self.init(.sRGB, red: Double(light.x), green: Double(light.y), blue: Double(light.z), opacity: 1)
    }
}
