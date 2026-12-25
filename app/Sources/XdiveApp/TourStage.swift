import AppKit
import QuartzCore
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

/// The light of a tour: dark everywhere, and one light that closes in on a thing and goes on to the next. Places are in the points all
/// screens share.
struct TourLight {
    private struct Ring { var from: CGPoint, began: Double, far: CGFloat, strong: Double }

    let look: TourLook
    /// Reduce Motion: it is there or it isn't, and nothing in it moves. What was pressed blinks once instead of a ring.
    let isCalm: Bool
    private(set) var dark = 0.0
    private var open: CGRect?, openness = 0.0
    /// Where words stand that mean no thing, and how much light falls on them.
    private var words = CGPoint.zero, pool = 0.0
    private var rings: [Ring] = [], blinks = -1.0

    init(_ look: TourLook, isCalm: Bool) { (self.look, self.isCalm) = (look, isCalm) }

    /// Nothing is left of it to see.
    var isGone: Bool { dark < 0.004 && rings.isEmpty }

    mutating func ring(from: CGPoint, far: CGFloat, strong: Double, at now: Double) {
        if isCalm { blinks = now } else { rings.append(Ring(from: from, began: now, far: far, strong: strong)) }
    }

    mutating func go(to goal: TourGuide.Light, by seconds: Double, at now: Double) {
        let isCalm = isCalm
        func near(_ from: Double, _ to: Double, _ pace: Double) -> Double { isCalm ? to : from + (to - from) * (1 - exp(-seconds * pace)) }
        dark = near(dark, goal.isDark ? look.dark : 0, goal.isDark ? 4.5 : 3)
        if goal.isDark, let thing = goal.thing {
            let to = thing.insetBy(dx: -look.around, dy: -look.around), from = openness < 0.02 ? to.insetBy(dx: -look.from, dy: -look.from) : open ?? to
            open = CGRect(x: near(from.minX, to.minX, 7), y: near(from.minY, to.minY, 7), width: near(from.width, to.width, 7), height: near(from.height, to.height, 7))
            openness = near(openness, 1, 6)
        } else { openness = near(openness, 0, 6) }
        if goal.isDark, let at = goal.words {
            words = pool < 0.02 ? at : CGPoint(x: near(words.x, at.x, 7), y: near(words.y, at.y, 7))
            pool = near(pool, 1, 4)
        } else { pool = near(pool, 0, 5) }
        rings.removeAll { now - $0.began > 1.6 }
    }

    /// What there is of it on this screen.
    func picture(on screen: CGRect, at now: Double) -> ShowNow {
        let stage = ShowStage(size: screen.size, pointer: .zero)
        func here(_ at: CGPoint) -> CGPoint { CGPoint(x: at.x - screen.minX, y: at.y - screen.minY) }
        var light = Show.LightNow()
        light.dark = dark
        let open = open.flatMap { openness > 0.01 && $0.intersects(screen) ? $0.offsetBy(dx: -screen.minX, dy: -screen.minY) : nil }
        if let open {
            // The lamp hangs over the screen, a little to the side of what it shines on.
            light.on = CGPoint(x: open.midX, y: open.midY)
            light.lamp = CGPoint(x: open.midX + (screen.width / 2 - open.midX) * 0.4, y: -60 * stage.unit)
            light.wide = open.width * 0.6 / stage.unit + 40
            if !isCalm { light.beam = look.beam * openness * dark / look.dark }
        } else if pool > 0.01, screen.contains(words) {
            // The card hangs to the right of the arrow and under it.
            light.on = here(CGPoint(x: words.x + 170 * stage.unit, y: words.y + 90 * stage.unit))
            (light.lamp, light.wide, light.pool) = (CGPoint(x: screen.width / 2, y: -60 * stage.unit), look.wide, look.pool * pool)
            if !isCalm { light.beam = look.beam * pool * dark / look.dark }
        }
        var picture = ShowNow(light, alive: isCalm ? 0 : now.truncatingRemainder(dividingBy: 3600), on: stage)
        if let open { picture.opens = [.init(frame: open, corner: min(look.corner, open.height / 2), strong: now - blinks < 0.12 ? 0.3 : openness)] }
        picture.rings = rings.map { ring in
            let part = min((now - ring.began) / 1.4, 1)
            return (here(ring.from), ring.far * ShowEase.out(part), ring.strong * (1 - part))
        }
        return picture
    }
}

/// The dark round what a tour shows. It lies over every screen, and every click goes through it.
@MainActor final class TourStage: NSObject {
    private let guide: TourGuide
    private let drawer = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal"))
    private let sound: ShowSound
    private var light: TourLight
    private var floors: [(panel: ShowPanel, floor: ShowFloor, screen: NSScreen)] = []
    private var frames: CADisplayLink?
    private var last = 0.0, bells = 0, wasDark = false, isOver = false

    init(_ guide: TourGuide, isCalm: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        (self.guide, light) = (guide, TourLight(guide.look, isCalm: isCalm))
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
    }

    func begin() {
        sound.play(.under, at: CACurrentMediaTime() + 0.2, again: true, level: 0)
        raise()
        NotificationCenter.default.addObserver(self, selector: #selector(raise), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// One floor for each screen. A screen can come or go in between.
    @objc private func raise() {
        frames?.invalidate()
        floors.forEach { $0.panel.orderOut(nil) }
        floors = NSScreen.screens.map { screen in
            let panel = ShowPanel(contentRect: screen.frame, floatingLevel: ShowTheatre.below, resizable: false), floor = ShowFloor(on: screen, drawer)
            panel.setFrame(screen.frame, display: false)
            (panel.contentView, panel.ignoresMouseEvents, panel.allowsBecomingKey) = (floor, true, false)
            return (panel, floor, screen)
        }
        let link = (floors.first?.screen ?? NSScreen.main)?.displayLink(target: self, selector: #selector(frame(_:)))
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
        light.go(to: goal, by: passed, at: now)
        if goal.isDark != wasDark {
            wasDark = goal.isDark
            sound.bring(.under, to: wasDark ? Float(guide.look.music) : 0.02, over: 1.5)
        }
        sound.go(by: passed)
        for (panel, floor, screen) in floors {
            guard !light.isGone else { panel.orderOut(nil); continue }
            if !panel.isVisible { panel.orderFrontRegardless() }
            drawer?.draw(light.picture(on: OwnControls.shared(screen.frame), at: now), on: floor.paper, scale: floor.paper.contentsScale, above: screen.maximumExtendedDynamicRangeColorComponentValue)
        }
        if light.isGone, !goal.isDark {
            link.isPaused = true
            if isOver { close() }
        }
    }

    /// The lights go up, and the last bell may ring out.
    func end() {
        isOver = true
        sound.ring(.flies)
        frames?.isPaused = false
    }

    private func close() {
        frames?.invalidate()
        frames = nil
        NotificationCenter.default.removeObserver(self)
        floors.forEach { $0.panel.orderOut(nil) }
        floors = []
        Task { @MainActor [sound] in
            sound.bring(.under, to: 0, over: 1)
            for _ in 0..<30 {
                sound.go(by: 0.1)
                try? await Task.sleep(for: .seconds(0.1))
            }
            sound.end()
        }
    }
}
