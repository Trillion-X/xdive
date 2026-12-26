import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// What stands on the stage at this moment. While the film plays the clock sets it once a frame.
@MainActor final class ShowModel: ObservableObject {
    @Published var now: ShowNow
    @Published var part = ShowClock.Part.plays
    @Published var hasSound: Bool

    init(now: ShowNow, hasSound: Bool) { (self.now, self.hasSound) = (now, hasSound) }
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
    private let floor: ShowFloor
    /// The other screens, which go dark with it.
    private var others: [(floor: ShowFloor, frame: CGRect)] = []
    private let screen: NSScreen
    /// The screen it plays on.
    var display: CGDirectDisplayID? { (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }
    /// That screen is still there, and as big as it was.
    var hasItsScreen: Bool { display.flatMap(Displays.screen)?.frame.size == stage.size }
    /// The film plays, or waits for a click.
    var isFilm: Bool { steps == nil }
    private var stage: ShowStage
    private var clock: ShowClock
    private var windows: [ShowPanel] = []
    private var frames: CADisplayLink?
    private var last = 0.0
    /// Before the film: since when its first picture stands there, and how many came in time one after another.
    private var warms: (since: Double, row: Int)?
    private var words: Show.Words?
    /// The light of the steps, once the film is over.
    private var steps: StepsLight?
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
        floor = ShowFloor(on: screen, light)
        sound = ShowSound(isOn: hasSound) { Bundle.xdiveApp.url(forResource: "show-\($0.rawValue)", withExtension: "m4a") }
        clock = ShowClock(show, began: .infinity)
        model = ShowModel(now: ShowNow(show, at: 0, on: stage, name: name), hasSound: hasSound)
        super.init()
        if !ShowType.isHere { NSLog("show: its letters are missing") }
        light?.hang(ShowDesks.pictures(show, stage: stage, wallpaper: desktop.wallpaper, windows: desktop.windows, isDark: desktop.isDark))
        guide.stage = CGRect(origin: corner, size: stage.size)
        guide.onDone = { [weak self] in self?.happened($0, $1) }
        guide.onAllow = { [weak self] in self?.allowed($0) }
        guide.onReady = { [weak self] in self?.rise() }
        raise()
    }

    // MARK: The house

    /// The film lies over everything. During the steps macOS and the real cursors of the AIs lie over the stage.
    static let film = NSWindow.Level(NSWindow.Level.screenSaver.rawValue + 2), below = NSWindow.Level(NSWindow.Level.screenSaver.rawValue - 2)

    private func raise() {
        for one in [screen] + NSScreen.screens.filter({ $0 != screen }) {
            let window = ShowPanel(contentRect: one.frame, floatingLevel: Self.film, resizable: false)
            window.setFrame(one.frame, display: false)
            if one == screen {
                let front = NSHostingView(rootView: ShowFront(show: show, faces: .shipped, model: model, guide: guide, places: places, press: { [weak self] in self?.press() }, listen: { [weak self] in self?.listen() }))
                front.frame = floor.bounds
                front.autoresizingMask = [.width, .height]
                floor.addSubview(front)
                window.contentView = floor
                window.onPress = { [weak self] in self?.press() }
            } else {
                let other = ShowFloor(on: one, nil)
                others.append((other, OwnControls.shared(one.frame)))
                (window.contentView, window.ignoresMouseEvents) = (other, true)
            }
            windows.append(window)
        }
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
        windows.dropFirst().forEach { $0.orderFrontRegardless() }
        NSApp.activate()
        windows.first?.makeKeyAndOrderFront(nil)
        let link = windows.first?.contentView?.displayLink(target: self, selector: #selector(frame(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link?.add(to: .main, forMode: .common)
        frames = link
    }

    /// A click, Return, Space or Esc: first it goes to where the film waits for them, then on.
    private func press() {
        let now = CACurrentMediaTime()
        guard clock.press(at: now) else { return }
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

    @objc private func frame(_ link: CADisplayLink) {
        let now = link.targetTimestamp - sound.late, passed = last == 0 ? link.duration : min(max(now - last, 0), 0.1)
        sound.go(by: passed)
        begins(passed)
        let picture = steps == nil ? film(at: now, passed) : step(at: now, passed)
        last = now
        if let light { light.draw(picture, on: floor.paper, scale: floor.paper.contentsScale, above: screen.maximumExtendedDynamicRangeColorComponentValue) } else {
            // A Mac without a graphics card, like one inside another computer: dark all the same, so that every word can be read.
            floor.layer?.backgroundColor = CGColor(gray: 0, alpha: picture.light.dark)
        }
        if let steps { floor.dark.show(steps.soft, in: CGRect(origin: corner, size: stage.size), atLeast: steps.light.dark, shade: steps.shade) }
        for other in others {
            other.floor.layer?.backgroundColor = CGColor(gray: 0, alpha: picture.light.dark)
            if let steps { other.floor.dark.show(steps.soft, in: other.frame, atLeast: steps.light.dark, shade: steps.shade) }
        }
        if let ends = steps?.ends, now > ends { end() }
    }

    // MARK: The film

    private func film(at now: Double, _ passed: Double) -> ShowNow {
        let time = clock.time(at: now), part = clock.part(at: now), before = last == 0 ? 0 : clock.time(at: last)
        // The lamp looks for the person's own pointer, and at the end everybody gathers where it is then.
        if time < show.metal.at || (time >= show.hall.home && before < show.hall.home) || clock.veil(at: now) > 0.95 {
            let at = Self.pointer(on: screen), part = last == 0 ? 1 : 1 - exp(-passed * 14)
            stage.pointer = time < show.metal.at ? Show.mix(stage.pointer, at, part) : at
        } else if time < show.hall.home {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        if part != model.part {
            model.part = part
            if part == .waits {
                sound.play(.waits, at: now, again: true, level: 0)
                sound.bring(.waits, to: 1, over: 2)
            }
        }
        var veil = clock.veil(at: now), shown = time
        if isCalm { (shown, veil) = show.still(at: time, veil: veil) }
        var picture = ShowNow(show, at: shown, alive: isCalm ? shown : clock.alive(at: now), on: stage, name: model.now.name)
        picture.dim(by: veil)
        model.now = picture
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
        guard steps == nil, let window = windows.first else { return }
        steps = StepsLight(after: rest(at: now), isLit: isLit, isCalm: isCalm)
        model.part = .isOver
        // From here on the keys are for what stands there. Esc is "later".
        window.onPress = nil
        window.onCancel = { [weak self] in self?.guide.goOn() }
        windows.forEach { $0.level = Self.below }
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
        steps?.go(to: .init(guide, after: picture, show, places, at: isCalm ? StepsPlaces.still : Date.timeIntervalSinceReferenceDate, onStage: onStage), at: now, by: passed, home: home, unit: stage.unit)
        steps?.paint(&picture, at: now)
        // What macOS puts there is theirs to click, and an AI that speaks is heard over the music.
        let isAsked = !guide.macWindows.isEmpty, speaks = guide.speaks != nil || guide.world.somebody?.isSpeaking == true
        if let window = windows.first, window.ignoresMouseEvents != isAsked { window.ignoresMouseEvents = isAsked }
        if steps?.rises == nil { bring(under: speaks ? guide.look.music.voice : guide.look.music.alone, over: 0.8) }
        if guide.card?.id != lastCard {
            // Back from Settings, or from an answer: the keys are the stage's again.
            if guide.card?.isOnStage == true, !guide.world.isWriting { NSApp.activate(); windows.first?.makeKey() }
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
        guard beat == .eyes else { return sound.ring(ShowSound.Bell.key.rawValue, after: isCalm ? 0 : StepsHands.quick) }
        sound.ring(.lamp)
        if let at = steps?.light.on { steps?.ring(from: at, far: 1500 * stage.unit, strong: 0.6, at: CACurrentMediaTime()) }
    }

    /// A step is done, or an app is in: a bell higher than the last, and a ring of light from where it was.
    private func happened(_ beat: FirstMinute.Beat, _ app: String?) {
        let now = CACurrentMediaTime(), all = places.apps(guide.apps.map(\.name)).tips
        sound.ring(bells % (ShowSound.Bell.last.rawValue + 1))
        bells += 1
        if let app, let at = guide.apps.firstIndex(where: { $0.id == app }) { steps?.ring(from: all[at], far: 420 * stage.unit, strong: 0.5, at: now) } else {
            steps?.ring(from: guide.somebody.map(onStage).map { CGPoint(x: $0.midX, y: $0.midY) } ?? places.middle, far: 1500 * stage.unit, strong: 0.75, at: now)
        }
    }

    /// The lights go up like daybreak.
    private func rise() {
        steps?.rise(at: CACurrentMediaTime(), intoTour: guide.minute.beat == .round)
        sound.ring(.flies)
        windows.first?.ignoresMouseEvents = true
    }

    /// It is over. Before it is day, only when somebody asks for the first minute anew.
    func end() {
        let (windows, sound, onEnd, intoTour) = (windows, sound, onEnd, steps?.rises?.intoTour == true)
        frames?.invalidate()
        frames = nil
        // Its last card comes by day. That is heard too, and so is its way home.
        (guide.onLast, guide.onHome) = ({ sound.ring(.last) }, { sound.ring(.flies) })
        guide.stage = nil
        self.windows = []
        NSAnimationContext.runAnimationGroup { context in
            // The dark of a tour comes up under this one, so it never gets light in between.
            (context.duration, context.timingFunction) = intoTour ? (1.2, CAMediaTimingFunction(name: .easeIn)) : (0.4, nil)
            windows.forEach { $0.animator().alphaValue = 0 }
        } completionHandler: {
            MainActor.assumeIsolated { windows.forEach { $0.orderOut(nil) } }
        }
        sound.rest(over: 5)  // the last chord may ring out
        onEnd?()
    }
}

/// The whole of one screen: the dark with the light on one thing (`LightOn`), and over it the paper the lamp and the rings are drawn on.
final class ShowFloor: NSView {
    let dark = LightOnView(), paper = CAMetalLayer()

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
        if InjectedInput.isOurs(event.cgEvent) { return }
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
    let faces: ShowFaces
    @ObservedObject var model: ShowModel
    let guide: FirstMinuteGuide
    let places: StepsPlaces
    let press: () -> Void
    let listen: () -> Void

    var body: some View {
        let now = model.now, unit = now.stage.unit, button = show.button, ready = Show.shown(button, at: now.time), isFilm = model.part != .isOver
        ZStack(alignment: .topLeading) {
            if isFilm {
                // Everywhere is the button.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: press).accessibilityHidden(true)
                ShowPicture(show: show, now: now, faces: faces).opacity(1 - now.veil)
                if ready > 0 {
                    IconButton(name: button.say, title: button.say, variant: .primary, action: press)
                        .opacity(ready).offset(y: (1 - ShowEase.out(ready)) * 14 * unit)
                        .position(x: now.stage.size.width / 2, y: (button.y + (now.stage.isLow ? -0.6 : 0)) * now.stage.size.height)
                }
            } else {
                StepsView(guide: guide, places: places)
            }
            HStack(spacing: 14) {
                IconButton(name: model.hasSound ? "Turn the sound off" : "Turn the sound on", symbol: model.hasSound ? "speaker.wave.2.fill" : "speaker.slash.fill", variant: .subtle, action: listen)
                if model.part == .plays { IconButton(name: "Skip", title: "Skip", shortcut: "esc", variant: .subtle, action: press) }
                if !isFilm { IconButton(name: "Finish this later", symbol: "xmark", variant: .subtle, action: guide.leave) }
            }
            .opacity(isFilm ? min(max((now.alive - 2.5) / 0.8, 0), 0.75) : 0.75)
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .environment(\.macLook, .stage)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }
}
