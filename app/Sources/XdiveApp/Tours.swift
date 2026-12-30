import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// The person's tours, and the one that runs now. A tour is a row the service keeps: some come with xdive, and any of their AIs can add
/// one (`xdive_tour`).
@MainActor final class Tours: ObservableObject {
    @Published private(set) var all: [Tour] = []
    /// Why one is missing from the list, or didn't begin.
    @Published private(set) var problem: String?
    /// The one that runs.
    @Published private(set) var running: Tour?

    /// What a tour sees and does here. The app gives it.
    var world: (() -> any TourWorld)?
    private let ask: ([String: Any]) async -> [String: Any]?
    private var run: (guide: TourGuide, stage: TourStage, window: GuideWindow, looks: Looks, esc: Hotkey, then: () -> Void)?

    init(ask: @escaping ([String: Any]) async -> [String: Any]?) { self.ask = ask }

    // MARK: The list

    /// The one that shows somebody round who has just come.
    var first: Tour? { all.first(where: \.followsTheFirstMinute) }

    func refresh() async { hear(await ask(["op": "tour"])) }

    /// The whole list, also when somebody has changed it (`tours:changed`).
    func hear(_ said: [String: Any]?) {
        guard let rows = said?["tours"] as? [Any] else { return }
        (all, problem) = (rows.compactMap { Tour.read($0) }, said?["problem"] as? String)
    }

    // MARK: One of them

    /// `window`: somebody else's cursor shows it, and is theirs again when it is over. `dark`: the screens that are dark already.
    func start(_ tour: Tour, with pointer: GuideCursor? = nil, in window: GuideWindow? = nil, dark: [DarkScreen] = [], then: @escaping @MainActor () -> Void = {}) async {
        guard run == nil, let world = world?() else {
            DarkScreen.rise(dark)
            return then()
        }
        let isOwn = pointer == nil, pointer = pointer ?? GuideCursor(on: world), window = window ?? GuideWindow(pointer), guide = TourGuide(world: world, pointer: pointer), stage = TourStage(guide, in: dark)
        // Out of its icon, also when it was only on the stage until now.
        if !pointer.isHere { pointer.begin(now: BuddyModel.now) }
        // Esc ends it wherever the person is. It is theirs again in the same moment.
        let esc = Hotkey(id: 5, keyCode: 53, modifiers: 0, down: { [weak self] in MainActor.assumeIsolated { self?.stop() } }, up: {})
        run = (guide, stage, window, Looks(), esc, then)
        running = tour
        guide.onEnd = { [weak self] in self?.ended(isOwn) }
        if let why = await guide.start(tour) {
            problem = why
            return ended(isOwn)
        }
        guard run?.guide === guide else { return }  // all of it was true already, or they stopped it
        problem = nil
        window.allowsBecomingKey = false
        if isOwn { window.begin() }
        stage.begin()
        run?.looks.begin { [weak self] in self?.look() ?? 1 }
    }

    func stop() { run?.guide.stop() }

    private func look() -> Double {
        guard let run else { return 1 }
        let next = run.guide.look()
        run.stage.wake()
        // The drawing layer lies over everything while the pens are out.
        run.window.lie(run.guide.isDrawing ? .overThePens : run.stage.isDark ? .overTheDark : .byDay)
        return next
    }

    private func ended(_ isOwn: Bool) {
        guard let run else { return }
        (self.run, running) = (nil, nil)
        run.looks.end()
        run.stage.end()
        run.window.allowsBecomingKey = true
        run.window.lie(.byDay)
        if isOwn { run.window.goHome() }
        run.then()
    }
}

/// The person's tours in Settings: also the ones their AIs have made for them, the moment they are there.
struct ToursSection: View {
    @ObservedObject var tours: Tours
    let start: (Tour) -> Void

    var body: some View {
        SettingsSection(title: "Tours") {
            ForEach(tours.all) { tour in
                SettingsRow(title: tour.title, subtitle: tour.by.map { "Made by \($0)" }) {
                    ScreenLookTactileButton(title: "Start", variant: .secondary) { start(tour) }.accessibilityLabel("Start “\(tour.title)”")
                }
            }
            if let problem = tours.problem { SettingsRow(title: problem) { EmptyView() } }
        }
        .task { await tours.refresh() }
    }
}

/// Where things are on this computer.
@MainActor class GroundInApp: GuideGround {
    private let shownIcon: () -> CGRect?
    private let shownPopover: () -> NSWindow?

    init(icon: @escaping () -> CGRect? = { nil }, popover: @escaping () -> NSWindow? = { nil }) { (shownIcon, shownPopover) = (icon, popover) }

    var icon: CGRect? { shownIcon().map(OwnControls.shared) }
    var popover: CGRect? { shownPopover().map { OwnControls.shared($0.frame) } }
    var hand: CGPoint? { Displays.pointer }
    var screens: [GuideScreen] { NSScreen.screens.map { GuideScreen(all: OwnControls.shared($0.frame), free: OwnControls.shared($0.visibleFrame)) } }
}

/// A tour on this computer: where the things of `tour-words.json` are, what presses them, and what is true now.
@MainActor final class TourInApp: GroundInApp, TourWorld {
    private let state: AppState
    private let click: () -> Void, opens: () -> Void
    private let room: () -> StepBack?
    private let flags: () -> NSEvent.ModifierFlags
    private let controls = OwnControls()
    private var opening: Task<Void, Never>?
    private let allowed: LivePermissions
    private let cursorLook: CursorLook = MacLook.current.rows()
    private var found: (target: Tour.Target, control: OwnControls.Control)?
    /// The card of the cursor a step means.
    private var card: LitThing?
    /// xdive itself has opened the room, to show it, and it hasn't closed again yet.
    private(set) var isVisit = false
    /// What was there when the step began, for what counts since then.
    private var before = (wrote: 0, drew: 0, circled: 0, rooms: 0, says: [String: String]())
    private var circled = 0, hadRings = false, rooms = 0, wasInRoom = false, front: pid_t?

    /// `click`: on the icon. `opens`: opens the popover, which holds every screen a tour may point at, some behind one more press.
    init(state: AppState, icon: @escaping () -> CGRect?, click: @escaping () -> Void, popover: @escaping () -> NSWindow?, room: @escaping () -> StepBack?,
         held flags: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }, opens: @escaping () -> Void) {
        (self.state, self.click, self.room, self.flags, self.opens) = (state, click, room, flags, opens)
        allowed = LivePermissions(state.readPermissions)
        super.init(icon: icon, popover: popover)
        controls.read(true)
    }

    deinit {
        let controls = controls, cursors = state.overlay.cursors
        opening?.cancel()
        Task { @MainActor in
            controls.read(false)
            cursors.keep(nil)
        }
    }

    // MARK: What is true

    private var cursors: [LiveCursor] { state.overlay.cursors.shown.filter(\.here) }
    /// The AIs that are in the room. One that waits for you has no cursor to be seen, and hears you all the same.
    private var inTheRoom: [ActorSeen] {
        ActiveActors.strip(from: state.actors).visible.filter { ActiveActors.isOnCall($0) }
    }

    var facts: [String: TourFact] {
        let isCircled = !state.overlay.hand.rings.isEmpty, isInRoom = room()?.isOpen == true
        if hadRings, !isCircled { circled += 1 }  // it was answered, and the ring went
        if isInRoom, !GuideCard.down(held).isEmpty { isVisit = false }  // they hold the keys now, so they are there themselves
        if !isInRoom { (rooms, isVisit) = (rooms + (wasInRoom && !isVisit ? 1 : 0), false) }
        (hadRings, wasInRoom) = (isCircled, isInRoom && (wasInRoom || isRoomThere))  // who lets go before it is there hasn't been in it
        let ais = cursors.filter { $0.whose == nil }, share = state.surfaceShare, mac = allowed.now
        return [
            "open": .screens(OwnControls.open.sorted()),
            "ais_here": .number(Set(ais.map(\.actor.id) + inTheRoom.map(\.id)).count),
            "friends_here": .number(cursors.count - ais.count),
            "link_handed_out": .yes(share.isLive),
            "drawing": .yes(state.overlay.screenLayer.isInteractive),
            "hands": .yes(mac.accessibility),
            "eyes": .yes(mac.screenRecording && state.disclosureAccepted),
            "ears": .yes([.allowed, .notAsked].contains(mac.microphone)),  // macOS asks at the first hold of the keys
            "wrote_to": .number(state.written.times > before.wrote ? state.written.to : 0),
            "answers": .number(ais.filter { one in one.says.map { $0 != before.says[one.id] } ?? false }.count),
            "drew": .number(state.itemsDrawn - before.drew),
            "circled": .number(circled - before.circled),
            "was_in_the_room": .number(rooms - before.rooms),
        ]
    }

    func begins() {
        before = (state.written.times, state.itemsDrawn, circled, rooms, Dictionary(cursors.compactMap { one in one.says.map { (one.id, $0) } }) { $1 })
        (found, front) = (nil, NSWorkspace.shared.frontmostApplication?.processIdentifier)
        state.overlay.cursors.keep(nil)
    }

    var isCovered: Bool {
        NSApp.windows.contains { $0.isVisible && $0.className.contains("Menu") && !$0.className.contains("Bar") } || state.overlay.screenLayer.isInteractive || room()?.isShown == true
            || NSWorkspace.shared.frontmostApplication.map { $0.processIdentifier != front && $0.processIdentifier != getpid() } ?? false
    }
    var isListening: Bool { NSWorkspace.shared.isVoiceOverEnabled }

    // MARK: Where things are

    func place(of target: Tour.Target) -> CGRect? {
        switch (target.from, target.screen, target.query) {
        case (.cursor, _, let who): return cursor(who ?? "anyone")
        case (_, "menu-bar", _): return icon
        case (_, "drawing-bar", let name?): return state.overlay.screenLayer.place(of: name)
        case (_, let screen?, nil): return OwnControls.frame(of: screen)
        case (_, let screen?, let name?):
            // Its words may change when it is pressed: it stays the same one while it is there.
            if let found, found.target == target, let frame = found.control.frame { return frame }
            found = controls.find(name, isField: TourWords.isField(name, on: screen), on: screen).map { (target, $0) }
            return found?.control.frame
        default: return nil
        }
    }

    func shape(of target: Tour.Target, at place: CGRect) -> (thing: LitThing, all: CGRect) {
        guard target.from == .words else { return (card ?? LitThing(place), place.union(card?.frame ?? place)) }
        let around = OwnControls.around(place), own = LitThing(place, corner: target.screen == "menu-bar" ? 5 : min(ScreenLookControlMetrics.cornerRadius, place.height / 2))
        let thing = target.query == nil ? target.screen.flatMap(OwnControls.shape) ?? own : around.first ?? own
        // And the small window it is in, or the one it hangs on.
        return (thing, [around.last?.frame, popover].compactMap { $0 }.filter(thing.frame.intersects).reduce(thing.frame) { $0.union($1) })
    }

    /// Whoever's cursor it means. Else the first AI here, also when that one waits and has no cursor to be seen.
    func name(of target: Tour.Target?) -> String? {
        guard target?.from == .cursor, target?.query == "friend" || !cursors.isEmpty else { return inTheRoom.first.map { ActiveActors.shortName(for: $0.name) } }
        return meant(target?.query ?? "anyone")?.name
    }

    /// Somebody's cursor with its card: an AI's, a friend's, or that of one by name. An AI that waits comes out for it.
    private func cursor(_ who: String) -> CGRect? {
        let one = meant(who)
        // Its arrow lies over the dark, and points at something else: the light is on the card.
        card = one.map { LitThing($0.cardFrame(cursorLook), corner: cursorLook.sized($0.size).card.cornerRadius) }.flatMap { $0.frame.isNull ? nil : $0 }
        return one?.touchFrame(cursorLook)
    }

    /// While a step is about an AI, it holds still and keeps its words. Else the light and the card beside it would go along with it to the
    /// person's pointer, and get smaller when its words close: nobody could press anything there.
    private func meant(_ who: String) -> LiveCursor? {
        if who == "friend" { return cursors.first { $0.whose != nil } }
        func isMeant(_ name: String) -> Bool { who == "anyone" || name.localizedCaseInsensitiveCompare(who) == .orderedSame }
        let ais = cursors.filter { isMeant($0.name) && (who != "anyone" || $0.whose == nil) }, one = ais.first { $0.says != nil } ?? ais.first
        state.overlay.cursors.keep(one?.actor.id ?? inTheRoom.first { isMeant(ActiveActors.shortName(for: $0.name)) }?.id, still: true)
        return one
    }

    /// Opens the popover, and in it what the thing stands behind: the field to write in is only there once "Write to anyone" was pressed.
    func open(_ target: Tour.Target) {
        opens()
        opening?.cancel()
        guard TourWords.opener(target) != nil else { return }
        opening = Task { [controls] in _ = await controls.reaches(target) }
    }

    /// Only what `tour-words.json` lets xdive's cursor do. The service has checked that too, when the tour was saved.
    func press(_ target: Tour.Target) {
        guard TourWords.cursorMay(target) == .press else { return }
        if target.screen == "menu-bar" { click() } else if found?.target == target { found?.control.press() }
    }

    func write(_ text: String, into target: Tour.Target) async {
        guard TourWords.cursorMay(target) == .type, let found, found.target == target else { return }
        await controls.write(text, into: found.control)
    }

    /// On the screen xdive's icon is on, where the rest of the tour is, and under the menu bar.
    func something() async -> HandThing? {
        let place = icon.map { CGPoint(x: $0.midX, y: $0.midY) }
        guard let screen = screens.first(where: { one in place.map(one.all.contains) ?? false }) ?? screens.first else { return nil }
        return await HandMarks.something(in: CGRect(x: screen.all.minX, y: screen.free.minY, width: screen.all.width, height: screen.all.maxY - screen.free.minY))
    }

    func visit(_ isOpen: Bool) {
        guard let room = room(), room.isOpen != isOpen else { return }
        if isOpen { isVisit = true }  // and it stays that until the room has closed: it flies home first
        if isOpen { room.open() } else { room.goHome() }
    }

    var isRoomThere: Bool { room()?.place == .room }

    var held: NSEvent.ModifierFlags { flags() }
    func keys(_ shortcut: String) -> [String] {
        switch shortcut {
        case "talk": state.companion.talk.keyCaps
        case "room": StepBack.keys.keyCaps
        case "draw": Shortcut("cmd+shift+d")?.keyCaps ?? []
        default: []
        }
    }

    func ask(_ request: [String: Any]) async -> [String: Any]? { await state.askService(request) }
}

/// What a tour may point at and press: `tour-words.json`, the same file the service checks a tour against.
enum TourWords {
    static func thing(_ target: Tour.Target) -> OwnThing? { OwnThing.all.first { $0.in == target.screen && $0.query == target.query } }
    static func isField(_ name: String, on screen: String) -> Bool { OwnThing.all.contains { $0.in == screen && $0.query == name && $0.isField } }
    static let popover = "screen:xdive/menu-bar-popover"
    /// What has to be pressed before this is there. A whole card is behind what its lines are behind.
    static func opener(_ target: Tour.Target) -> OwnThing? {
        func opens(_ thing: OwnThing) -> OwnThing? { thing.behind.flatMap { behind in OwnThing.all.first { $0.query == behind } } }
        if let thing = thing(target) { return opens(thing) }
        guard target.query == nil else { return nil }
        return OwnThing.all.filter { $0.in == target.screen }.compactMap(opens).first { $0.in != target.screen }
    }
    static func cursorMay(_ target: Tour.Target) -> Tour.Act.Does? { thing(target)?.cursor_may.flatMap(Tour.Act.Does.init) }
}

extension OwnControls {
    /// Where this is, once it is there. What it stands behind is pressed on the way, each only once, because a second press closes it
    /// again. The thing itself never is.
    func reaches(_ target: Tour.Target, looks: Int = 60) async -> CGRect? {
        guard let screen = target.screen else { return nil }
        var pressed: [OwnThing] = []
        for _ in 0..<looks {  // a popover that has just opened needs a moment
            guard !Task.isCancelled else { return nil }
            let there = if let name = target.query { find(name, isField: TourWords.isField(name, on: screen), on: screen)?.frame } else { Self.frame(of: screen) }
            if let there { return there }
            var inside = screen, next = TourWords.opener(target)
            // A card that is open only needs a moment more until its lines are there.
            while let opener = next, let name = opener.query, !pressed.contains(opener), opener.in == inside || !Self.open.contains(inside) {
                if let control = find(name, on: opener.in) {
                    control.press()
                    pressed.append(opener)
                    break
                }
                (inside, next) = (opener.in, TourWords.opener(Tour.Target(from: .words, screen: opener.in, query: name)))
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }
}
