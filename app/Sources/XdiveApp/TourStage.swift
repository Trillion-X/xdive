import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// The light of a tour: dark and soft everywhere, and one light on a thing that goes on to the next (`LightOn`). A lamp hangs over it, and
/// what is pressed sends out a ring. Places are in the points all screens share.
struct TourLight {
    private struct Ring { var from: CGPoint, began: Double, far: CGFloat, strong: Double }

    let look: TourLook
    /// Reduce Motion: it is there or it isn't, and nothing in it moves. What was pressed blinks once instead of a ring.
    let isCalm: Bool
    private var on: LightOnMotion
    private var rings: [Ring] = [], blinks = -1.0

    init(_ look: TourLook, isCalm: Bool) { (self.look, self.isCalm, on) = (look, isCalm, LightOnMotion(MacLook.current.rows(), isCalm: isCalm)) }

    /// Nothing is left of it to see.
    var isGone: Bool { on.isGone && rings.isEmpty }

    mutating func ring(from: CGPoint, far: CGFloat, strong: Double, at now: Double) {
        if isCalm { blinks = now } else { rings.append(Ring(from: from, began: now, far: far, strong: strong)) }
    }

    mutating func go(to goal: TourGuide.Light, by seconds: Double, at now: Double) {
        on.go(to: goal.isDark ? [goal.thing].compactMap { $0 } : nil, by: seconds)
        rings.removeAll { now - $0.began > 1.6 }
    }

    /// The dark, and the light in it.
    func dark(at now: Double) -> LightOnNow {
        var dark = on.now
        if now - blinks < 0.12 { for at in dark.lit.indices { dark.lit[at].share *= 0.5 } }
        return dark
    }

    /// The lamp and the rings there are on this screen, to lie over the dark.
    func picture(on screen: CGRect, at now: Double) -> ShowNow {
        let stage = ShowStage(size: screen.size, pointer: .zero), dark = on.now
        func here(_ at: CGPoint) -> CGPoint { CGPoint(x: at.x - screen.minX, y: at.y - screen.minY) }
        var light = Show.LightNow()
        if !isCalm, let lit = dark.lit.last, lit.frame.intersects(screen) {
            // It hangs over the screen, a little to the side of what it shines on.
            light.on = here(CGPoint(x: lit.frame.midX, y: lit.frame.midY))
            light.lamp = CGPoint(x: light.on.x + (screen.width / 2 - light.on.x) * 0.4, y: -60 * stage.unit)
            light.wide = lit.frame.width * 0.6 / stage.unit + 40
            light.beam = look.beam * lit.share * dark.share
        }
        var picture = ShowNow(light, alive: isCalm ? 0 : now.truncatingRemainder(dividingBy: 3600), on: stage)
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
    /// What xdive's cursor draws to show how: the same ink and the same ring as the person's, in its own colour.
    private let hand = HandMarks()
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

    /// One floor for each screen. A screen can come or go in between.
    @objc private func raise() {
        frames?.invalidate()
        floors.forEach { $0.panel.orderOut(nil) }
        floors = NSScreen.screens.map { screen in
            let panel = ShowPanel(contentRect: screen.frame, floatingLevel: ShowTheatre.below, resizable: false), floor = ShowFloor(on: screen, drawer)
            panel.setFrame(screen.frame, display: false)
            (panel.contentView, panel.ignoresMouseEvents, panel.allowsBecomingKey) = (floor, true, false)
            let ink = NSHostingView(rootView: HandMarksView(hand: hand, screen: OwnControls.shared(screen.frame), colour: MacLook.current.colour(guide.pointer.look.colour, scheme: .light)))
            (ink.frame, ink.autoresizingMask) = (floor.bounds, [.width, .height])
            floor.addSubview(ink)
            return (panel, floor, screen)
        }
        hand.screens = NSScreen.screens.map { OwnControls.shared($0.visibleFrame) }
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
        go(round: guide.pointer.glide.current, at: now)
        for (panel, floor, screen) in floors {
            guard !light.isGone else { panel.orderOut(nil); continue }
            if !panel.isVisible { panel.orderFrontRegardless() }
            let frame = OwnControls.shared(screen.frame)
            floor.dark.show(light.dark(at: now), in: frame)
            drawer?.draw(light.picture(on: frame, at: now), on: floor.paper, scale: floor.paper.contentsScale, above: screen.maximumExtendedDynamicRangeColorComponentValue)
        }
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
