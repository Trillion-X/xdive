import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore
import XdiveClient

/// Everything of one moment that is not light: the ink, the page, the cursors with their cards, and the words. The cursors, cards and
/// ink are the ones a person meets on their screen afterwards.
struct ShowPicture: View {
    let show: Show
    let now: ShowNow
    /// For a picture: motions are held where they are at this moment, and nothing runs by itself.
    var isStill = false
    /// Wired in live playback so clicking the 4th free place responds directly with tactile feedback.
    var onFreePlace: (() -> Void)? = nil

    private var unit: CGFloat { now.stage.unit }

    var body: some View {
        let look = MacLook.current
        let hallFade = 1 - (now.hall?.here ?? 0)
        let holeOpen = now.trio.holeOpen * hallFade
        // Fade ground daylight shaft out cleanly at t >= 55 so the t = 60 waiting ring preserves the exact desktop-visibility calibration,
        // and yield whenever `LightOn` spotlights an off-center subject so there is strictly one light.
        let waitFade = now.time > 54.0 ? max(0, 1 - (now.time - 54.0) / 1.5) : 1.0
        let spotYield = 1 - 0.85 * (now.spotlight.map { $0.share * $0.yieldsDaylight } ?? 0)
        let daylight = now.trio.daylight * hallFade * waitFade * spotYield
        ZStack(alignment: .topLeading) {
            // Painted warm daylight shaft + ground pool pouring down from the torn sky hole.
            ShowSkyHoleView(layer: .daylightGround, stageSize: now.stage.size, holeOpen: holeOpen, daylight: daylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            // In the hall these are on the person's screen there.
            ShowWork(show: show, now: now).opacity(hallFade).allowsHitTesting(false)
            // Torn daylight sky hole at the top edge: drifting painted sky behind, the three cursors emerging from the middle, painted cloud wreath in front.
            ShowSkyHoleView(layer: .skyBehind, stageSize: now.stage.size, holeOpen: holeOpen, daylight: daylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            ShowTrioView(trio: now.trio, stageSize: now.stage.size, unit: unit, isStill: isStill, onFreePlace: onFreePlace)
            ShowSkyHoleView(layer: .edgeInFront, stageSize: now.stage.size, holeOpen: holeOpen, daylight: daylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            if let hall = now.hall { names(hall).allowsHitTesting(false) }
            ForEach(now.seen, id: \.who) { one in
                if let player = show.cast[one.who] { cursor(one, player).allowsHitTesting(false) }
            }
            if let you = now.you { yours(you).allowsHitTesting(false) }
            ForEach(Array(show.words.enumerated()), id: \.offset) { _, words in
                ShowWords(words: words, at: now.time, alive: now.alive, stage: now.stage, y: height(of: words), isCalm: now.trio.isCalm)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: now.stage.size.width, height: now.stage.size.height, alignment: .topLeading)
        .environment(\.macLook, look)
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(onFreePlace != nil)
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
        let face = ShowFace(logo: player.logo, picture: player.picture, isSpeaking: one.speaks != nil)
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
                        ShowFace(logo: player.logo, picture: player.picture, isSpeaking: false).frame(width: size * 1.35, height: size * 1.35)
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

/// The one button, below the words. A click anywhere does the same.
/// Follows "Nothing is stuck on" (`EXPERIENCE.md`): tactile press feel only, never a block rising or glowing under the mouse.
struct ShowButton: View {
    let button: Show.Words
    let now: ShowNow
    let press: () -> Void

    var body: some View {
        let ready = Show.shown(button, at: now.time), stage = now.stage
        if ready > 0 {
            IconButton(name: button.say, title: button.say, variant: .primary, action: press)
                .opacity(ready).offset(y: (1 - ShowEase.out(ready)) * 14 * stage.unit)
                .position(x: stage.size.width / 2, y: (button.y + (stage.isLow ? -0.6 : 0)) * stage.size.height)
        }
    }
}

/// Where to click, for somebody who waits and wonders: the middle of the ring everybody drew around them. It goes with their click.
struct ShowCue: View {
    let cue: Show.Cue
    let now: ShowNow
    /// Less motion: one circle that stands.
    var isCalm = false

    var body: some View {
        let shown = cue.shown(waited: now.waited), unit = now.stage.unit, middle = now.stage.gather
        if let waited = now.waited, shown > 0 {
            ZStack {
                ForEach(Array((isCalm ? [0.5] : cue.circles(waited: waited)).enumerated()), id: \.offset) { _, part in
                    let far = cue.far * unit * (0.16 + 0.84 * ShowEase.out(part))
                    Circle().strokeBorder(.white.opacity((1 - part) * 0.85), lineWidth: 3 * unit).frame(width: far * 2, height: far * 2)
                }
                Text(cue.say).font(ShowType.display(cue.size * unit)).foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 12 * unit)
                    .fixedSize().offset(y: -cue.up * unit)
            }
            .opacity(shown).position(middle)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// A player's face: a friend's picture, or a product's logo.
struct ShowFace: View {
    var logo: String?
    var picture: String?
    var isSpeaking: Bool

    var body: some View {
        GeometryReader { space in
            let side = min(space.size.width, space.size.height)
            if let picture, let split = picture.firstIndex(of: "/") {
                LivingActorAvatar(actorId: String(picture[picture.index(after: split)...]), size: side, speaking: isSpeaking,
                                  styleOverride: AvatarStylePreference(rawValue: String(picture[..<split])))
                    .environment(\.livingAvatarStatic, true)
            } else if let logo {
                ProviderLogoView(provider: logo, size: side)
            }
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
/// Hero brand lines are cut out of the dark so the slowly drifting painted sky shows through real SwiftUI text (`first-start-parts/README.md`).
struct ShowWords: View {
    let words: Show.Words
    let at: Double
    var alive: Double = 0
    let stage: ShowStage
    let y: Double
    var isCalm = false

    var body: some View {
        let gone = at - words.at, left = min(max((words.until - at) / 0.35, 0), 1)
        if gone >= 0, left > 0 {
            let size = words.size * stage.unit, all = words.say.split(separator: " ").map(String.init)
            let isBrand = words.brand == true
            // Cal Sans optical tracking: locked +0.012em for brand display, subtle clean positive air for titles.
            let track = isBrand ? size * 0.012 : size * 0.004
            Group {
                if isBrand {
                    let part = isCalm ? 1.0 : ShowEase.out(min(gone / 0.55, 1))
                    ShowSkyMaskedText(text: words.say, size: size, tracking: track, alive: alive, isCalm: isCalm)
                        .scaleEffect(isCalm ? 1 : 0.92 + 0.08 * ShowEase.back(min(gone / 0.65, 1)))
                        .opacity(part)
                        .offset(y: isCalm ? 0 : (1 - part) * size * 0.22)
                } else {
                    HStack(spacing: size * 0.24) {
                        ForEach(Array(all.enumerated()), id: \.offset) { index, word in
                            let part = ShowEase.out((gone - Double(index) * 0.07) / 0.68)
                            Text(word).font(ShowType.display(size)).tracking(track)
                                .scaleEffect(0.96 + 0.04 * part)
                                .opacity(part).blur(radius: (1 - part) * size * 0.11).offset(y: (1 - part) * size * 0.30)
                        }
                    }
                    .foregroundStyle(Color.white)
                    .shadow(color: .black.opacity(0.58), radius: size * 0.35, y: size * 0.06)
                }
            }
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

/// What is painted for the film.
enum ShowPainting {
    static func named(_ name: String) -> CGImage? {
        Bundle.xdiveApp.url(forResource: name, withExtension: "webp").flatMap(NSImage.init(contentsOf:))?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

// MARK: - The page

/// The page everybody works on: an invitation. Each part of it comes from another hand.
struct ShowPage: View {
    let page: Show.PageNow
    /// Whoever writes on it by hand.
    let ink: Color

    private static let title = "Friday dinner", lines = ["Pasta, the good one", "Lemon cake"]
    static let dinner = ShowPainting.named("show-dinner")
    private func part(_ name: String) -> Double { page.parts[name] ?? 0 }
    private func typed(_ words: String, _ part: Double) -> String { String(words.prefix(Int((min(max(part, 0), 1) * Double(words.count)).rounded(.up)))) }

    var body: some View {
        let u = page.size.width / 236, shape = RoundedRectangle(cornerRadius: 15 * u, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            // The picture's place is empty until somebody brings it.
            RoundedRectangle(cornerRadius: 9 * u, style: .continuous).fill(Color.black.opacity(0.045 * (1 - min(part("picture") * 3, 1)))).frame(height: 124 * u)
            Text(typed(Self.title, part("title"))).font(ShowType.display(28 * u)).foregroundStyle(Color(hex: "#17150F"))
                .frame(height: 36 * u, alignment: .leading).padding(.top, 10 * u)
            ForEach(Array(Self.lines.enumerated()), id: \.offset) { index, line in row(Text(typed(line, part("lines") * 3 - Double(index))), u) }
            time(u)
            Spacer(minLength: 0)
        }
        .padding(10 * u)
        .frame(width: page.size.width, height: page.size.height, alignment: .topLeading)
        .background { dinner(u, shade: Color(hex: "#CFC4EA")).clipShape(shape) }
        // Its own edge and its own shadow, under all that lies on it.
        .background { shape.fill(Color(hex: "#FFFDF8")).overlay { shape.strokeBorder(.white.opacity(0.9), lineWidth: 1) }.shadow(color: .black.opacity(0.42), radius: 26 * u, y: 14 * u) }
        .overlay { dinner(u) }
        .overlay(alignment: .topLeading) { note(u) }
        .rotationEffect(.degrees(page.turn))
        .scaleEffect(max(page.here, 0.001))
    }

    /// A dinner on a torn sheet of paper: five are at it already, in the colours of those who are on this page, and one fork is free.
    /// Whoever brings it puts it down as one does with paper, a little crooked and over the edge. `shade`: only the shadow it throws on
    /// the page, one flat edge as this hand paints it, which comes closer as the sheet comes down.
    @ViewBuilder private func dinner(_ u: CGFloat, shade: Color? = nil) -> some View {
        let here = part("picture"), down = ShowEase.back(here), away = shade == nil ? 0 : u * (1 + 3 * (1 - down))
        if here > 0, let picture = Self.dinner {
            Image(decorative: picture, scale: 1).renderingMode(shade == nil ? .original : .template).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .foregroundStyle(shade ?? .clear).frame(width: 214 * u)
                .rotationEffect(.degrees(-1.2 - 5 * (1 - down))).scaleEffect(0.8 + 0.2 * down).opacity(min(here * 3, 1))
                .position(x: page.size.width / 2 + 2.4 * away, y: 65 * u + 2.8 * away)
        }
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

extension Color {
    /// `#RRGGBB`.
    init(hex: String) {
        let light = ShowNow.light(hex)
        self.init(.sRGB, red: Double(light.x), green: Double(light.y), blue: Double(light.z), opacity: 1)
    }
}
