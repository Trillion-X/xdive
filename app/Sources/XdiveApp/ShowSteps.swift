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
    /// Where your own cursor points while you write to an AI: it stands above.
    var talk: CGPoint { CGPoint(x: stage.size.width / 2 - 170 * stage.unit, y: stage.size.height * 0.47) }

    private static let inRow = 5, gap = 24.0

    /// Where the arrow of each app points, and how many times as big as on the desktop they are: fewer are bigger. Five stand in a row
    /// at most, with the same room between two cards everywhere, and a single row hangs in a bow under the lamp.
    func apps(_ names: [String]) -> (tips: [CGPoint], size: Double) {
        let look: CursorLook = MacLook.current.rows(), rows = stride(from: 0, to: names.count, by: Self.inRow).map { names[$0..<min($0 + Self.inRow, names.count)] }
        func wide(_ row: ArraySlice<String>, _ size: Double) -> CGFloat { row.reduce(-Self.gap * size) { $0 + ShowPicture.wide($1, look, size: size) + Self.gap * size } }
        var size = (rows.count > 1 ? 1.35 : [3.2, 2.8, 2.6, 2.15, 1.75][max(names.count, 1) - 1]) * stage.unit
        size *= min(stage.size.width * 0.92 / max(rows.map { wide($0, size) }.max() ?? 1, 1), 1)
        var tips: [CGPoint] = []
        for (at, row) in rows.enumerated() {
            var x = middle.x - wide(row, size) / 2
            let y = middle.y + (Double(at) - Double(rows.count - 1) / 2) * 80 * size - 20 * size
            for name in row {
                let card = ShowPicture.wide(name, look, size: size), out = (x + card / 2 - middle.x) / (stage.size.width / 2)
                // Rows of different lengths bend into one another.
                let bow: CGFloat = rows.count == 1 ? out * out * 90 * stage.unit : 0
                tips.append(CGPoint(x: x, y: y - bow))
                x += card + Self.gap * size
            }
        }
        return (tips, size)
    }

    /// The same apps before their cursors are out: each is the sign people know it by, as big as there is room, with its name below.
    func signs(_ names: [String]) -> [SignPose] {
        let look: CursorLook = MacLook.current.rows(), (tips, size) = apps(names), side = (names.count > Self.inRow ? 44.0 : 62.0) * size
        return zip(names, tips).map { name, tip in
            SignPose(at: CGPoint(x: tip.x + ShowPicture.wide(name, look, size: size) / 2, y: tip.y + 13 * size), side: side, size: size)
        }
    }

    /// Everybody round whoever is in the middle, in a bow from their left over them to their right. One alone stands on the left.
    func round(_ names: [String]) -> (tips: [CGPoint], size: Double) {
        let look: CursorLook = MacLook.current.rows(), many = names.count
        var size: Double = (many < 4 ? 1.9 : many < 6 ? 1.55 : 1.15) * stage.unit
        let wide: CGFloat = 0.3 * stage.size.width
        // Leave clear breathing room under the top sky-hole trio while staying clear of the person's own card in the middle.
        let high: CGFloat = 0.145 * stage.size.height
        let centres: [CGPoint] = names.indices.map { at in
            let angle: Double = many < 2 ? .pi : .pi * (1 - Double(at) / Double(many - 1))
            return CGPoint(x: middle.x + cos(angle) * wide, y: middle.y - sin(angle) * high)
        }
        // Leave room for the whole card when a sign wakes. Measure the words again at the smaller size.
        while true {
            let beds: [CGRect] = zip(names, centres).map { name, centre in
                let room = bed(name, at: .zero, size: size)
                return room.offsetBy(dx: centre.x - room.width / 2, dy: centre.y - 20 * size)
            }
            let gap: CGFloat = look.card.gap * size
            var fit: CGFloat = 1
            for i in beds.indices {
                for j in 0..<i where beds[i].intersects(beds[j]) {
                    // At the ends of the bow the room is mostly above the next sign.
                    let across = abs(centres[i].x - centres[j].x) / ((beds[i].width + beds[j].width) / 2 + gap)
                    let down = abs(centres[i].y - centres[j].y) / (beds[i].height + gap)
                    fit = min(fit, max(across, down))
                }
            }
            if fit == 1 || size == 0 { return (beds.map(\.origin), size) }
            size *= Double(fit)
        }
    }

    /// Whoever sleeps there is the sign of its app with its name below, in the middle of the place its cursor has when it is out. `at`:
    /// where that would point.
    func asleep(_ name: String, at tip: CGPoint, size: Double) -> SignPose {
        let bed = bed(name, at: tip, size: size)
        return SignPose(at: CGPoint(x: bed.midX, y: bed.minY + 19 * size), side: 38 * size, size: size, rest: 1)
    }
    func bed(_ name: String, at tip: CGPoint, size: Double) -> CGRect {
        CGRect(origin: tip, size: CGSize(width: ShowPicture.wide(name, MacLook.current.rows(), size: size), height: 57 * size))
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

    /// The moment to look at where nothing may move, and how many seconds the eye spotlight dwells on each window.
    static let still = 1.4
    static let lookEach = 2.8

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
        let each = Self.lookEach, step = time / each, at = Int(step) % stops.count, part = ShowEase.swing((step - step.rounded(.down)) / 0.32)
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
            mark = (film.trio.middle, film.trio.size)
            // It is theirs to press, so nothing else is in the light then. Aim the gentle beam directly toward the switch when AX finds it.
            if !guide.macWindows.isEmpty {
                lit = guide.macWindows.map { LitThing($0, corner: LitThing.windowCorner) }
                if let toggle = guide.macSwitch.map(onStage) {
                    light.on = CGPoint(x: toggle.midX, y: toggle.midY)
                    (light.beam, light.pool, light.wide) = (0.42, 0.22, 160)
                } else if let first = guide.macWindows.first.map(onStage) {
                    light.on = CGPoint(x: first.midX, y: first.midY)
                }
            }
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
    /// 0..1 smooth ground daylight shaft strength: starts at 0 on film handoff, rises smoothly on open steps, yields under `LightOn`.
    private(set) var daylight = 0.0
    /// 0..1 morph from the three painted faces into the canonical faceless menu-bar mark while flying home.
    private(set) var markBlend = 0.0
    private var rings: [Ring] = []
    /// When the three top light-beam cursors last swirled and clicked each other to initiate a new step.
    private var burstAt: Double?
    /// It is over: since when, and where the trio was then. `into`: how dark the tour is that goes on from here. Nil: it gets day.
    private(set) var rises: (at: Double, from: CGPoint, size: CGFloat, into: Double?)?

    /// As the film left it, or with nothing lit yet.
    init(after film: ShowNow, isLit: Bool, isCalm: Bool = false) {
        (light, mark) = (film.light, (film.trio.middle, film.trio.size, isLit ? 1 : 0))
        (on, self.isCalm) = (LightOnMotion(MacLook.current.rows(), isCalm: isCalm), isCalm)
        if !isLit { (light.dark, light.beam, light.pool) = (0, 0, 0) }
        // The film leaves the desktop soft, and it stays so.
        if light.soft > 0, isLit { on.go(to: [], by: 100) }
    }

    /// Triggers a playful 3-cursor swirl and mutual click at the top of the light beam to initiate the next step.
    mutating func clickBurst(at now: Double, unit: CGFloat = 1) {
        guard !isCalm else { return }
        burstAt = now
        rings.append(Ring(from: mark.at, began: now + 0.28, far: 360 * unit, strong: 0.36))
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
            if isCalm {
                // Reduce Motion: fade the mark calmly in place instead of flying across the screen.
                let fade = ShowEase.glide(min(max((now - rises.at) / 0.45, 0), 1))
                markBlend = 0
                mark = (rises.from, rises.size, 1 - fade)
            } else {
                // It goes home in a bow, morphing cleanly into the canonical faceless mark at menu-bar size.
                let bow = sin(way * .pi) * 60 * unit
                markBlend = ShowEase.glide(min(max((way - 0.30) / 0.50, 0), 1))
                mark = (CGPoint(x: Show.mix(rises.from.x, home.x, way), y: Show.mix(rises.from.y, home.y, way) + bow), Show.mix(rises.size, 20 * unit, way), now - rises.at >= Self.toHome ? 0 : 1)
            }
            daylight = near(daylight, 0, 5)
            on.go(to: [], by: seconds)
        } else {
            markBlend = 0
            (light.dark, light.beam, light.pool, light.wide) = (near(light.dark, goal.light.dark, 2.6), near(light.beam, goal.light.beam, 4), near(light.pool, goal.light.pool, 4), near(light.wide, goal.light.wide, 4))
            (light.on, light.lamp) = (near(light.on, goal.light.on, 4.2), near(light.lamp, goal.light.lamp, 5))
            mark = (near(mark.at, goal.mark.at, 3.4), near(mark.size, goal.mark.size, 3.4), near(mark.seen, 1, 2.4))
            on.go(to: goal.lit, by: seconds)
            shade = near(shade, goal.lit.isEmpty ? 0 : 1, 6)
            daylight = near(daylight, goal.lit.isEmpty ? 1 : 0.12, 3.2)
        }
        rings.removeAll { now - $0.began > 2.2 }
    }

    /// Puts the light and the three living top light-beam cursors into a picture of the stage the film has left.
    func paint(_ picture: inout ShowNow, at now: Double, pointer: CGPoint? = nil, motion: Show.LivingMotion = .fallback) {
        picture.light = light
        // While the light is on something it is dark round that by itself (`LightOnView`, as dark as here). As one comes the other goes, and it
        // never gets lighter in between.
        picture.light.dark = max(0, 1 - (1 - light.dark) / max(1 - soft.share * shade * light.dark, 0.001))
        let burstSince = burstAt.map { now - $0 }
        picture.trio = Show.TrioNow.atLamp(
            middle: mark.at,
            size: mark.size,
            seen: mark.seen,
            aimAt: light.on,
            alive: picture.alive,
            unit: picture.stage.unit,
            burstSince: burstSince,
            isCalm: isCalm,
            pointer: pointer,
            motion: motion,
            markBlend: markBlend
        )
        if picture.trio.seen > 0.01 {
            picture.glows = picture.trio.cursors.map { cursor in
                ShowNow.Glow(at: cursor.tip, far: (72 + cursor.clickPulse * 54) * picture.stage.unit, strong: picture.trio.seen * (0.42 + cursor.clickPulse * 0.55), colour: ShowNow.light(cursor.colour))
            }
        } else {
            picture.glows = []
        }
        picture.rings = rings.compactMap { ring in
            let elapsed = now - ring.began
            guard elapsed >= 0 else { return nil }
            let part = min(elapsed / 1.9, 1)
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
    /// For a picture: nothing runs by itself, and the step began so long ago, or they pressed "Allow" in it.
    var isStill = false, passed = 10.0
    /// Where your pointer is on the stage now.
    var pointer: () -> CGPoint? = { nil }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The colour of your own cursor.
    private static let you = Color(hex: "#38BDF8")
    private var unit: CGFloat { places.stage.unit }

    var body: some View {
        let card = guide.card.flatMap { $0.isOnStage ? $0 : nil }
        ZStack(alignment: .topLeading) {
            Color.clear
            StepsApps(guide: guide, places: places, shows: card?.shows ?? .nothing, still: isStill ? passed : nil, hand: pointer)
            if let card {
                scene(card).id(name(of: card.shows)).transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.96, anchor: .init(x: 0.5, y: 0.4))))
                if !card.isAllowed { words(card).id(card.key).transition(StageWords.comes) }
            }
        }
        .frame(width: places.stage.size.width, height: places.stage.size.height, alignment: .topLeading)
        .animation(isStill ? nil : .smooth(duration: 0.45), value: card)
        .environment(\.macLook, .stage)
        .environment(\.colorScheme, .dark)
        .onChange(of: card.flatMap { $0.isAllowed ? nil : $0.key }) { _, said in
            guard said != nil, let words = card?.words else { return }
            AccessibilityNotification.Announcement([words.title, words.text].compactMap { $0 }.joined(separator: " ")).post()
        }
    }

    /// You stay where you are when everybody comes to you.
    private func name(of shows: FirstMinuteGuide.Card.Shows) -> String { shows == .everybody ? "name" : String("\(shows)".prefix { $0 != "(" }) }

    private func words(_ card: FirstMinuteGuide.Card) -> some View {
        let words = card.words
        return StageWords(words: BigQuestionWords(words.title, text: words.text, press: words.press, later: words.later), unit: unit, isBusy: guide.isBusy, isStill: isStill) {
            guard $0 == .press else { return guide.later() }
            // Return belongs to what they are writing, a click to the button. So does the space bar, once they have moved on to it.
            let key = NSApp.currentEvent.flatMap { $0.type == .keyDown ? $0.keyCode : nil }
            guide.press(returnKey: key == 36 || key == 76)
        }
            .frame(width: places.stage.size.width * 0.9)
            .frame(width: places.stage.size.width)
            .offset(y: places.words)
    }

    @ViewBuilder private func scene(_ card: FirstMinuteGuide.Card) -> some View {
        Group {
            switch card.shows {
            case .hands: StepsHands(unit: 1.2 * unit, look: guide.look.chat, hand: hand, isAllowed: card.isAllowed, still: isStill || reduceMotion ? StepsHands.still(card.isAllowed ? passed : nil) : nil)
            case .windows: StepsEyes(places: places, hand: hand, isAllowed: card.isAllowed, isStill: isStill || reduceMotion)
            case .voices: StepsVoices(guide: guide, unit: unit, tint: hand.tint, isStill: isStill || reduceMotion)
            // It stands by places of its own.
            case .talk: StepsTalk(guide: guide, places: places, tint: Self.you, isStill: isStill).offset(y: places.stage.size.height / 2 - places.middle.y)
            case .paste: StepsPaste(unit: 1.15 * unit, hand: called, line: guide.world.line, still: isStill || reduceMotion ? StepsPaste.pasted + 0.2 : nil)
            case .name, .everybody: StepsName(name: $guide.name, unit: unit, tint: Self.you, isStill: isStill, isDone: card.shows == .everybody)
            case .nothing, .apps, .app: EmptyView()
            }
        }
        .position(places.middle)
    }

    /// The app of the chat the line goes into.
    private var called: StepsHand {
        let app = guide.world.chats.apps.first
        return StepsHand(app: app, tint: StepsApps.tint(app?.id ?? "claude-code", at: 0, guide.look))
    }

    /// Whoever shows something here: the AI they met, else one of those that came in.
    private var hand: StepsHand {
        let app = guide.apps.first { $0.id == guide.met?.appId } ?? guide.apps.first { guide.joined.contains($0.id) }
        return StepsHand(app: app, tint: guide.met?.colour.map { Color(hex: $0) } ?? StepsApps.tint(app?.id ?? "claude-code", at: 0, guide.look))
    }
}
