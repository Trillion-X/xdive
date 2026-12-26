import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// The light of a tour: dark and soft everywhere, and one light on a thing that goes on to the next (`LightOn`). A lamp hangs over it, or
/// over what stands on the stage, and what is pressed sends out a ring. Places are in the points all screens share.
struct TourLight {
    private struct Ring { var from: CGPoint, began: Double, far: CGFloat, strong: Double }

    let look: TourLook
    /// Reduce Motion: it is there or it isn't, and nothing in it moves. What was pressed blinks once instead of a ring.
    let isCalm: Bool
    private var on: LightOnMotion
    /// What the lamp shines on, how wide, and how much of it is there.
    private var lamp = (on: CGPoint.zero, wide: 0.0, share: 0.0)
    private var rings: [Ring] = [], blinks = -1.0

    /// `isDark`: it is dark already, as the first minute leaves it.
    init(_ look: TourLook, isCalm: Bool, isDark: Bool = false) {
        (self.look, self.isCalm, on) = (look, isCalm, LightOnMotion(MacLook.current.rows(), isCalm: isCalm))
        if isDark { on.go(to: [], by: 100) }
    }

    /// Nothing is left of it to see.
    var isGone: Bool { on.isGone && rings.isEmpty }

    mutating func ring(from: CGPoint, far: CGFloat, strong: Double, at now: Double) {
        if isCalm { blinks = now } else { rings.append(Ring(from: from, began: now, far: far, strong: strong)) }
    }

    /// `stands`: what is on the stage, for the lamp when the light is on no thing.
    mutating func go(to goal: TourGuide.Light, stands: CGRect = .null, by seconds: Double, at now: Double) {
        on.go(to: goal.isDark ? [goal.thing].compactMap { $0 } : nil, by: seconds)
        rings.removeAll { now - $0.began > 1.6 }
        let to = goal.thing?.frame ?? stands, isLit = goal.isDark && !to.isNull, part = 1 - exp(-seconds * 5)
        if isLit {
            let from = lamp.share < 0.02 ? (on: CGPoint(x: to.midX, y: to.midY), wide: to.width) : (on: lamp.on, wide: lamp.wide)
            (lamp.on, lamp.wide) = (Show.mix(from.on, CGPoint(x: to.midX, y: to.midY), part), Show.mix(from.wide, to.width, part))
        }
        lamp.share += ((isLit ? 1 : 0) - lamp.share) * part
    }

    /// The dark, and the light in it.
    func dark(at now: Double) -> LightOnNow {
        var dark = on.now
        if now - blinks < 0.12 { for at in dark.lit.indices { dark.lit[at].share *= 0.5 } }
        return dark
    }

    /// The lamp and the rings there are on this screen, to lie over the dark.
    func picture(on screen: CGRect, at now: Double) -> ShowNow {
        let stage = ShowStage(size: screen.size, pointer: .zero)
        func here(_ at: CGPoint) -> CGPoint { CGPoint(x: at.x - screen.minX, y: at.y - screen.minY) }
        var light = Show.LightNow()
        if !isCalm, screen.contains(lamp.on) {
            // It hangs over the screen, a little to the side of what it shines on.
            light.on = here(lamp.on)
            light.lamp = CGPoint(x: light.on.x + (screen.width / 2 - light.on.x) * 0.4, y: -60 * stage.unit)
            light.wide = lamp.wide * 0.6 / stage.unit + 40
            light.beam = look.beam * lamp.share * on.now.share
        }
        var picture = ShowNow(light, alive: isCalm ? 0 : now.truncatingRemainder(dividingBy: 3600), on: stage)
        picture.rings = rings.map { ring in
            let part = min((now - ring.began) / 1.4, 1)
            return (here(ring.from), ring.far * ShowEase.out(part), ring.strong * (1 - part))
        }
        return picture
    }
}

/// The dark round what a tour shows, and what stands in it. It lies over every screen, and every click goes through it, but for the
/// answers under the words.
@MainActor final class TourStage: NSObject {
    private let guide: TourGuide
    private let drawer = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal"))
    private let sound: ShowSound
    /// What xdive's cursor draws to show how: the same ink and the same ring as the person's, in its own colour.
    private let hand = HandMarks()
    private var light: TourLight
    private var floors: [DarkScreen]
    /// The words can be pressed, so they have a window of their own, as big as their place.
    private lazy var words: ShowPanel = {
        let panel = ShowPanel(contentRect: .zero, floatingLevel: ShowTheatre.below, resizable: false)
        (panel.contentView, panel.allowsBecomingKey) = (ClickThroughHostingView(rootView: TourWordsView(guide: guide)), false)
        return panel
    }()
    private var frames: CADisplayLink?
    private var last = 0.0, bells = 0, wasDark = false, isOver = false

    /// `dark`: the screens the first minute leaves in the dark. It goes on with them.
    init(_ guide: TourGuide, in dark: [DarkScreen] = [], isCalm: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        (self.guide, floors, light) = (guide, dark, TourLight(guide.look, isCalm: isCalm, isDark: !dark.isEmpty))
        sound = ShowSound(isOn: UserDefaults.standard.object(forKey: ShowTheatre.soundKey) as? Bool ?? true) { Bundle.xdiveApp.url(forResource: "show-\($0.rawValue)", withExtension: "m4a") }
        super.init()
        guide.onPress = { [weak self] at in
            self?.sound.ring(.key)
            self?.light.ring(from: at, far: 170, strong: 0.7, at: CACurrentMediaTime())
        }
        guide.onDone = { [weak self] at in
            guard let self else { return }
            sound.ring(bells % (ShowSound.Bell.last.rawValue + 1))
            bells += 1
            light.ring(from: at, far: 900, strong: 0.55, at: CACurrentMediaTime())
        }
        guide.onCircle = { [weak self] one in
            guard let self else { return }
            hand.shows(one?.thing)
            // Without motion the ring is there at once.
            if let one, light.isCalm { for (at, point) in one.way.enumerated() { go(round: point, at: CACurrentMediaTime() + Double(at) * 0.02) } }
        }
    }

    /// Its tip is here now. When the ring snaps shut, that is heard.
    private func go(round tip: CGPoint, at now: Double) {
        let had = hand.rings.count
        hand.step(pointer: tip, pressed: false, isOpen: false, now: now)
        if hand.rings.count > had { sound.ring(.key) }
    }

    func begin() {
        sound.play(.under, at: CACurrentMediaTime() + 0.2, again: true, level: 0)
        raise()
        NotificationCenter.default.addObserver(self, selector: #selector(raise), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// One floor for each screen. A screen can come or go in between, and on those that stay it stays dark.
    @objc private func raise() {
        let screens = NSScreen.screens, had = floors
        floors = screens.map { screen in
            guard var one = had.first(where: { $0.fits(screen) }) else { return DarkScreen(screen, drawer, level: ShowTheatre.below) }
            one.screen = screen
            return one
        }
        had.filter { one in !floors.contains { $0.panel === one.panel } }.forEach { $0.panel.orderOut(nil) }
        frames?.invalidate()
        for one in floors {
            (one.panel.ignoresMouseEvents, one.panel.allowsBecomingKey, one.panel.onCancel) = (true, false, nil)
            one.floor.layer?.backgroundColor = nil
            one.floor.front = NSHostingView(rootView: TourFloorView(guide: guide, hand: hand, screen: one.frame))
        }
        hand.screens = screens.map { OwnControls.shared($0.visibleFrame) }
        let link = floors.first?.screen.displayLink(target: self, selector: #selector(frame(_:)))
        link?.add(to: .main, forMode: .common)
        (frames, last) = (link, 0)
    }

    /// It is dark now, so what speaks has to lie over that.
    var isDark: Bool { !light.isGone }

    /// Each time the guide has looked: with nothing to draw, nothing is drawn.
    func wake() { if guide.light.isDark { frames?.isPaused = false } }

    @objc private func frame(_ link: CADisplayLink) {
        let now = link.targetTimestamp, passed = last == 0 ? link.duration : min(max(now - last, 0), 0.1), goal = guide.light
        last = now
        light.go(to: goal, stands: guide.stage.places.lit, by: passed, at: now)
        if goal.isDark != wasDark {
            wasDark = goal.isDark
            sound.bring(.under, to: wasDark ? Float(guide.look.music) : 0.02, over: 1.5)
        }
        sound.go(by: passed)
        go(round: guide.pointer.glide.current, at: now)
        for one in floors {
            guard !light.isGone else { one.panel.orderOut(nil); continue }
            if !one.panel.isVisible { one.panel.orderFrontRegardless() }
            one.floor.dark.show(light.dark(at: now), in: one.frame, atLeast: guide.look.dark)
            drawer?.draw(light.picture(on: one.frame, at: now), on: one.floor.paper, scale: one.floor.paper.contentsScale, above: one.screen.maximumExtendedDynamicRangeColorComponentValue)
        }
        // Over the dark, which has just come to the front, and under its cursor.
        let place = OwnControls.shared(guide.stage.places.page)
        if words.frame != place { words.setFrame(place, display: true) }
        if light.isGone { words.orderOut(nil) } else if !words.isVisible { words.orderFrontRegardless() }
        if light.isGone, !goal.isDark {
            hand.clear()
            link.isPaused = true
            if isOver { close() }
        }
    }

    /// The lights go up, and the last bell may ring out.
    func end() {
        isOver = true
        sound.ring(.flies)
        // It never began, and the dark it was given goes all the same.
        guard let frames else { return DarkScreen.rise(floors) }
        frames.isPaused = false
    }

    private func close() {
        frames?.invalidate()
        frames = nil
        NotificationCenter.default.removeObserver(self)
        floors.forEach { $0.panel.orderOut(nil) }
        floors = []
        words.orderOut(nil)
        sound.rest(over: 1)
    }
}

// MARK: - What is to be seen

/// Big words on the stage, with the answers under them: the steps and every tour speak like this. The old ones are gone before the new
/// ones rise, so two lines never stand in one place.
struct StageWords: View {
    let words: BigQuestionWords, unit: CGFloat
    var isBusy = false, isStill = false
    let answer: (BigQuestionAnswer) -> Void

    static let comes = AnyTransition.asymmetric(insertion: .opacity.animation(.smooth(duration: 0.3).delay(0.14)), removal: .opacity.animation(.easeOut(duration: 0.14)))

    var body: some View {
        let _ = ShowType.isHere  // brings the letters of the titles
        BigQuestion(words, in: .stage(unit: max(unit, 0.72)), isBusy: isBusy, isStill: isStill, answer: answer)
    }
}

/// What a tour says in the dark, on its `page`.
struct TourWordsView: View {
    @ObservedObject var guide: TourGuide
    var isStill = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if let says = guide.stage.says {
                StageWords(words: BigQuestionWords(says.title, text: says.text, note: says.note, press: says.press, later: says.later), unit: guide.stage.places.unit, isStill: isStill) {
                    $0 == .press ? guide.press() : guide.stop()
                }
                .id(says.id).transition(StageWords.comes)
            }
        }
        .padding(guide.stage.places.glow)
        .animation(isStill ? nil : .smooth(duration: 0.45), value: guide.stage.says)
        .environment(\.macLook, .stage)
        .onChange(of: guide.stage.says?.id) {
            guard let says = guide.stage.says else { return }
            AccessibilityNotification.Announcement([says.title, says.text].compactMap { $0 }.joined(separator: " ")).post()
        }
    }
}

/// What lies on the floor of one screen: what xdive draws, in the same ink and with the same ring as the person's own hand, and the keys
/// it holds, big enough for the back row.
struct TourFloorView: View {
    @ObservedObject var guide: TourGuide
    let hand: HandMarks, screen: CGRect

    var body: some View {
        let stage = guide.stage, row = stage.places.row
        ZStack(alignment: .topLeading) {
            HandMarksView(hand: hand, screen: screen, colour: MacLook.current.colour(guide.pointer.look.colour, scheme: .light))
            if !stage.keys.isEmpty, screen.contains(CGPoint(x: row.midX, y: row.midY)) {
                HStack(spacing: 8 * stage.places.unit) { ForEach(stage.keys, id: \.self) { Keycap(text: $0, lit: stage.down.contains($0), raised: true, size: guide.look.keys * stage.places.unit) } }
                    .position(x: row.midX - screen.minX, y: row.midY - screen.minY)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.3), value: stage.keys)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }
}
