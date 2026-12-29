import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// What stands on the stage at this moment. While the film plays the clock sets it once a frame.
@MainActor final class ShowModel: ObservableObject {
    @Published var now: ShowNow
    @Published var trio: Show.TrioNow
    @Published var alive: Double
    @Published var part = ShowClock.Part.plays
    @Published var hasSound: Bool
    /// 0..1 smooth ground daylight shaft strength during steps (starts at 0 on film handoff, yields under `LightOn`).
    @Published var stepDaylight = 0.0
    /// The lights go up: what could be pressed goes.
    @Published var isLeaving = false

    init(now: ShowNow, hasSound: Bool) { (self.now, self.trio, self.alive, self.hasSound) = (now, now.trio, now.alive, hasSound) }
}

/// The theatre of the first minute: the lights of the desktop go out, the film plays on it, and the steps follow on the same stage, over
/// every window of the screen the pointer is on. The other screens go dark with it. When all is said it is day again, and the mark
/// flies to its place in the menu bar. Nothing here asks macOS for anything.
@MainActor final class ShowTheatre: NSObject {
    private let show: Show
    private let light: ShowLight?
    private let sound: ShowSound
    private let model: ShowModel
    private let guide: FirstMinuteGuide
    private let isCalm: Bool
    private let screen: NSScreen
    /// That one first. The others go dark with it.
    private var darks: [DarkScreen] = []
    /// The screen it plays on.
    var display: CGDirectDisplayID? { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }
    /// That screen is still there, and as big as it was.
    var hasItsScreen: Bool { display.flatMap(Displays.screen)?.frame.size == stage.size }
    /// The film plays, or waits for a click.
    var isFilm: Bool { steps == nil }
    private var stage: ShowStage
    private var clock: ShowClock
    private var frames: CADisplayLink?
    private var last = 0.0
    /// Before the film: since when its first picture stands there, and how many came in time one after another.
    private var warms: (since: Double, row: Int)?
    private var words: Show.Words?
    /// The light of the steps, once the film is over.
    private var steps: StepsLight?
    /// One shared `LightOn` spotlight during the film itself so the desktop dims and blurs smoothly outside the active subject.
    private var filmSpot: LightOnMotion
    private var bells = 0
    /// How loud the music under the steps is to be.
    private var under: Double?
    private var lastCard: String?
    /// The film is over, or there was none: the steps begin.
    var onSteps: (() -> Void)?
    /// It is day.
    var onEnd: (() -> Void)?

    static let soundKey = "show.sound"

    /// `isCalm`: Reduce Motion is on. Then the film is a row of pictures that give way to each other.
    init?(name: String, guide: FirstMinuteGuide, isCalm: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        guard let file = Bundle.xdiveClient.file("show.json", in: "mac-look-app"), let data = try? Data(contentsOf: file), let show = try? JSONDecoder().decode(Show.self, from: data),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return nil }
        let desktop = ShowDesktop(of: screen), hasSound = UserDefaults.standard.object(forKey: Self.soundKey) as? Bool ?? true
        stage = ShowStage(size: screen.frame.size, pointer: Self.pointer(on: screen), windows: desktop.windows.map(\.frame))
        (self.show, self.guide, self.screen, self.isCalm) = (show, guide, screen, isCalm)
        light = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal"))
        sound = ShowSound(
            isOn: hasSound,
            findClick: { Bundle.xdiveApp.url(forResource: $0.rawValue, withExtension: "mp3", subdirectory: "living-cursors") }
        ) { Bundle.xdiveApp.url(forResource: "show-\($0.rawValue)", withExtension: "m4a") }
        clock = ShowClock(show, began: .infinity)
        filmSpot = LightOnMotion(MacLook.current.rows(), isCalm: isCalm)
        model = ShowModel(now: ShowNow(show, at: 0, on: stage, name: name), hasSound: hasSound)
        super.init()
        if !ShowType.isHere { NSLog("show: its letters are missing") }
        light?.hang(ShowDesks.pictures(show, stage: stage, wallpaper: desktop.wallpaper, windows: desktop.windows, isDark: desktop.isDark))
        guide.stage = CGRect(origin: corner, size: stage.size)
        guide.onDone = { [weak self] in self?.happened($0, $1) }
        guide.onAllow = { [weak self] in self?.allowed($0) }
        guide.onSign = { [weak self] in self?.sign(of: $0, $1) }
        guide.onReady = { [weak self] in self?.rise() }
        raise()
    }

    // MARK: The house

    /// The film lies over everything. During the steps macOS and the real cursors of the AIs lie over the stage.
    static let film = NSWindow.Level(NSWindow.Level.screenSaver.rawValue + 4), below = NSWindow.Level(NSWindow.Level.screenSaver.rawValue - 2)

    private func raise() {
        darks = ([screen] + NSScreen.screens.filter { $0 != screen }).map { DarkScreen($0, light, level: Self.film) }
        darks[0].floor.front = NSHostingView(rootView: ShowFront(show: show, model: model, guide: guide, places: places, isCalm: isCalm, press: { [weak self] in self?.press() }, listen: { [weak self] in self?.listen() }, tapTrio: { [weak self] in self?.tapTrio() }, pointer: { [weak self] in self.map { Self.pointer(on: $0.screen) } }))
        darks[0].panel.onPress = { [weak self] in self?.press() }
        darks.dropFirst().forEach { $0.panel.ignoresMouseEvents = true }
    }

    private static func pointer(on screen: NSScreen) -> CGPoint {
        let at = NSEvent.mouseLocation
        return CGPoint(x: at.x - screen.frame.minX, y: screen.frame.maxY - at.y)
    }

    /// The stage's corner in the points all screens share.
    private var corner: CGPoint { CGPoint(x: screen.frame.minX, y: Displays.main.heightPt - screen.frame.maxY) }
    private func onStage(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: -corner.x, dy: -corner.y) }
    private var places: StepsPlaces { StepsPlaces(stage: stage) }

    // MARK: How it goes

    /// The film begins when its pictures come steadily: on a Mac that has just opened an app the first ones take longer.
    func play() {
        open()
        sound.wake()
        warms = (CACurrentMediaTime(), 0)
    }

    private func begins(_ passed: Double) {
        guard let since = warms?.since, let row = warms?.row else { return }
        let now = CACurrentMediaTime()
        warms = (since, passed < 0.025 ? row + 1 : 0)
        guard row >= 20 || now - since > 1.5 else { return }
        warms = nil
        clock.begin(at: now + 0.3)
        if !isCalm || model.hasSound { sound.play(.score, at: now + 0.3) }
    }

    /// The steps without the film: it was seen before macOS closed the app. Those that need no stage are said by day.
    func goOn() {
        guard guide.isLit(guide.minute.beat) else {
            onSteps?()
            return end()
        }
        open()
        clock.begin(at: CACurrentMediaTime())
        beginSteps(isLit: false, at: CACurrentMediaTime())
    }

    private func open() {
        darks.dropFirst().forEach { $0.panel.orderFrontRegardless() }
        NSApp.activate()
        darks.first?.panel.makeKeyAndOrderFront(nil)
        let link = darks.first?.floor.displayLink(target: self, selector: #selector(frame(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link?.add(to: .main, forMode: .common)
        frames = link
    }

    /// A click, Return, Space or Esc: first it goes to where the film waits for them, then on.
    private func press() {
        let now = CACurrentMediaTime()
        guard clock.press(at: now) else { return }
        sound.click(.last)
        if clock.clicked != nil {
            sound.play(.comes, at: now)
            sound.bring(.waits, to: 0, over: 0.5)
            sound.bring(.score, to: 0, over: 0.5)
        } else {
            sound.bring(.score, to: 0, over: ShowClock.dark + 0.1)
        }
    }

    private func listen() {
        sound.isOn.toggle()
        model.hasSound = sound.isOn
        UserDefaults.standard.set(sound.isOn, forKey: Self.soundKey)
    }

    /// Hidden delight in StepsView: clicking the three top light-beam cursors makes them playfully swirl and click each other.
    private func tapTrio() {
        let now = CACurrentMediaTime()
        steps?.clickBurst(at: now, unit: stage.unit)
        sound.click(.first)
        sound.click(.second, after: 0.13)
        sound.click(.last, after: 0.28)
    }

    /// Applies the film's `SpotlightNow` through ONE canonical `LightOnMotion` path for both live playback and rendered stills.
    static func applyFilmSpotlight(to picture: inout ShowNow, motion: inout LightOnMotion, corner: CGPoint, by passed: Double) -> (soft: LightOnNow, dark: Double, shade: Double) {
        if let spot = picture.spotlight, spot.blur > 0.002 {
            if let frame = spot.frame, spot.shade > 0.002 {
                let thing = LitThing(frame.offsetBy(dx: corner.x, dy: corner.y), corner: spot.corner)
                motion.go(to: [thing], by: passed)
            } else {
                motion.go(to: [], by: passed)
            }
            var current = motion.now
            current.share = max(picture.light.soft, current.share * spot.blur)
            let dark = picture.light.dark
            let shade = spot.shade
            if shade > 0.002 {
                // Same darkness handoff as `StepsLight.paint`: `LightOnView` supplies the shaped dark + blur around the desktop subject.
                picture.light.dark = max(0, 1 - (1 - dark) / max(1 - current.share * shade * dark, 0.001))
            }
            return (current, dark, shade)
        }
        motion.go(to: picture.light.soft > 0.002 ? [] : nil, by: passed)
        return (LightOnNow(share: picture.light.soft), picture.light.dark, 0)
    }

    @objc private func frame(_ link: CADisplayLink) {
        let now = link.targetTimestamp - sound.late, passed = last == 0 ? link.duration : min(max(now - last, 0), 0.1)
        sound.go(by: passed)
        begins(passed)
        var picture = steps == nil ? film(at: now, passed) : step(at: now, passed)
        last = now
        let soft: LightOnNow
        let dark: Double
        let shade: Double
        if let steps {
            (soft, dark, shade) = (steps.soft, steps.light.dark, steps.shade)
        } else {
            (soft, dark, shade) = Self.applyFilmSpotlight(to: &picture, motion: &filmSpot, corner: corner, by: passed)
        }
        for (at, one) in darks.enumerated() {
            if at == 0, let light { light.draw(picture, on: one.floor.paper, scale: one.floor.paper.contentsScale, above: screen.maximumExtendedDynamicRangeColorComponentValue) } else {
                // The other screens, and a Mac without a graphics card, like one inside another computer: dark all the same, so that every
                // word can be read.
                one.floor.layer?.backgroundColor = CGColor(gray: 0, alpha: dark)
            }
            one.floor.dark.show(soft, in: one.frame, atLeast: dark, shade: shade)
        }
        if let ends = steps?.ends, now > ends { end() }
    }

    // MARK: The film

    private func film(at now: Double, _ passed: Double) -> ShowNow {
        let time = clock.time(at: now), part = clock.part(at: now), before = last == 0 ? 0 : clock.time(at: last)
        // The lamp looks for the person's own pointer, and at the end everybody gathers where it is then.
        if time < show.trio.at || (time >= show.hall.home && before < show.hall.home) || clock.veil(at: now) > 0.95 {
            let at = Self.pointer(on: screen), part = last == 0 ? 1 : 1 - exp(-passed * 14)
            stage.pointer = time < show.trio.at ? Show.mix(stage.pointer, at, part) : at
        }
        // In the room it would stand in front of everybody. When they gather around it, it is there again, beside their name.
        if time >= show.trio.at, before < show.hall.home { NSCursor.setHiddenUntilMouseMoves(time < show.hall.home) }
        if part != model.part {
            model.part = part
            if part == .waits {
                sound.play(.waits, at: now, again: true, level: 0)
                sound.bring(.waits, to: 1, over: 2)
            }
        }
        var veil = clock.veil(at: now), shown = time
        if isCalm { (shown, veil) = show.still(at: time, veil: veil) }
        var picture = ShowNow(show, at: shown, alive: isCalm ? shown : clock.alive(at: now), on: stage, name: model.now.name, isCalm: isCalm, motion: LivingCursorAssets.motion, pointer: isCalm ? nil : Self.pointer(on: screen))
        picture.dim(by: veil)
        picture.waited = clock.waited(at: now)
        model.now = picture
        model.trio = picture.trio
        model.alive = picture.alive
        say(at: time)
        if part == .isOver { beginSteps(isLit: true, at: now) }
        return picture
    }

    /// Somebody who listens to their Mac hears every line of the film as it comes.
    private func say(at time: Double) {
        let line = show.words.last { $0.at <= time && time < $0.until }
        guard line != words else { return }
        words = line
        if let line { AccessibilityNotification.Announcement(line.say).post() }
    }

    // MARK: The steps

    private func beginSteps(isLit: Bool, at now: Double) {
        guard steps == nil, let window = darks.first?.panel else { return }
        steps = StepsLight(after: rest(at: now), isLit: isLit, isCalm: isCalm)
        model.part = .isOver
        // From here on the keys are for what stands there. Esc is "later".
        window.onPress = nil
        window.onCancel = { [weak self] in self?.guide.goOn() }
        darks.forEach { $0.panel.level = Self.below }
        sound.play(.under, at: now + (isLit ? 1.5 : 0.2), again: true, level: 0)
        bring(under: guide.look.music.alone, over: 5)
        onSteps?()
    }

    /// The stage as the film leaves it: dark, with nobody on it and the mark as its lamp.
    private func rest(at now: Double) -> ShowNow { ShowNow(show, at: show.ends, alive: clock.alive(at: now), on: stage, name: "") }

    private func step(at now: Double, _ passed: Double) -> ShowNow {
        var picture = rest(at: now)
        let icon = guide.world.icon.map(onStage), corner = CGPoint(x: stage.size.width - 60, y: 12)
        let home = icon.map { CGPoint(x: $0.midX, y: $0.midY) }.flatMap { CGRect(origin: .zero, size: stage.size).contains($0) ? $0 : nil } ?? corner
        // The last picture is a finished one, also on a Mac that was late with those before it.
        let isLast = steps?.ends.map { now > $0 } ?? false
        steps?.go(to: .init(guide, after: picture, show, places, at: isCalm ? StepsPlaces.still : Date.timeIntervalSinceReferenceDate, onStage: onStage), at: now, by: isLast ? 10 : passed, home: home, unit: stage.unit)
        steps?.paint(&picture, at: now, pointer: isCalm ? nil : Self.pointer(on: screen), motion: LivingCursorAssets.motion)
        model.trio = picture.trio
        model.alive = picture.alive
        model.stepDaylight = steps?.daylight ?? 0
        // What macOS puts there is theirs to click, and once the lights change everything is. An AI that speaks is heard over the music.
        let isTheirs = steps?.rises != nil || !guide.macWindows.isEmpty, speaks = guide.speaks != nil || guide.world.somebody?.isSpeaking == true
        if let window = darks.first?.panel, window.ignoresMouseEvents != isTheirs { window.ignoresMouseEvents = isTheirs }
        if steps?.rises == nil { bring(under: speaks ? guide.look.music.voice : guide.look.music.alone, over: 0.8) }
        if guide.card?.id != lastCard {
            // The three top cursors circle and click each other to initiate each new step.
            if lastCard != nil, guide.card?.isOnStage == true { steps?.clickBurst(at: now, unit: stage.unit) }
            // Back from Settings, or from an answer: the keys are the stage's again.
            if guide.card?.isOnStage == true, !guide.world.isWriting { NSApp.activate(); darks.first?.panel.makeKey() }
            if guide.card?.id == "ready" { sound.play(.ready, at: now) }
            lastCard = guide.card?.id
        }
        return picture
    }

    /// It goes there once, and isn't told again on the way: it would begin anew each time and never arrive as slowly as it should.
    private func bring(under level: Double, over seconds: Double) {
        guard level != under else { return }
        under = level
        sound.bring(.under, to: Float(level), over: seconds)
    }

    /// They said yes, and macOS takes a moment. The light comes in from where the AI looks, or what it wrote is sent.
    private func allowed(_ beat: FirstMinute.Beat) {
        guard beat == .eyes else {
            let bell = bells % (ShowSound.Bell.last.rawValue + 1)
            return Self.answer(on: guide, sound: sound, bell: bell, isCalm: isCalm)
        }
        sound.ring(.lamp)
        if let at = steps?.light.on { steps?.ring(from: at, far: 1500 * stage.unit, strong: 0.6, at: CACurrentMediaTime()) }
    }

    /// Wait here so going on can still silence either bell.
    static func answer(on guide: FirstMinuteGuide, sound: ShowSound, bell: Int, isCalm: Bool) {
        let began = ContinuousClock.now
        guide.duringStep {
            let sent: Double = isCalm ? 0 : StepsHands.quick
            let glad: Double = isCalm ? 0.3 : StepsHands.glad
            try? await Task.sleep(until: began + .seconds(sent), clock: .continuous)
            guard !Task.isCancelled else { return }
            sound.ring(.key)
            try? await Task.sleep(until: began + .seconds(glad), clock: .continuous)
            if !Task.isCancelled { sound.ring(bell, level: 0.7) }
        }
    }

    /// A step is done: a bell higher than the last, a ring of light from where it was, and the 3 top cursors click each other. An app that is in has a tone of its own.
    private func happened(_ beat: FirstMinute.Beat, _ app: String?) {
        let now = CACurrentMediaTime()
        steps?.clickBurst(at: now, unit: stage.unit)
        if let app { return tone(of: app, far: 420, strong: 0.5) }
        sound.ring(bells % (ShowSound.Bell.last.rawValue + 1))
        bells += 1
        steps?.ring(from: guide.somebody.map(onStage).map { CGPoint(x: $0.midX, y: $0.midY) } ?? places.middle, far: 1500 * stage.unit, strong: 0.75, at: now)
    }

    /// The sign of an app lands, is touched, or lies down.
    private func sign(of app: String, _ what: FirstMinuteGuide.Sign) {
        switch what {
        case .lands: tone(of: app, far: 240, strong: 0.3, level: 0.5)
        case .touched: tone(of: app, level: 0.35)
        case .pressed: sound.ring(.key)
        }
    }

    private func tone(of app: String, far: Double = 0, strong: Double = 0, level: Float = 1) {
        guard let at = guide.apps.firstIndex(where: { $0.id == app }) else { return }
        sound.ring(at % (ShowSound.Bell.last.rawValue + 1), level: level)
        bells = max(bells, at + 1)
        if strong > 0 { steps?.ring(from: places.signs(guide.apps.map(\.name))[at].at, far: far * stage.unit, strong: strong, at: CACurrentMediaTime()) }
    }

    /// The lights go up like daybreak.
    private func rise() {
        let tour: TourLook = MacLook.current.rows()
        steps?.rise(at: CACurrentMediaTime(), into: guide.minute.beat == .round ? tour.dark : nil)
        sound.ring(.flies)
        withAnimation(.smooth(duration: 0.4)) { model.isLeaving = true }
    }

    /// It is over. Before it is day, only when somebody asks for the first minute anew.
    func end() {
        let (sound, onEnd) = (sound, onEnd)
        frames?.invalidate()
        frames = nil
        // Its last card comes by day. That is heard too, and so is its way home.
        (guide.onLast, guide.onHome) = ({ sound.ring(.last) }, { sound.ring(.flies) })
        // The tour goes on in this dark. Nobody took it: then it gets light.
        if steps?.rises?.into != nil { (guide.dark, darks) = (darks, []) }
        guide.stage = nil
        DarkScreen.rise(darks + guide.dark)
        (guide.dark, darks) = ([], [])
        sound.rest(over: 5)  // the last chord may ring out
        onEnd?()
    }
}

/// A screen in the dark: its floor, and the window that lays it over everything there. The first minute lays them, and the tour after it goes
/// on with the same ones: with others it was day between the two for a moment, whenever the new ones came later than the old ones went.
@MainActor struct DarkScreen {
    var screen: NSScreen
    let panel: ShowPanel, floor: ShowFloor
    /// In the points all screens share.
    var frame: CGRect { OwnControls.shared(screen.frame) }

    init(_ screen: NSScreen, _ light: ShowLight?, level: NSWindow.Level) {
        (self.screen, floor) = (screen, ShowFloor(on: screen, light))
        panel = ShowPanel(contentRect: screen.frame, floatingLevel: level, resizable: false)
        panel.setFrame(screen.frame, display: false)
        panel.contentView = floor
    }

    /// It lies over this screen as that is now.
    func fits(_ screen: NSScreen) -> Bool { panel.frame == screen.frame && floor.paper.contentsScale == screen.backingScaleFactor }

    /// It gets light on all of them.
    static func rise(_ all: [DarkScreen]) {
        guard !all.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.4
            all.forEach { $0.panel.animator().alphaValue = 0 }
        } completionHandler: {
            MainActor.assumeIsolated { all.forEach { $0.panel.orderOut(nil) } }
        }
    }
}

/// The whole of one screen: the dark with the light on one thing (`LightOn`), and over it the paper the lamp and the rings are drawn on.
final class ShowFloor: NSView {
    let dark = LightOnView(), paper = CAMetalLayer()
    /// What stands on it.
    var front: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            guard let front else { return }
            (front.frame, front.autoresizingMask) = (bounds, [.width, .height])
            addSubview(front)
        }
    }

    @MainActor init(on screen: NSScreen, _ light: ShowLight?) {
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        let scale = screen.backingScaleFactor
        (paper.device, paper.pixelFormat, paper.isOpaque, paper.frame) = (light?.device, ShowLight.onScreen, false, bounds)
        (paper.wantsExtendedDynamicRangeContent, paper.colorspace) = (true, CGColorSpace(name: CGColorSpace.extendedSRGB))
        (paper.contentsScale, paper.drawableSize) = (scale, CGSize(width: frame.width * scale, height: frame.height * scale))
        let page = NSView(frame: bounds)
        page.wantsLayer = true
        page.layer?.addSublayer(paper)
        for one in [dark, page] {
            (one.frame, one.autoresizingMask) = (bounds, [.width, .height])
            addSubview(one)
        }
    }

    required init?(coder: NSCoder) { nil }
}

/// A window of the theatre. It takes the keys and clicks of the person, never those of an AI.
final class ShowPanel: KeyablePanel {
    /// Any key that means "go on" while the film plays.
    var onPress: (() -> Void)?
    var onCancel: (() -> Void)?

    convenience init(contentRect: NSRect, floatingLevel: NSWindow.Level, resizable: Bool) {
        self.init(contentRect: contentRect, floatingLevel: floatingLevel, resizable: resizable, allowsBecomingMain: false)
        (reDispatchesFirstClickWhenInactive, hasShadow, isReleasedWhenClosed) = (false, false, false)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        setAccessibilityLabel("xdive")
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    override func sendEvent(_ event: NSEvent) {
        // The dark of a tour still has the keys from when it was a stage. There is nothing to type in it, and it doesn't beep either.
        if InjectedInput.isOurs(event.cgEvent) || (event.type == .keyDown && !allowsBecomingKey) { return }
        // Esc, Return, Enter and Space.
        if event.type == .keyDown, [53, 36, 76, 49].contains(event.keyCode), let onPress {
            if !event.isARepeat { onPress() }
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// The picture, and what the person can press.
private struct ShowFront: View {
    let show: Show
    @ObservedObject var model: ShowModel
    let guide: FirstMinuteGuide
    let places: StepsPlaces
    let isCalm: Bool
    let press: () -> Void
    let listen: () -> Void
    let tapTrio: () -> Void
    let pointer: () -> CGPoint?

    @ViewState private var chromeHovered = false

    var body: some View {
        let now = model.now, isFilm = model.part != .isOver
        ZStack(alignment: .topLeading) {
            if isFilm {
                // Everywhere is the button.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: press).accessibilityHidden(true)
                ShowPicture(show: show, now: now, onFreePlace: press).opacity(1 - now.veil)
                ShowCue(cue: show.cue, now: now, isCalm: isCalm)
                ShowButton(button: show.button, now: now, press: press)
            } else {
                let stageSize = places.stage.size
                let stepDaylight = model.trio.daylight * model.stepDaylight
                ShowSkyHoleView(layer: .daylightGround, stageSize: stageSize, holeOpen: model.trio.holeOpen, daylight: stepDaylight, lampFactor: model.trio.lampFactor, alive: model.alive, isCalm: isCalm)
                StepsView(guide: guide, places: places, pointer: pointer)
                ShowSkyHoleView(layer: .skyBehind, stageSize: stageSize, holeOpen: model.trio.holeOpen, daylight: stepDaylight, lampFactor: model.trio.lampFactor, alive: model.alive, isCalm: isCalm)
                ShowTrioView(trio: model.trio, stageSize: stageSize, unit: places.stage.unit, isStill: false, onTap: tapTrio)
                ShowSkyHoleView(layer: .edgeInFront, stageSize: stageSize, holeOpen: model.trio.holeOpen, daylight: stepDaylight, lampFactor: model.trio.lampFactor, alive: model.alive, isCalm: isCalm)
            }
            HStack(spacing: 14) {
                IconButton(name: model.hasSound ? "Turn the sound off" : "Turn the sound on", symbol: model.hasSound ? "speaker.wave.2.fill" : "speaker.slash.fill", variant: .subtle, action: listen)
                if model.part == .plays { IconButton(name: "Skip", title: "Skip", shortcut: "esc", variant: .subtle, action: press) }
                if !isFilm { IconButton(name: "Finish this later", symbol: "xmark", variant: .subtle, action: guide.leave) }
            }
            .opacity(model.isLeaving ? 0 : (chromeHovered ? 1.0 : (isFilm ? min(max((now.alive - 2.5) / 0.8, 0), 0.78) : 0.78)))
            .animation(.easeOut(duration: 0.16), value: chromeHovered)
            .onHover { chromeHovered = $0 }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .environment(\.macLook, .stage)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }
}
