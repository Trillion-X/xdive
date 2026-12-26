import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Where things stand on the stage during the steps. The light and the pictures go by the same places.
struct StepsPlaces {
    let stage: ShowStage

    /// How far down the lamp hangs, as a part of the height.
    static let lamp = 0.05
    /// What is talked about stands here, and the words begin below it.
    var middle: CGPoint { CGPoint(x: stage.size.width / 2, y: stage.size.height * 0.4) }
    var words: CGFloat { stage.size.height * 0.645 }

    private static let inRow = 5, gap = 24.0

    /// Where the arrow of each app points, and how many times as big as on the desktop they are: fewer are bigger. Five stand in a row
    /// at most, with the same room between two cards everywhere, and all of them hang in a bow under the lamp.
    func apps(_ names: [String]) -> (tips: [CGPoint], size: Double) {
        let look: CursorLook = MacLook.current.rows(), rows = stride(from: 0, to: names.count, by: Self.inRow).map { names[$0..<min($0 + Self.inRow, names.count)] }
        func wide(_ row: ArraySlice<String>, _ size: Double) -> CGFloat { row.reduce(-Self.gap * size) { $0 + ShowPicture.wide($1, look, size: size) + Self.gap * size } }
        var size = (rows.count > 1 ? 1.35 : [2.7, 2.3, 2.1, 1.85, 1.65][max(names.count, 1) - 1]) * stage.unit
        size *= min(stage.size.width * 0.92 / max(rows.map { wide($0, size) }.max() ?? 1, 1), 1)
        var tips: [CGPoint] = []
        for (at, row) in rows.enumerated() {
            var x = middle.x - wide(row, size) / 2
            let y = middle.y + (Double(at) - Double(rows.count - 1) / 2) * 80 * size - 20 * size
            for name in row {
                let card = ShowPicture.wide(name, look, size: size), out = (x + card / 2 - middle.x) / (stage.size.width / 2)
                tips.append(CGPoint(x: x, y: y - out * out * 90 * stage.unit))
                x += card + Self.gap * size
            }
        }
        return (tips, size)
    }

    /// Everybody round whoever is in the middle, in a bow from their left over them to their right. One alone stands on the left.
    func round(_ names: [String]) -> (tips: [CGPoint], size: Double) {
        let look: CursorLook = MacLook.current.rows(), many = names.count
        let size: Double = (many < 4 ? 1.9 : many < 6 ? 1.55 : 1.15) * stage.unit, wide = 0.3 * stage.size.width, high = 0.22 * stage.size.height
        let tips = names.enumerated().map { at, name -> CGPoint in
            let angle: Double = many < 2 ? .pi : .pi * (1 - Double(at) / Double(many - 1)), card = ShowPicture.wide(name, look, size: size)
            return CGPoint(x: middle.x + cos(angle) * wide - card / 2, y: middle.y - sin(angle) * high - 20 * size)
        }
        return (tips, size)
    }

    /// The biggest part of a window that no other one stands in front of, if there is enough of it. A sliver at its edge doesn't count.
    private static func open(_ frame: CGRect, under fronts: ArraySlice<CGRect>) -> CGRect? {
        guard !frame.isNull, frame.width >= 160, frame.height >= 90 else { return nil }
        let front = fronts.first { front in
            let over = front.intersection(frame)
            return !over.isNull && over.width * over.height > frame.width * frame.height * 0.03
        }
        guard let front else { return frame }
        let (left, right, above, below) = (max(front.minX - frame.minX, 0), max(frame.maxX - front.maxX, 0), max(front.minY - frame.minY, 0), max(frame.maxY - front.maxY, 0))
        return [CGRect(x: frame.minX, y: frame.minY, width: left, height: frame.height), CGRect(x: frame.maxX - right, y: frame.minY, width: right, height: frame.height),
                CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: above), CGRect(x: frame.minX, y: frame.maxY - below, width: frame.width, height: below)]
            .compactMap { open($0, under: fronts) }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// The moment to look at where nothing may move.
    static let still = 1.4

    /// Where an AI looks now, and what it sees there: it goes from one of the person's windows to the next, and where there are none, over
    /// the desktop. Of a window behind another one the part that is to be seen is lit, so no other one's edge is in its light.
    func looks(at time: Double) -> (at: CGPoint, thing: LitThing) {
        // The words stand on the dark, so what lies behind them stays in it.
        let free = CGRect(x: 0, y: 0, width: stage.size.width, height: words - 30 * stage.unit), windows = Array(stage.windows.prefix(6))
        var stops = windows.indices.compactMap { at -> LitThing? in
            Self.open(windows[at].intersection(free), under: windows[..<at]).map { LitThing($0, corner: LitThing.windowCorner) }
        }
        if stops.count < 2 {
            let far = 130 * stage.unit
            stops += [(0.24, 0.3), (0.5, 0.44), (0.77, 0.28), (0.62, 0.5)].map { at in
                LitThing(CGRect(x: stage.size.width * at.0 - far, y: stage.size.height * at.1 - far, width: 2 * far, height: 2 * far), corner: far)
            }.filter { spot in stops.allSatisfy { !$0.frame.intersects(spot.frame) } }
        }
        func middle(_ one: LitThing) -> CGPoint { CGPoint(x: one.frame.midX, y: one.frame.midY) }
        let each = 1.7, step = time / each, at = Int(step) % stops.count, part = ShowEase.swing((step - step.rounded(.down)) / 0.5)
        return (Show.mix(middle(stops[(at + stops.count - 1) % stops.count]), middle(stops[at]), part), stops[at])
    }
}

/// The light of the steps. It goes where the talk is and takes its time, rests on what macOS shows, and at the end it is day.
struct StepsLight {
    struct Goal {
        var light: Show.LightNow
        var mark: (at: CGPoint, size: CGFloat)
        /// What the light is on, in the points all screens share, and everything round it is dark and soft (`LightOn`): the window an AI looks
        /// at, or what macOS asks. None: the lamp stands over a desktop that is soft everywhere, so only what is on the stage is sharp.
        var lit: [LitThing] = []

        /// What the step that stands there now asks for. `film`: the stage as the film left it. `at`: the clock, for a light that goes
        /// from window to window.
        @MainActor init(_ guide: FirstMinuteGuide, after film: ShowNow, _ show: Show, _ places: StepsPlaces, at now: Double, onStage: (CGRect) -> CGRect) {
            let row = guide.minute.beat.flatMap { guide.look.lights[$0.rawValue] }, stage = places.stage
            light = film.light
            (light.dark, light.beam, light.pool, light.wide) = (row?.dark ?? light.dark, row?.beam ?? light.beam, row?.pool ?? light.pool, row?.wide ?? light.wide)
            light.on = row?.on.map { show.spot($0, at: show.ends, on: stage) } ?? light.on
            if let card = guide.card, card.shows == .windows {
                let looks = places.looks(at: now), corner = onStage(.zero).origin
                // Allowed: from the window it looks at the light opens over the whole desktop, and stays until macOS shows what it asks.
                let seen = card.isAllowed ? LitThing(CGRect(origin: .zero, size: stage.size), corner: 0) : looks.thing
                if card.isAllowed { (light.beam, light.pool, light.wide) = (0, 0, stage.size.width / stage.unit) }
                light.on = looks.at
                lit = [LitThing(seen.frame.offsetBy(dx: -corner.x, dy: -corner.y), corner: seen.corner)]
            } else if let somebody = guide.somebody.map(onStage) {
                light.on = CGPoint(x: somebody.midX, y: somebody.midY)
            }
            mark = (film.metal.middle, film.metal.size)
            // It is theirs to press, so nothing else is in the light then.
            if !guide.macWindows.isEmpty { lit = guide.macWindows.map { LitThing($0, corner: LitThing.windowCorner) } }
        }
    }
    private struct Ring { var from: CGPoint, began: Double, far: CGFloat, strong: Double }

    private(set) var light: Show.LightNow
    private(set) var mark: (at: CGPoint, size: CGFloat, seen: Double)
    private(set) var on: LightOnMotion
    private let isCalm: Bool
    /// How much of the dark comes with the softness. Round a thing all of it, and without one the lamp makes its own.
    private(set) var shade = 0.0
    /// How much of the softness is left. As it gets day it goes with the dark.
    private var left = 1.0
    private var rings: [Ring] = []
    /// It is over: since when, and where the mark was then. `into`: how dark the tour is that goes on from here. Nil: it gets day.
    private(set) var rises: (at: Double, from: CGPoint, size: CGFloat, into: Double?)?

    /// As the film left it, or with nothing lit yet.
    init(after film: ShowNow, isLit: Bool, isCalm: Bool = false) {
        (light, mark) = (film.light, (film.metal.middle, film.metal.size, isLit ? 1 : 0))
        (on, self.isCalm) = (LightOnMotion(MacLook.current.rows(), isCalm: isCalm), isCalm)
        if !isLit { (light.dark, light.beam, light.pool) = (0, 0, 0) }
        // The film leaves the desktop soft, and it stays so.
        if light.soft > 0, isLit { on.go(to: [], by: 100) }
    }

    /// With Reduce Motion nothing runs over the screen.
    mutating func ring(from: CGPoint, far: CGFloat, strong: Double, at now: Double) { if !isCalm { rings.append(Ring(from: from, began: now, far: far, strong: strong)) } }

    /// The dark with its softness, as it is now.
    var soft: LightOnNow {
        var now = on.now
        now.share *= left
        return now
    }

    /// The mark flies home, and the lights go up.
    mutating func rise(at now: Double, into dark: Double? = nil) { rises = (now, mark.at, mark.size, dark) }
    /// When nothing of it is needed any more.
    var ends: Double? { rises.map { $0.at + ($0.into == nil ? Self.day : Self.toHome) } }

    static let toHome = 1.15, day = 2.7

    mutating func go(to goal: Goal, at now: Double, by seconds: Double, home: CGPoint, unit: CGFloat) {
        func near(_ now: Double, _ goal: Double, _ pace: Double) -> Double { now + (goal - now) * (1 - exp(-seconds * pace)) }
        func near(_ now: CGPoint, _ goal: CGPoint, _ pace: Double) -> CGPoint { Show.mix(now, goal, 1 - exp(-seconds * pace)) }
        if let rises {
            let part = (now - rises.at) / Self.day, way = ShowEase.into((now - rises.at) / Self.toHome)
            (light.beam, light.pool) = (near(light.beam, 0, 5), near(light.pool, 0, 5))
            if let dark = rises.into {
                // In a tour the dark comes with the softness and not from a lamp. At the end it does here too, so the tour goes on without a seam.
                (light.dark, shade) = (near(light.dark, dark, 5), near(shade, 1, 6))
            } else {
                (light.dark, left) = (min(light.dark, 0.72) * (1 - ShowEase.glide(part)), 1 - ShowEase.glide(part))
            }
            // It goes home in a bow.
            let bow = sin(way * .pi) * 60 * unit
            mark = (CGPoint(x: Show.mix(rises.from.x, home.x, way), y: Show.mix(rises.from.y, home.y, way) + bow), Show.mix(rises.size, 7 * unit, way), now - rises.at >= Self.toHome ? 0 : 1)
            on.go(to: [], by: seconds)
        } else {
            (light.dark, light.beam, light.pool, light.wide) = (near(light.dark, goal.light.dark, 2.6), near(light.beam, goal.light.beam, 4), near(light.pool, goal.light.pool, 4), near(light.wide, goal.light.wide, 4))
            (light.on, light.lamp) = (near(light.on, goal.light.on, 4.2), near(light.lamp, goal.light.lamp, 5))
            mark = (near(mark.at, goal.mark.at, 3.4), near(mark.size, goal.mark.size, 3.4), near(mark.seen, 1, 2.4))
            on.go(to: goal.lit, by: seconds)
            shade = near(shade, goal.lit.isEmpty ? 0 : 1, 6)
        }
        rings.removeAll { now - $0.began > 2.2 }
    }

    /// Puts the light into a picture of the stage the film has left.
    func paint(_ picture: inout ShowNow, at now: Double) {
        picture.light = light
        // While the light is on something it is dark round that by itself (`LightOnView`, as dark as here). As one comes the other goes, and it
        // never gets lighter in between.
        picture.light.dark = max(0, 1 - (1 - light.dark) / max(1 - soft.share * shade * light.dark, 0.001))
        (picture.metal.middle, picture.metal.size, picture.metal.seen) = (mark.at, mark.size, mark.seen)
        picture.rings = rings.map { ring in
            let part = min((now - ring.began) / 1.9, 1)
            return (ring.from, ring.far * ShowEase.out(part), ring.strong * (1 - part))
        }
    }
}

// MARK: - What is to be seen

/// The steps of the first minute, on the stage the film has left: what is asked stands in big words under what it is about, and that
/// is always the real thing. The cursors, cards, keys and waves are those of the app.
struct StepsView: View {
    @ObservedObject var guide: FirstMinuteGuide
    let places: StepsPlaces
    /// For a picture: everybody is where they go, and nothing runs by itself. `allowed`: so long ago they pressed "Allow".
    var isStill = false, allowed = 10.0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var unit: CGFloat { places.stage.unit }

    var body: some View {
        let card = guide.card.flatMap { $0.isOnStage ? $0 : nil }
        ZStack(alignment: .topLeading) {
            Color.clear
            StepsApps(guide: guide, places: places, shows: card?.shows ?? .nothing, isStill: isStill)
            if let card {
                scene(card).id(name(of: card.shows)).transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.96, anchor: .init(x: 0.5, y: 0.4))))
                if !card.isAllowed { words(card).id(card.id).transition(StageWords.comes) }
            }
        }
        .frame(width: places.stage.size.width, height: places.stage.size.height, alignment: .topLeading)
        .animation(isStill ? nil : .smooth(duration: 0.45), value: card)
        .environment(\.macLook, .stage)
        .environment(\.colorScheme, .dark)
        .onChange(of: card.flatMap { $0.isAllowed ? nil : $0.id }) { _, said in
            guard said != nil, let words = card?.words else { return }
            AccessibilityNotification.Announcement([words.title, words.text].compactMap { $0 }.joined(separator: " ")).post()
        }
    }

    /// You stay where you are when everybody comes to you.
    private func name(of shows: FirstMinuteGuide.Card.Shows) -> String { shows == .everybody ? "name" : String("\(shows)".prefix { $0 != "(" }) }

    private func words(_ card: FirstMinuteGuide.Card) -> some View {
        let words = card.words
        return StageWords(words: BigQuestionWords(words.title, text: words.text, press: words.press, later: words.later), unit: unit, isBusy: guide.isBusy, isStill: isStill) {
            $0 == .press ? guide.press() : guide.goOn()
        }
            .frame(width: places.stage.size.width * 0.9)
            .frame(width: places.stage.size.width)
            .offset(y: places.words)
    }

    @ViewBuilder private func scene(_ card: FirstMinuteGuide.Card) -> some View {
        Group {
            switch card.shows {
            case .hands: StepsHands(unit: unit, tint: tint, isAllowed: card.isAllowed, still: isStill || reduceMotion ? StepsHands.still(card.isAllowed ? allowed : nil) : nil)
            case .windows: StepsEyes(places: places, tint: tint, isAllowed: card.isAllowed, isStill: isStill || reduceMotion)
            case .voices: StepsVoices(guide: guide, unit: unit, tint: tint, isStill: isStill)
            case .name, .everybody: StepsName(name: $guide.name, unit: unit, tint: Color(hex: "#38BDF8"), isStill: isStill, isDone: card.shows == .everybody)
            case .nothing, .apps, .app: EmptyView()
            }
        }
        .position(places.middle)
    }

    /// The colour of whoever shows something here.
    private var tint: Color { guide.met?.colour.map { Color(hex: $0) } ?? StepsApps.tint(guide.apps.first { guide.joined.contains($0.id) }?.id ?? "claude-code", at: 0, guide.look) }
}

/// The AI apps of this Mac. They come down from the lamp one after another, hop when they are in, and the one that is being started
/// stands alone in the light. At the end all that came in are round you, and the one you met goes by its name.
struct StepsApps: View {
    @ObservedObject var guide: FirstMinuteGuide
    let places: StepsPlaces
    let shows: FirstMinuteGuide.Card.Shows
    let isStill: Bool

    @ViewState private var isOut = false
    @ViewState private var sizes: [String: CGSize] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func tint(_ app: String, at index: Int, _ look: FirstMinuteLook) -> Color {
        let more = ["#EC4899", "#38BDF8", "#F59E0B", "#12A150", "#8B5CF6"]
        return Color(hex: look.tints[app] ?? more[index % more.count])
    }

    var body: some View {
        let isRound = shows == .everybody, there = guide.apps.filter { !isRound || guide.joined.contains($0.id) }
        let (all, size) = isRound ? places.round(there.map(called)) : places.apps(there.map(\.name))
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            ForEach(Array(there.enumerated()), id: \.element.id) { at, app in
                one(app, at, stands: all[at], size: size)
            }
        }
        .onAppear { isOut = true }
    }

    /// The AI they met is somebody by now.
    private func met(_ app: AIApp) -> AIHere? { shows == .everybody ? guide.met.flatMap { $0.app == app.name ? $0 : nil } : nil }
    private func called(_ app: AIApp) -> String { met(app)?.name ?? app.name }

    private func one(_ app: AIApp, _ at: Int, stands: CGPoint, size: Double) -> some View {
        let isAlone = shows == .app(app.id), isRound = shows == .everybody, isThere = (isOut || isStill) && (shows == .apps || isAlone || isRound)
        let isLeft = guide.leftOut.contains(app.id), isIn = guide.joined.contains(app.id), tint = met(app)?.colour.map { Color(hex: $0) } ?? Self.tint(app.id, at: at, guide.look), alone = places.apps([app.name]), big = isAlone ? alone.size : size
        let lamp = CGPoint(x: places.stage.size.width / 2, y: places.stage.size.height * StepsPlaces.lamp)
        let place = isThere ? (isAlone ? alone.tips[0] : stands) : lamp
        let look: CursorLook = MacLook.current.rows(), wide = sizes[app.id] ?? .zero
        return ZStack(alignment: .topLeading) {
            CursorWithCard(pointer: CursorPointer(colour: tint, plays: isAlone ? MotionCall("breathe") : isRound ? MotionCall("wave") : isIn ? MotionCall("hop") : nil, clicks: isIn && !isRound ? 1 : 0),
                           card: CursorCard(name: called(app), open: true, faceWidth: look.card.face * big, light: tint) { logo(app, look.card.face * big) }, size: big, here: true, onCardSize: { sizes[app.id] = $0 })
            if shows == .apps {
                Button { guide.leave(app) } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .frame(width: look.card.x * big + wide.width, height: look.card.y * big + max(wide.height, look.card.height * big))
                    .disabled(isIn || guide.isBusy)
                    .accessibilityLabel(isLeft ? "\(app.name) stays out" : app.name)
                    .accessibilityAddTraits(isLeft ? [] : .isSelected)
            }
        }
        .frame(width: 0, height: 0, alignment: .topLeading)
        .environment(\.motionMoment, isStill ? 0 : nil)
        .scaleEffect(isThere ? (isLeft ? 0.92 : 1) : reduceMotion ? 1 : 0.12, anchor: .topLeading)
        .opacity(isThere ? (isLeft ? 0.34 : 1) : 0)
        .position(reduceMotion && !isThere ? stands : place)
        .animation(isStill ? nil : .spring(response: 0.8, dampingFraction: 0.76).delay(isRound || shows == .apps && !isIn && !isLeft ? Double(at) * 0.13 : 0), value: isThere)
        .animation(isStill ? nil : .spring(response: 0.6, dampingFraction: 0.8), value: isAlone)
        .animation(isStill ? nil : .smooth(duration: 0.2), value: isLeft)
    }

    private func logo(_ app: AIApp, _ side: CGFloat) -> some View {
        ZStack {
            Circle().fill(.white)
            ProviderLogoView(provider: app.id, maker: app.maker, size: side * 0.68).environment(\.colorScheme, .light)
        }
        .frame(width: side, height: side)
    }
}

/// What an AI may do once it has hands: it writes an answer and sends it, again and again. When they allow it, it writes the rest at once,
/// sends it, and that stays.
struct StepsHands: View {
    let unit: CGFloat
    let tint: Color
    let isAllowed: Bool
    /// For a picture, and with Reduce Motion: this one moment of it.
    let still: Double?

    /// Since when it is allowed.
    @ViewState private var since: Double?

    private static let round = 5.4, sends = 3.1, sent = 4.4, words = "See you at eight!"
    /// How long it takes at most to send it, once it is allowed.
    static let quick = 0.5

    /// Which moment of its round is seen. `since`: when they allowed it.
    static func moment(at time: Double, since: Double?) -> Double {
        guard let since else { return time.truncatingRemainder(dividingBy: round) }
        let from = since.truncatingRemainder(dividingBy: round), passed = max(time - since, 0), next = from < sent ? 0 : round
        let goes = next == 0 && from >= sends ? from : next + sends, now = passed < quick ? Show.mix(from, goes, passed / quick) : goes + passed - quick
        return min(now, next + sent).truncatingRemainder(dividingBy: round)
    }
    /// The answer is written, and on its way since it was allowed.
    static func still(_ allowed: Double?) -> Double { allowed.map { moment(at: 3 + $0, since: 3) } ?? 3 }
    private static let stops: [(at: Double, x: Double, y: Double)] = [(0, 300, 60), (0.75, -118, 74), (2.35, -118, 74), (2.95, 190, 74), (4.5, 190, 74), (5.4, 300, 60)]

    var body: some View {
        TimelineView(.animation(paused: still != nil)) { clock in
            let now = still ?? Self.moment(at: clock.date.timeIntervalSinceReferenceDate, since: since)
            ZStack {
                window(now)
                CursorWithCard(pointer: CursorPointer(colour: tint, clicks: now > 3.05 ? 2 : now > 0.85 ? 1 : 0), card: CursorCard(name: "", faceWidth: 0) { EmptyView() }, size: 1.7 * unit)
                    .offset(x: spot(now).x * unit, y: spot(now).y * unit)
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
        let typed = now < 3.1 ? String(Self.words.prefix(Int(max(now - 0.95, 0) / 1.3 * Double(Self.words.count)))) : "", sent = ShowEase.back((now - 3.1) / 0.4), isGone = max((now - 4.9) / 0.4, 0)
        let shape = RoundedRectangle(cornerRadius: 24 * unit, style: .continuous), press = max(0, 1 - abs(now - 3.1) / 0.14)
        return VStack(alignment: .leading, spacing: 12 * unit) {
            bubble("Dinner on Friday?", Color.white.opacity(0.13))
            HStack { Spacer(); bubble(Self.words, Color(hex: "#0A84FF")).scaleEffect(max(sent, 0.01), anchor: .bottomTrailing).opacity(now > 3.1 ? 1 - isGone : 0) }
            HStack(spacing: 10 * unit) {
                Text(typed.isEmpty ? "Message" : typed).font(.system(size: 18 * unit)).foregroundStyle(.white.opacity(typed.isEmpty ? 0.35 : 0.95))
                    .padding(.horizontal, 18 * unit).frame(maxWidth: .infinity, alignment: .leading).frame(height: 44 * unit)
                    .background { Capsule().fill(Color.white.opacity(0.08)).overlay { Capsule().strokeBorder(Color.white.opacity(0.14)) } }
                Image(systemName: "arrow.up").font(.system(size: 18 * unit, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 44 * unit, height: 44 * unit).background { Circle().fill(Color(hex: "#0A84FF")) }.scaleEffect(1 - 0.14 * press)
            }
        }
        .padding(20 * unit)
        .frame(width: 480 * unit)
        .background { shape.fill(Color(white: 0.105)).overlay { shape.strokeBorder(Color.white.opacity(0.12)) }.shadow(color: .black.opacity(0.5), radius: 30 * unit, y: 14 * unit) }
    }

    private func bubble(_ words: String, _ colour: Color) -> some View {
        Text(words).font(.system(size: 18 * unit)).foregroundStyle(.white).padding(.horizontal, 16 * unit).frame(height: 40 * unit)
            .background { RoundedRectangle(cornerRadius: 20 * unit, style: .continuous).fill(colour) }
    }
}

/// An AI looks at one window after another, and the light goes with it (`StepsPlaces.looks`). When they allow it, it hops.
private struct StepsEyes: View {
    let places: StepsPlaces
    let tint: Color
    let isAllowed, isStill: Bool

    var body: some View {
        TimelineView(.animation(paused: isStill)) { clock in
            let now = places.looks(at: isStill ? StepsPlaces.still : clock.date.timeIntervalSinceReferenceDate), size = 1.9 * places.stage.unit
            CursorWithCard(pointer: CursorPointer(colour: tint, plays: isAllowed ? MotionCall("hop") : nil), card: CursorCard(name: "", faceWidth: 0) { EmptyView() }, size: size)
                .position(x: now.at.x - 10 * size, y: now.at.y - 8 * size)
        }
        .frame(width: places.stage.size.width, height: places.stage.size.height)
        .position(x: places.stage.size.width / 2 - (places.middle.x - places.stage.size.width / 2), y: places.stage.size.height / 2)
        .accessibilityHidden(true)
    }
}

/// The voices to choose from. Each one is a wave that comes alive while it speaks.
private struct StepsVoices: View {
    /// Its words are heard, not measured, so the wave goes as somebody talks.
    private static func loud(at time: Double, speaks: Bool, isChosen: Bool) -> Double {
        guard speaks else { return isChosen ? 0.34 : 0.24 }
        let talk = sin(time * 5.1) * sin(time * 2.3 + 1)
        return 0.45 + 0.35 * abs(talk)
    }
    /// A voice this loud, strongest in the middle.
    private static func bands(_ loud: Double) -> [Double] {
        (0..<12).map { (band: Int) -> Double in
            let out: Double = abs(Double(band) - 5.5) / 6.5
            return loud * (1 - 0.35 * out)
        }
    }

    @ObservedObject var guide: FirstMinuteGuide
    let unit: CGFloat
    let tint: Color
    let isStill: Bool

    var body: some View {
        HStack(spacing: 26 * unit) {
            ForEach(guide.look.voices) { voice in
                let isChosen = guide.voice == voice.id, speaks = guide.speaks == voice.id, side = 118 * unit
                Button { guide.hear(voice: voice.id) } label: {
                    VStack(spacing: 14 * unit) {
                        TimelineView(.animation(minimumInterval: speaks ? nil : 1 / 30, paused: isStill)) { clock in
                            // Each has its own way to wave.
                            let own = Double(guide.look.voices.firstIndex(of: voice) ?? 0) * 0.83, time = (isStill ? 1.45 : clock.date.timeIntervalSinceReferenceDate) + own
                            CenterWaveView(signal: Self.bands(Self.loud(at: time, speaks: speaks, isChosen: isChosen)), active: true, compact: true, time: time, preSmoothed: isStill) { EmptyView() }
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
private struct StepsName: View {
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
                if isStill || isDone { Text(name.isEmpty ? "You" : name).frame(minWidth: 70 * unit) } else {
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
