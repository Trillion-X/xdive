import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// What an AI may do once it has hands: it writes an answer to a friend and sends it, again and again. When they allow it, it writes the
/// rest at once and sends it, and the friend is glad.
struct StepsHands: View {
    let unit: CGFloat
    let look: FirstMinuteLook.Chat
    /// Whose hand it is.
    let hand: StepsHand
    let isAllowed: Bool
    /// For a picture, and with Reduce Motion: this one moment of it.
    let still: Double?

    /// Since when it is allowed.
    @ViewState private var since: Double?

    private static let round = 5.4, sends = 3.1, answers = 3.8, sent = 4.4
    /// How long it takes at most to send it, once it is allowed, and how long until the friend has answered.
    static let quick = 0.5, glad = quick + answers - sends

    /// Which moment of its round is seen. `since`: when they allowed it.
    static func moment(at time: Double, since: Double?) -> Double {
        guard let since else { return time.truncatingRemainder(dividingBy: round) }
        let from = since.truncatingRemainder(dividingBy: round), passed = max(time - since, 0), next = from < sent ? 0 : round
        let goes = next == 0 && from >= sends ? from : next + sends, now = passed < quick ? Show.mix(from, goes, passed / quick) : goes + passed - quick
        return min(now, next + sent).truncatingRemainder(dividingBy: round)
    }
    /// The answer is written, and on its way since it was allowed.
    static func still(_ allowed: Double?) -> Double { allowed.map { moment(at: 3 + $0, since: 3) } ?? 3 }
    private static let stops: [(at: Double, x: Double, y: Double)] = [(0, 306, 70), (0.75, -118, 112), (2.35, -118, 112), (2.95, 199, 109), (4.5, 199, 109), (5.4, 306, 70)]

    var body: some View {
        TimelineView(.animation(paused: still != nil)) { clock in
            let now = still ?? Self.moment(at: clock.date.timeIntervalSinceReferenceDate, since: since)
            ZStack {
                window(now)
                hand.cursor(size: 1.7 * Double(unit), clicks: now > 3.05 ? 2 : now > 0.85 ? 1 : 0).offset(x: spot(now).x * unit, y: spot(now).y * unit)
            }
        }
        .onChange(of: isAllowed) { since = isAllowed ? Date.timeIntervalSinceReferenceDate : nil }
        .accessibilityHidden(true)
    }

    private func spot(_ now: Double) -> CGPoint {
        let next = Self.stops.firstIndex { $0.at > now } ?? Self.stops.count - 1, (from, to) = (Self.stops[max(next - 1, 0)], Self.stops[next])
        let part = ShowEase.swing((now - from.at) / max(to.at - from.at, 0.01))
        return Show.mix(CGPoint(x: from.x, y: from.y), CGPoint(x: to.x, y: to.y), part)
    }

    private func window(_ now: Double) -> some View {
        let words = look.answer, isWriting = now < Self.sends, count = Int(max(now - 0.95, 0) / 1.3 * Double(words.count)), typed = isWriting ? String(words.prefix(count)) : ""
        let left = 1 - min(max((now - 4.9) / 0.4, 0), 1), press = max(0, 1 - abs(now - Self.sends) / 0.14)
        let mine = ShowEase.back((now - Self.sends) / 0.4) * left, theirs = ShowEase.back((now - Self.answers) / 0.4) * left
        let shape = RoundedRectangle(cornerRadius: 26 * unit, style: .continuous), grey = Color.white.opacity(0.13), blue = Color(hex: "#0A84FF")
        return VStack(spacing: 0) {
            HStack(spacing: 11 * unit) {
                ShowFace(image: ShowFaces.shipped.image(look.picture), isPerson: true, tint: Color(hex: look.colour), isSpeaking: false).frame(width: 42 * unit, height: 42 * unit)
                Text(look.friend).font(.system(size: 19 * unit, weight: .semibold)).foregroundStyle(.white)
                Spacer()
            }
            .frame(height: 44 * unit)
            // What comes last stands at the bottom, and pushes the rest up.
            VStack(spacing: 0) {
                row(look.asks, grey, .leading, 1)
                row(words, blue, .trailing, mine)
                row(look.glad, grey, .leading, theirs)
            }
            .frame(height: 156 * unit, alignment: .bottom)
            HStack(spacing: 10 * unit) {
                Text(typed.isEmpty ? "Message" : typed).font(.system(size: 18 * unit)).foregroundStyle(.white.opacity(typed.isEmpty ? 0.35 : 0.95))
                    .padding(.horizontal, 18 * unit).frame(maxWidth: .infinity, alignment: .leading).frame(height: 44 * unit)
                    .background { Capsule().fill(Color.white.opacity(0.08)).overlay { Capsule().strokeBorder(Color.white.opacity(0.14)) } }
                Image(systemName: "arrow.up").font(.system(size: 18 * unit, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 44 * unit, height: 44 * unit).background { Circle().fill(blue) }.scaleEffect(1 - 0.14 * press)
            }
        }
        .padding(20 * unit)
        .frame(width: 480 * unit)
        .background { shape.fill(Color(white: 0.105)).overlay { shape.strokeBorder(Color.white.opacity(0.12)) }.shadow(color: .black.opacity(0.5), radius: 30 * unit, y: 14 * unit) }
    }

    /// `there`: how much of it has come in. A little past 1 and back as it lands.
    private func row(_ words: String, _ colour: Color, _ side: HorizontalAlignment, _ there: Double) -> some View {
        let isLeading = side == .leading
        return Text(words).font(.system(size: 18 * unit)).foregroundStyle(.white).padding(.horizontal, 16 * unit).frame(height: 40 * unit)
            .background { RoundedRectangle(cornerRadius: 20 * unit, style: .continuous).fill(colour) }
            .scaleEffect(max(there, 0.01), anchor: isLeading ? .bottomLeading : .bottomTrailing)
            .frame(maxWidth: .infinity, alignment: isLeading ? .leading : .trailing)
            .frame(height: 50 * unit * min(max(there, 0), 1), alignment: .top)
            .opacity(there > 0 ? 1 : 0)
    }
}

/// The cursor of an AI that shows something on the stage: in its colour, and with the sign of its app.
struct StepsHand {
    var app: AIApp?
    var tint: Color

    @MainActor func cursor(size: Double, clicks: Int = 0, plays: MotionCall? = nil) -> some View {
        let face = app == nil ? 0 : (MacLook.current.rows() as CursorLook).card.face * size
        return CursorWithCard(pointer: CursorPointer(colour: tint, plays: plays, clicks: clicks), card: CursorCard(name: "", faceWidth: face) {
            if let app { AppSign(app: app, side: face) }
        }, size: size)
    }
}

/// No AI is on this Mac yet: your own cursor, and beside it the place of the first one, an outline that breathes until somebody is there.
struct StepsAlone: View {
    let name: String
    let unit: CGFloat
    let tint: Color
    let isStill: Bool

    var body: some View {
        let look: CursorLook = MacLook.current.rows(), size = 2.4 * Double(unit), you = name.isEmpty ? "You" : name
        let mine = Double(ShowPicture.wide(you, look, size: size)) - look.card.face * size, free = (look.card.x + 84) * size, apart = 26 * size
        TimelineView(.animation(paused: isStill)) { clock in
            let breath = isStill ? 0.5 : 0.5 - 0.5 * cos(clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2 * 2 * .pi)
            ZStack(alignment: .topLeading) {
                Color.clear
                CursorWithCard(pointer: CursorPointer(colour: tint), card: CursorCard(name: you, open: true, faceWidth: 0) { EmptyView() }, size: size).position(x: 0, y: 0)
                place(look.sized(size), size).foregroundStyle(.white.opacity(0.34 + 0.5 * breath)).scaleEffect(1 + 0.03 * breath, anchor: .topLeading).offset(x: mine + apart)
            }
            .frame(width: mine + apart + free, height: (look.card.y + look.card.height) * size)
        }
        .accessibilityHidden(true)
    }

    /// An arrow, a card and the round place of a face on it, in dashes.
    private func place(_ look: CursorLook, _ size: Double) -> some View {
        let (card, pointer) = (look.card, look.pointer), line = StrokeStyle(lineWidth: 1.5 * size, lineCap: .round, lineJoin: .round, dash: [3 * size, 3.6 * size])
        return ZStack(alignment: .topLeading) {
            PointerShape().stroke(style: line).frame(width: pointer.size.width, height: pointer.size.height).offset(x: -pointer.tip.x, y: -pointer.tip.y)
            RoundedRectangle(cornerRadius: card.cornerRadius, style: .circular).strokeBorder(style: line).frame(width: 84 * size, height: card.height).offset(x: card.x, y: card.y)
            Circle().strokeBorder(style: line).frame(width: card.face, height: card.face).offset(x: card.x + card.padding, y: card.y + (card.height - card.face) / 2)
        }
    }
}

/// An AI looks at one window after another, and the light goes with it (`StepsPlaces.looks`). When they allow it, it hops.
struct StepsEyes: View {
    let places: StepsPlaces
    let hand: StepsHand
    let isAllowed, isStill: Bool

    var body: some View {
        TimelineView(.animation(paused: isStill)) { clock in
            let now = places.looks(at: isStill ? StepsPlaces.still : clock.date.timeIntervalSinceReferenceDate), size = 1.9 * places.stage.unit
            hand.cursor(size: size, plays: isAllowed ? MotionCall("hop") : nil)
                .position(x: now.at.x - 10 * size, y: now.at.y - 8 * size)
        }
        .frame(width: places.stage.size.width, height: places.stage.size.height)
        .position(x: places.stage.size.width / 2 - (places.middle.x - places.stage.size.width / 2), y: places.stage.size.height / 2)
        .accessibilityHidden(true)
    }
}

/// The voices to choose from. Each one is a wave with a way of its own: a high voice trembles quickly, a deep one rolls. Until one
/// speaks they stir one after another, as if each wanted to be the one.
struct StepsVoices: View {
    /// How loud one of them is now. What it says is heard, not measured, so its wave goes as somebody talks.
    private func loud(_ at: Int, _ voice: FirstMinuteLook.Voice, _ time: Double) -> Double {
        if guide.speaks == voice.id {
            let talk = sin(time * 5.1 * voice.pace) * sin(time * 2.3 * voice.pace + 1)
            return 0.5 + 0.42 * abs(talk)
        }
        if guide.speaks != nil { return 0.1 }  // whoever speaks is listened to
        let each = 0.36, round = Double(guide.look.voices.count) * each + 2.4, since = time.truncatingRemainder(dividingBy: round) - Double(at) * each
        let stirs = since > 0 && since < 1 ? sin(since * .pi) : 0
        return 0.2 + (guide.voice == voice.id ? 0.14 : 0) + 0.5 * stirs
    }
    /// Strongest in the middle. The deeper it is, the wider it rolls.
    private static func bands(_ loud: Double, _ pace: Double) -> [Double] {
        (0..<12).map { (band: Int) -> Double in
            let out: Double = abs(Double(band) - 5.5) / 6.5
            return loud * max(1 - out * (0.2 + 0.4 * pace), 0.1)
        }
    }

    @ObservedObject var guide: FirstMinuteGuide
    let unit: CGFloat
    let tint: Color
    let isStill: Bool

    var body: some View {
        HStack(spacing: 26 * unit) {
            ForEach(Array(guide.look.voices.enumerated()), id: \.element.id) { at, voice in
                let isChosen = guide.voice == voice.id, speaks = guide.speaks == voice.id, side = 138 * unit
                Button { guide.hear(voice: voice.id) } label: {
                    VStack(spacing: 14 * unit) {
                        TimelineView(.animation(paused: isStill)) { clock in
                            let time = isStill ? 1.3 : clock.date.timeIntervalSinceReferenceDate, own = time.truncatingRemainder(dividingBy: 3600) * voice.pace + Double(at) * 0.83
                            CenterWaveView(signal: Self.bands(loud(at, voice, time), voice.pace), active: true, compact: true, time: own, preSmoothed: isStill) { EmptyView() }
                        }
                        .frame(width: side * 0.8, height: side * 0.5)
                        .frame(width: side, height: side)
                        .background { Circle().fill(Color(white: speaks ? 0.17 : 0.1)) }
                        .overlay { Circle().strokeBorder(isChosen ? tint : Color.white.opacity(0.14), lineWidth: isChosen ? 4 * unit : 1) }
                        Text(voice.name).font(.system(size: 18 * unit, weight: isChosen ? .semibold : .medium)).foregroundStyle(.white.opacity(isChosen ? 1 : 0.74))
                    }
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

/// Your own cursor, and you write your name on its card. `isDone`: it is written, and that is you.
struct StepsName: View {
    @Binding var name: String
    let unit: CGFloat
    let tint: Color
    let isStill, isDone: Bool

    @FocusState private var isTyping: Bool

    var body: some View {
        let look: CursorLook = MacLook.current.rows(), size = 3 * unit, card = look.sized(size).card
        let shape = RoundedRectangle(cornerRadius: card.cornerRadius, style: .circular)
        ZStack(alignment: .topLeading) {
            CursorPointer(colour: tint).scaleEffect(size, anchor: .topLeading).frame(width: 30 * size, height: 30 * size, alignment: .topLeading)
            Group {
                if isStill || isDone {
                    HStack(spacing: 2 * unit) {
                        Text(name.isEmpty ? "You" : name)
                        // Where they would write on.
                        if !isDone { Capsule().fill(tint).frame(width: 3 * unit, height: 15 * size) }
                    }
                    .frame(minWidth: 70 * unit)
                } else {
                    TextField("", text: $name, prompt: Text("Your name").foregroundStyle(.white.opacity(0.35))).textFieldStyle(.plain).focused($isTyping).fixedSize().frame(minWidth: 70 * unit)
                }
            }
            .font(.system(size: look.card.name.size * size, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 16 * size)
            .frame(height: card.height)
            .background { shape.fill(MacLook.current.colour(card.surface, scheme: .dark)).overlay { shape.strokeBorder(Color.white.opacity(isTyping ? 0.34 : 0.16)) }.shadow(color: .black.opacity(0.45), radius: 8 * size, y: 3 * size) }
            .offset(x: look.card.x * size, y: look.card.y * size)
        }
        .fixedSize()
        .onAppear { isTyping = true }
    }
}

/// The first words to an AI: your own cursor has come to it, and you write on its card. What you wrote flies over to it.
struct StepsTalk: View {
    @ObservedObject var guide: FirstMinuteGuide
    let places: StepsPlaces
    let tint: Color
    let isStill: Bool

    @FocusState private var isTyping: Bool
    /// How long what you wrote is.
    @ViewState private var wide: CGFloat = 0

    /// As big as the cursor of the AI.
    static let size = 2.4
    private var size: Double { Self.size * places.stage.unit }
    /// Their answer is on its way, and there is nothing to write yet.
    private var waits: Bool { guide.card?.id == "hi-done" || guide.flies != nil }

    var body: some View {
        let look: CursorLook = MacLook.current.rows(), tip = places.talk, card = CGPoint(x: tip.x + look.card.x * size, y: tip.y + look.card.y * size)
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            CursorWithCard(pointer: CursorPointer(colour: tint), card: CursorCard(name: "", faceWidth: 0) { EmptyView() }, size: size).position(tip)
            if !waits {
                field(look).fixedSize().offset(x: card.x, y: card.y).transition(.scale(scale: 0.6, anchor: .init(x: card.x / places.stage.size.width, y: card.y / places.stage.size.height)).combined(with: .opacity))
            }
            if let words = guide.flies, let face = guide.face(size: guide.look.lights["hi"]?.ai?.size ?? 1) {
                StepsFlight(words: words, size: size, from: CGPoint(x: card.x + 40 * size, y: card.y + look.card.height * size / 2), to: face, seconds: guide.look.seconds.flies)
            }
        }
        .frame(width: places.stage.size.width, height: places.stage.size.height)
        .animation(isStill ? nil : .spring(response: 0.34, dampingFraction: 0.78), value: waits)
        .onAppear { isTyping = true }
        .onChange(of: waits) { if !waits { isTyping = true } }
    }

    private func field(_ look: CursorLook) -> some View {
        let card = look.sized(size).card, shape = RoundedRectangle(cornerRadius: card.cornerRadius, style: .circular), font = Font.system(size: look.card.says.size * size)
        let hint = guide.card?.id == "hi-answered" ? guide.look.talk.back : guide.look.talk.first, isEmpty = guide.draft.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(spacing: 6 * size) {
            Group {
                if isStill {
                    HStack(spacing: 1.5 * size) {
                        Capsule().fill(tint).frame(width: 1.2 * size, height: 16 * size)
                        Text(hint).foregroundStyle(.white.opacity(0.4))
                    }
                } else {
                    TextField("", text: $guide.draft, prompt: Text(hint).foregroundStyle(.white.opacity(0.4))).textFieldStyle(.plain).tint(tint).focused($isTyping).onSubmit { guide.write() }
                }
            }
            .frame(width: min(max(wide + 5 * size, 112 * size), 262 * size), alignment: .leading)
            .background { Text(guide.draft).lineLimit(1).fixedSize().hidden().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { wide = $0 } }
            Button { guide.write() } label: {
                Image(systemName: "arrow.up").font(.system(size: 11 * size, weight: .bold)).foregroundStyle(.white).frame(width: 22 * size, height: 22 * size).background { Circle().fill(tint) }
            }
            .buttonStyle(TactilePressStyle(isIcon: true))
            .opacity(isEmpty ? 0.25 : 1).disabled(isEmpty)
            .accessibilityLabel("Send")
        }
        .font(font).foregroundStyle(.white)
        .padding(.leading, 13 * size).padding(.trailing, 4 * size)
        .frame(height: card.height)
        .background { shape.fill(MacLook.current.colour(card.surface, scheme: .dark)).overlay { shape.strokeBorder(Color.white.opacity(0.3)) }.shadow(color: .black.opacity(0.45), radius: 8 * size, y: 3 * size) }
    }
}

/// What you wrote, on its way: it leaves your card in a bow, gets smaller, and is gone in their face.
private struct StepsFlight: View {
    let words: String
    let size: Double
    let from, to: CGPoint
    let seconds: Double

    @ViewState private var isThere = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(words).lineLimit(1).truncationMode(.tail).font(.system(size: 13 * size)).foregroundStyle(.white).frame(maxWidth: 260 * size).fixedSize()
            .shadow(color: .black.opacity(0.5), radius: 4 * size)
            .modifier(Flies(way: Flight.plan(from: from, to: to, at: 0), part: reduceMotion || isThere ? 1 : 0))
            .onAppear { withAnimation(.linear(duration: seconds)) { isThere = true } }
            .accessibilityHidden(true)
    }

    private struct Flies: ViewModifier, Animatable {
        let way: Flight
        var part: Double
        var animatableData: Double { get { part } set { part = newValue } }

        func body(content: Content) -> some View {
            let at = way.pose(at: part * way.duration), left = 1 - Flight.easeInOutCubic(part)
            content.scaleEffect(0.12 + 0.88 * left).opacity(min((1 - part) * 6, 1)).position(at.point)
        }
    }
}

/// How an AI is called by hand: the line goes into a chat with it, and it comes over. Again and again, until somebody has done it.
struct StepsPaste: View {
    let unit: CGFloat
    let hand: StepsHand
    let line: String
    /// For a picture, and with Reduce Motion: this one moment of it.
    let still: Double?

    static let round = 5.6, pasted = 1.5
    private static let holds = 0.9, sends = 2.4, comes = 2.9, goes = 5.1

    var body: some View {
        TimelineView(.animation(paused: still != nil)) { clock in
            let now = still ?? clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.round), left = 1 - min(max((now - Self.goes) / 0.4, 0), 1)
            let out = ShowEase.back((now - Self.comes) / 0.6) * left, look: CursorLook = MacLook.current.rows(), size = 1.9 * unit
            ZStack {
                VStack(spacing: 22 * unit) {
                    window(now, left)
                    HStack(spacing: 10 * unit) {
                        Keycap(text: "⌘", lit: now > Self.holds && now < Self.pasted + 0.3, raised: true, size: 1.6 * unit)
                        Keycap(text: "V", lit: now > Self.pasted - 0.12 && now < Self.pasted + 0.14, raised: true, size: 1.6 * unit)
                    }
                    .environment(\.colorScheme, .dark)
                }
                // Out of the sign of its app, and over the edge of its window.
                hand.cursor(size: size, plays: out > 0.9 ? MotionCall("hop") : nil)
                    .scaleEffect(0.25 + 0.75 * min(max(out, 0), 1), anchor: .topLeading)
                    .offset(x: Show.mix(-240 + 41, 236, out) * unit - look.card.x * size * 0.5, y: Show.mix(-112, -150, out) * unit)
                    .opacity(min(max(out, 0) * 8, 1))
            }
        }
        .accessibilityHidden(true)
    }

    private func window(_ now: Double, _ left: Double) -> some View {
        let isThere = now >= Self.pasted && now < Self.sends, sent = ShowEase.back((now - Self.sends) / 0.4) * left, shape = RoundedRectangle(cornerRadius: 24 * unit, style: .continuous)
        return VStack(alignment: .leading, spacing: 14 * unit) {
            HStack(spacing: 11 * unit) {
                if let app = hand.app { AppSign(app: app, side: 38 * Double(unit)) }
                Text(hand.app?.name ?? "A chat with your AI").font(.system(size: 19 * unit, weight: .semibold)).foregroundStyle(.white)
            }
            Text(line).lineLimit(1).font(.system(size: 17 * unit)).foregroundStyle(.white).padding(.horizontal, 16 * unit).frame(height: 40 * unit)
                .background { RoundedRectangle(cornerRadius: 20 * unit, style: .continuous).fill(Color.white.opacity(0.13)) }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .scaleEffect(max(sent, 0.01), anchor: .bottomTrailing).opacity(sent > 0 ? 1 : 0)
            Text(isThere ? line : "Message").lineLimit(1).font(.system(size: 17 * unit)).foregroundStyle(.white.opacity(isThere ? 0.95 : 0.35))
                .padding(.horizontal, 18 * unit).frame(maxWidth: .infinity, alignment: .leading).frame(height: 44 * unit)
                .background { Capsule().fill(Color.white.opacity(0.08)).overlay { Capsule().strokeBorder(Color.white.opacity(isThere ? 0.4 : 0.14)) } }
        }
        .padding(20 * unit)
        .frame(width: 480 * unit)
        .background { shape.fill(Color(white: 0.105)).overlay { shape.strokeBorder(Color.white.opacity(0.12)) }.shadow(color: .black.opacity(0.5), radius: 30 * unit, y: 14 * unit) }
    }
}
