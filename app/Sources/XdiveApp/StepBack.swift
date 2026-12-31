import AppKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// Every number of the room, and what it means: `step-back.json`.
struct StepBackLook: LookRows {
    static var key: String { "step-back" }

    struct Keys: Codable { var settles, peeks, points: Double }
    struct Flight: Codable { var response, damping: Double }
    struct Shade: Codable { var light, dark: Double }
    struct Light: Codable { var soft, grey, colour: Double; var shade: Shade }
    struct Visit: Codable { var edge, foot: Double }
    struct Lift: Codable { var points, size, over: Double }
    struct Faces: Codable { var size, row: Double; var most: Int }
    struct Care: Codable { var edge, fps: Int }
    struct Pictures: Codable { var near, far: Care }

    var keys: Keys
    var room: RoomPlan.Numbers
    var flight: Flight
    var corner, cursor, waits: Double
    var light: Light
    var visit: Visit
    var lift: Lift
    var faces: Faces
    var pictures: Pictures
}

// MARK: - Where you are

/// You step back from your screen and see everybody: your own screens in the middle, your friends and the AIs around them. The way
/// to somebody and the way home are one camera in one room, and a window goes to somebody by your own hand. Everything it shows is
/// there already; it asks no AI for anything.
@MainActor
final class StepBack: ObservableObject {
    enum Place: Equatable {
        /// So near your own screen that it is all you see.
        case home
        case room
        /// At somebody's picture, by its id.
        case with(String)
    }

    /// Somebody your pointer is on.
    enum Somebody: Equatable {
        case picture(String)
        case face(ActorSeen, CGRect)
    }

    @Published private(set) var place = Place.home
    /// The camera stands still.
    @Published private(set) var hasArrived = true
    /// Nothing is seen for a moment: with Reduce Motion one place fades into the next, and nothing flies.
    @Published private(set) var isBetween = false
    /// You came by a button and never by the keys: the room shows you which ones.
    @Published private(set) var showsKeys = false
    /// The light your own screen throws into the room.
    @Published private(set) var light: CGImage?
    /// The window of yours your pointer is on: you can take it, or go home to it.
    @Published private(set) var over: Stands?
    @Published private(set) var held: Held?
    @Published private(set) var landing: Landing?
    var under: Somebody?
    /// Opens the list of AIs to add. Without it the empty room has no button.
    var addAnAI: (() -> Void)?
    /// Where each face is.
    var faces: [String: CGRect] = [:]

    let desktops: SurfaceViewerController
    let screens: OwnScreens
    let look: StepBackLook
    let overlay: OverlayController
    private let window: SurfaceViewerWindowController?
    /// Without it a window stays where it is. Updated live when AI desktops are toggled on or off.
    private(set) var handOver: HandOver?
    private let places: any SurfacePlaces
    private let mover: any WindowMover
    private let mine: () -> [OwnScreen]
    private let pointer: () -> CGPoint
    private let store: UserDefaults
    private var key: StepBackKey
    private var pointerWas = CGPoint.zero
    private(set) var isOpen = false
    /// Its picture lies over your screen.
    private(set) var isShown = false
    private var flight = 0
    private var pullsNothing = false
    private var windows: (at: Double, all: [PlacedWindow]) = (0, [])
    private var panel: StepBackPanel?
    private static let knowsKeys = "knowsStepBackKeys"
    static let keys = Shortcut.modifierOnly([.control, .option, .cmd])

    /// `window`: where the AIs' desktops are shown otherwise. Without it nothing is put on the screen, and `desktops` says who is here.
    init(window: SurfaceViewerWindowController?, desktops: SurfaceViewerController, overlay: OverlayController, handOver: HandOver? = nil, screens: OwnScreens? = nil,
         places: any SurfacePlaces = ScreenPlaces(), mover: any WindowMover = AXWindowMover(),
         mine: @escaping () -> [OwnScreen] = StepBack.yourScreens, pointer: @escaping () -> CGPoint = { Displays.pointer },
         look: StepBackLook = MacLook.current.rows(), store: UserDefaults = .standard) {
        (self.window, self.desktops, self.overlay, self.handOver, self.screens) = (window, desktops, overlay, handOver, screens ?? OwnScreens())
        (self.places, self.mover, self.mine, self.pointer, self.look, self.store) = (places, mover, mine, pointer, look, store)
        key = StepBackKey(settles: look.keys.settles, peeks: look.keys.peeks)
    }

    /// Updates `handOver` live when AI desktops are toggled on or off without restarting.
    func setHandOver(_ next: HandOver?) {
        handOver = next
        if next == nil, held != nil {
            putBack()
        }
    }

    nonisolated static func yourScreens() -> [OwnScreen] {
        MainActor.assumeIsolated { Displays.all().map { OwnScreen(id: $0.id, frame: CGRect(x: $0.x, y: $0.y, width: $0.widthPt, height: $0.heightPt)) } }
    }

    // MARK: The keys

    func keysDown() {
        follow(key.press(now: clock))
        later(look.keys.settles) { $0.follow($0.key.wait(now: $0.clock)) }
    }

    /// Let go over somebody, and you are with them. With a window in your hand the room stays until you are done.
    func keysUp() {
        if held != nil { return key.went(home: false) }
        let moved = hypot(pointer().x - pointerWas.x, pointer().y - pointerWas.y)
        if place == .room, let under, moved >= look.keys.points { return go(to: under) }
        follow(key.letGo(now: clock))
    }

    /// They were part of another program's shortcut.
    func keysWereNotForThis() { follow(key.other()) }

    private func follow(_ act: StepBackKey.Act?) {
        switch act {
        case .ready: getReady()
        case .back:
            store.set(true, forKey: Self.knowsKeys)
            stepBack()
        case .home: goHome()
        case .forget: leave()
        case nil: break
        }
    }

    /// Without the keys: from a menu or a button.
    func open() {
        guard !isOpen else { return }
        getReady()
        key.went(home: false)
        showsKeys = !store.bool(forKey: Self.knowsKeys)
        stepBack()
    }

    /// One step: from somebody to the room, from the room home.
    func back() {
        if held != nil {
            putBack()
            pullsNothing = true
        } else if case .with = place {
            desktops.showWall()
            fly(to: .room)
        } else if !desktops.query.isEmpty {
            desktops.query = ""
        } else {
            goHome()
        }
    }

    // MARK: Stepping back, and home

    /// The first picture of your screen is asked for while it isn't clear yet that the keys mean this. Nothing shows.
    private func getReady() {
        guard !isOpen else { return }
        let ofAIs = Set(desktops.desktops.compactMap(\.displayID))
        pointerWas = pointer()
        var mine = self.mine().filter { !ofAIs.contains($0.id) }
        if let here = mine.firstIndex(where: { $0.frame.contains(pointerWas) }) { mine.swapAt(0, here) }
        screens.open(mine, near: (look.pictures.near.edge, look.pictures.near.fps), far: (look.pictures.far.edge, look.pictures.far.fps))
        guard let here = screens.all.first else { return }
        here.onSeen = { [weak self, weak here] in
            guard let self, let here else { return }
            appear()
            let numbers = look.light
            Task { [weak self] in
                let light = await here.light(soft: numbers.soft, grey: numbers.grey)
                withAnimation(Theme.Motion.snappy) { self?.light = light }
            }
        }
    }

    private func stepBack() {
        guard !isOpen, let here = screens.all.first else { return }
        isOpen = true
        window?.stepAside()
        desktops.isRoom = true
        desktops.open(actors: [])
        // An empty screen over yours looks broken, so it waits for the picture, on a busy Mac a little longer.
        if here.isSeen || here.isBlank { return appear() }
        let number = flight
        later(look.waits) { if $0.flight == number { $0.appear() } }
    }

    /// Now your screen's picture lies exactly over your screen, and the camera moves away from it.
    private func appear() {
        guard isOpen, !isShown, let here = screens.all.first else { return }
        isShown = true
        overlay.away = here.frame
        if Theme.Motion.reduce { place = .room }
        show(on: here)
        let number = flight  // on a busy Mac they may have gone home again by then
        later(0.02) { if $0.flight == number, $0.place == .home { $0.fly(to: .room) } }
    }

    /// `to`: a window of yours. It is in front when you are there.
    func goHome(to window: PlacedWindow? = nil) {
        key.went(home: true)
        guard isShown else { return leave() }
        overlay.dismissActorHoverGlance()
        desktops.handBack()
        if let window { Task { [mover] in await mover.bringForward(window) } }
        fly(to: .home) { [weak self] in self?.leave() }
    }

    private func leave() {
        flight += 1
        screens.all.first?.onSeen = nil
        overlay.away = nil
        if isOpen {
            desktops.query = ""
            desktops.isRoom = false
            if window == nil { desktops.stop() } else { window?.comeBack() }
        }
        (isOpen, isShown, place, hasArrived, showsKeys) = (false, false, .home, true, false)
        (under, over, held, landing, faces) = (nil, nil, nil, nil, [:])
        // The cursors are on the screen itself again before the picture goes.
        later(0.03) {
            guard !$0.isOpen else { return }
            $0.panel?.orderOut(nil)
            if $0.panel != nil { OwnWindows.stepBack(from: nil) }
            $0.screens.close()
            $0.light = nil
        }
    }

    // MARK: Going to somebody

    func go(to somebody: Somebody) {
        key.went(home: false)
        switch somebody {
        case .face(let actor, let face): talk(to: actor, at: face)
        case .picture(let id):
            guard let tile = desktops.wallTiles().first(where: { $0.id == id }) else { return }
            desktops.focusTile(tile)
            fly(to: .with(id))
        }
    }

    /// Opens the card to write to them. `face`: where in the room it is.
    func talk(to actor: ActorSeen, at face: CGRect) {
        guard let here = screens.all.first else { return }
        overlay.presentActorHoverGlance(for: actor, anchorRect: face.offsetBy(dx: here.frame.minX, dy: here.frame.minY), expandMessage: true, openPanelWindow: window != nil)
    }

    /// What you do in an AI's picture. The first click or key takes the hands: it waits, and is told when you are gone.
    func touch(_ kind: SurfaceInputEventKind, at spot: CGPoint?, _ more: StepInNSView.More, on tile: SurfaceTile) {
        if !desktops.steppedIn {
            guard kind != .mouseMove else { return }
            desktops.stepIn()
        }
        desktops.input(kind, at: spot, more, on: tile)
    }

    /// A key you press in the room. Escape is one step back, letters look for somebody, Return goes to the first one found. Once you
    /// have the hands in somebody's picture, every key is for it.
    func take(_ event: NSEvent) -> Bool {
        if event.keyCode == Shortcut.escapeKeyCode {
            if desktops.steppedIn { return false }
            back()
            return true
        }
        guard place == .room, event.modifierFlags.isDisjoint(with: [.command, .control]) else { return false }
        let letters = (event.characters ?? "").filter { !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || (0xF700 ... 0xF8FF).contains($0.value) } }
        if event.keyCode == Keys.codes["return"] {
            guard !desktops.query.isEmpty, let first = desktops.wallTiles().first else { return false }
            go(to: .picture(first.id))
        } else if event.keyCode == Keys.codes["delete"] {
            desktops.query = String(desktops.query.dropLast())
        } else if !letters.isEmpty, desktops.query + letters != " " {
            desktops.query += letters
        } else {
            return false
        }
        return true
    }

    // MARK: The camera

    var spring: Animation {
        Theme.Motion.reduce ? .easeOut(duration: Theme.Motion.reducedDuration) : .spring(response: look.flight.response, dampingFraction: look.flight.damping)
    }

    /// How a flight goes, and that it has arrived. Tests say themselves when that is.
    var flies: (Animation, () -> Void, @escaping () -> Void) -> Void = { withAnimation($0, completionCriteria: .logicallyComplete, $1, completion: $2) }

    private func fly(to place: Place, then: @escaping () -> Void = {}) {
        flight += 1
        let number = flight
        (hasArrived, under, over, held, landing) = (false, nil, nil, nil, nil)
        let arrive = { [weak self] in
            guard let self, flight == number else { return }
            hasArrived = true
            then()
        }
        guard Theme.Motion.reduce else { return flies(spring, { self.place = place }, arrive) }
        withAnimation(spring) { isBetween = true } completion: { [weak self] in
            guard let self, flight == number else { return }
            self.place = place
            withAnimation(spring) { self.isBetween = false } completion: { arrive() }
        }
    }

    private func show(on here: OwnScreen) {
        guard window != nil else { return }
        let panel = panel ?? StepBackPanel(room: self)
        self.panel = panel
        panel.setFrame(Displays.screen(for: here.id)?.frame ?? here.frame, display: true)
        panel.appearance = window?.appearance
        panel.orderFrontRegardless()
        panel.makeKey()
        OwnWindows.stepBack(from: here.frame)
    }

    private var clock: Double { ProcessInfo.processInfo.systemUptime }
    private func later(_ seconds: Double, _ what: @escaping (StepBack) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated { if let self { what(self) } }
        }
    }
}

// MARK: - A window in your hand

/// You take a window out of a picture and let it go on somebody: it moves to their desktop, and they are told. Out of an AI's desktop
/// it comes back to your own screen the same way.
extension StepBack {
    /// A window in the room.
    struct Stands: Equatable {
        let window: PlacedWindow
        let place: CGRect
        /// The desktop it stands on. Nil: one of your own screens.
        let desktop: String?
    }

    struct Held {
        let stands: Stands
        let picture: CGImage?
        /// Where you took it, and where your pointer is now.
        let taken: CGPoint
        var pointer: CGPoint
        /// You let go: it goes there, and into the picture there when somebody has it now.
        var goes: CGRect?
        var isGiven = false

        /// Where it is, in this size: under your pointer by the spot you took it at.
        func frame(_ size: Double) -> CGRect {
            let place = stands.place
            return goes ?? CGRect(x: pointer.x - (taken.x - place.minX) * size, y: pointer.y - (taken.y - place.minY) * size, width: place.width * size, height: place.height * size)
        }
    }

    enum Landing: Equatable {
        case mine
        case somebody(HandOverTarget)
    }

    /// The window at this spot of the room, and what the picture shows of it.
    private func find(at spot: CGPoint, in room: RoomNow) -> (stands: Stands, picture: () -> CGImage?)? {
        func stands(in place: CGRect, of world: CGRect, _ windows: [PlacedWindow], desktop: String? = nil) -> (stands: Stands, seen: CGRect)? {
            let camera = RoomCamera(on: world, within: place), there = camera.finds(spot)
            guard let window = windows.first(where: { $0.frame.contains(there) && Self.isAnApp($0.pid) }) else { return nil }
            let seen = window.frame.intersection(world)
            return (Stands(window: window, place: camera.sees(seen), desktop: desktop), seen)
        }
        if let one = room.mine.first(where: { $0.place.contains(spot) }) {
            if clock - windows.at > 0.4 { windows = (clock, places.windows()) }
            return stands(in: one.place, of: one.screen.frame, windows.all).map { found in (found.stands, { one.screen.still(of: found.seen) }) }
        }
        guard let one = room.others.first(where: { $0.place.contains(spot) }), let desktop = one.tile.desktop?.id,
              let world = one.tile.displayID.flatMap(places.frame(displayID:)) else { return nil }
        return stands(in: one.place, of: world, desktops.windows(on: desktop), desktop: desktop).map { found in
            (found.stands, {
                guard let picture = one.tile.picture else { return nil }
                let all = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
                return picture.cropping(to: RoomCamera(on: world, within: all).sees(found.seen).integral.intersection(all))
            })
        }
    }

    /// Another program's helper that lies over the whole screen is no window of yours.
    private static func isAnApp(_ pid: pid_t) -> Bool { NSRunningApplication(processIdentifier: pid).map { $0.activationPolicy == .regular } ?? true }

    func point(at spot: CGPoint?, in room: RoomNow) {
        var now: Stands?
        if place == .room, hasArrived, held == nil, let spot, let it = find(at: spot, in: room)?.stands, it.desktop == nil { now = it }
        if now != over { over = now }
    }

    func pull(from start: CGPoint, to spot: CGPoint, in room: RoomNow) {
        if held == nil {
            guard !pullsNothing, place == .room, hasArrived, handOver != nil else { return }
            guard let found = find(at: start, in: room) else {
                pullsNothing = true
                return
            }
            (over, under) = (nil, nil)
            held = Held(stands: found.stands, picture: found.picture(), taken: start, pointer: start)
        }
        guard held?.goes == nil else { return }
        held?.pointer = spot
        let there = room.landing(at: spot, faces: faces, from: held?.stands.desktop)
        guard there != landing else { return }
        if there != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        withAnimation(Theme.Motion.snappy) { landing = there }
    }

    func letGo(in room: RoomNow) {
        pullsNothing = false
        guard let held, held.goes == nil else { return }
        guard let there = landing else { return putBack() }
        let stands = held.stands
        withAnimation(spring, completionCriteria: .logicallyComplete) {
            self.held?.goes = room.place(for: stands, at: there, faces: faces)
            self.held?.isGiven = true
            landing = nil
        } completion: { [weak self] in self?.held = nil }
        Task { await give(stands, to: there) }
    }

    /// It goes back to where you took it.
    private func putBack() {
        withAnimation(spring, completionCriteria: .logicallyComplete) {
            held?.goes = held?.stands.place
            landing = nil
        } completion: { [weak self] in self?.held = nil }
    }

    private func give(_ it: Stands, to there: Landing) async {
        if let desktop = it.desktop {
            await desktops.takeBack(it.window, from: desktop)
            if let trouble = desktops.lastInputStatus {
                desktops.handOverWords = [.desktop(desktop): trouble]
                try? await Task.sleep(for: .seconds(3))
                (desktops.handOverWords, desktops.lastInputStatus) = ([:], nil)
                return
            }
        }
        if case .somebody(let who) = there, let window = places.windows().first(where: { $0.windowID == it.window.windowID }) { await handOver?.give(window, to: who) }
        windows.at = 0
        panel?.makeKey()
    }
}

/// The window of the room. It lies over everything but your AIs' cursors and cards, and takes your keys without taking the app you
/// work in from you.
final class StepBackPanel: KeyablePanel {
    private weak var room: StepBack?

    convenience init(room: StepBack) {
        self.init(contentRect: .zero, floatingLevel: .popUpMenu, resizable: false)
        self.room = room
        (reDispatchesFirstClickWhenInactive, hasShadow, isReleasedWhenClosed) = (false, false, false)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        setAccessibilityLabel("Everybody")
        setClickThroughContent(ScreenOpener.open("screen:xdive/step-back") { RoomView(room) })
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    override func sendEvent(_ event: NSEvent) {
        if InjectedInput.isOurs(event.cgEvent) { return }  // what an AI clicks is never your choice
        if event.type == .keyDown, room?.take(event) == true { return }
        super.sendEvent(Self.plain(event))
    }

    /// With the keys still down a click has ⌃ in it, and a Mac takes that for a right click.
    static func plain(_ event: NSEvent) -> NSEvent {
        let keys: NSEvent.ModifierFlags = [.control, .option, .command]
        guard [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type), event.modifierFlags.isSuperset(of: keys) else { return event }
        return NSEvent.mouseEvent(
            with: event.type, location: event.locationInWindow, modifierFlags: event.modifierFlags.subtracting(keys), timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: event.pressure
        ) ?? event
    }
}
