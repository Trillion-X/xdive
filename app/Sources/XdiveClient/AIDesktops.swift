import AppKit
import Combine
import CoreGraphics
import Foundation
import XdiveCore

/// One desktop: whose it is, which computer it's on, and how it's doing.
public struct AIDesktop: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case starting
        case live
        /// It could not be made. The words are for the person.
        case failed(String)
    }

    /// This computer, as every picture names it.
    public static let thisComputer = "local-mac"

    public let id: String
    public var name: String
    /// The person gave it this name. Else it is called what its AI is called now.
    public var isNamed = true
    /// The AI it belongs to, by the id or name that AI goes by. Nil while it waits for one.
    public var ownerID: String?
    /// The chat of that AI. It may have several connections, and the room shows only the newest.
    public var ownerSession: String?
    /// The connection the room shows it by.
    public var shownAs: String?
    /// Its full name, so the AI's own tool finds this desktop whichever way it says who it is.
    public var ownerName: String?
    public var computerID = AIDesktop.thisComputer
    public var state: State = .starting
    public var displayID: CGDirectDisplayID?
    /// The person is working on it. The AI waits.
    public var personIsIn = false
    /// The AI tried to do something while it waited, so it wants to hear when it can go on.
    public var aiIsWaiting = false
    /// Where each window stood before it was moved here, so it can go back there.
    public var homes: [CGWindowID: CGRect] = [:]

    public func belongs(to who: String) -> Bool {
        // "present:x" and "x" are the same connection.
        func bare(_ id: String) -> Substring { id.hasPrefix("present:") ? id.dropFirst(8) : id[...] }
        if [ownerID, shownAs].contains(where: { $0.map(bare) == bare(who) }) { return true }
        guard let ownerName else { return false }
        return [ownerName, ActiveActors.shortName(for: ownerName)].contains { $0.caseInsensitiveCompare(who) == .orderedSame }
    }
}

/// Every desktop this computer makes for an AI. The one list: the wall, the AI's own tool and the service all use it.
///
/// When a desktop closes, or xDive quits or crashes, macOS itself puts its windows back, place and size
/// (measured Dec 24 2026, within half a second). So nothing here saves window places to disk.
@MainActor
public final class AIDesktops: ObservableObject {
    public static let shared = AIDesktops()

    /// Whether AIs get desktops in this version: the one line in `ai-desktops.json`, which the service reads too. While it says no,
    /// no screen is ever made, whoever asks, and nothing about them shows.
    public nonisolated static let areOn: Bool = {
        struct Switch: Decodable { let are_on: Bool }
        return ThemeTokens.loadBundledJSON(named: "ai-desktops").flatMap { try? JSONDecoder().decode(Switch.self, from: $0) }?.are_on == true
    }()

    @Published public private(set) var all: [AIDesktop] = []

    private let backend: any VirtualDisplayBackend
    private let places: any SurfacePlaces
    private let mover: any WindowMover
    private var handles: [String: VirtualDisplayHandle] = [:]
    private var starts: [String: Task<CGRect?, Never>] = [:]
    private var opening: Task<String?, Never>?
    private var actors: [ActorSeen] = []
    private var screens: Set<String> = []
    private var screensWatch: AnyCancellable?
    /// Starts an app in the back, and says when it has finished starting. Replaceable in tests.
    var launch: (URL) async -> (pid: pid_t, isReady: () -> Bool)? = { url in
        let how = NSWorkspace.OpenConfiguration()
        how.activates = false
        guard let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: how) else { return nil }
        return (app.processIdentifier, { app.isFinishedLaunching })
    }
    /// The app in front of the person. Replaceable in tests.
    var frontPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    public init(
        backend: any VirtualDisplayBackend = CoreGraphicsVirtualDisplayBackend.shared,
        places: any SurfacePlaces = ScreenPlaces(),
        mover: any WindowMover = AXWindowMover()
    ) {
        self.backend = backend
        self.places = places
        self.mover = mover
    }

    public var canOpen: Bool { backend.isAvailable }

    public subscript(id: String) -> AIDesktop? { all.first { $0.id == id } }

    /// The desktop this AI works on, when it has one.
    public func desktop(ownedBy ownerID: String, session: String? = nil) -> AIDesktop? {
        all.first { $0.belongs(to: ownerID) || (session != nil && $0.ownerSession == session) }
    }

    /// Who is in the room now.
    public func follow(_ actors: [ActorSeen]) {
        self.actors = actors
        for desktop in all { recognise(desktop) }
    }

    /// Finds its AI in the room. A chat that says who it is stays the same chat over any connection. Another one that starts again
    /// is known by its name, as long as nobody else has it.
    private func recognise(_ desktop: AIDesktop) {
        guard let owner = desktop.ownerID else { return }
        var now = desktop
        if let actor = actors.first(where: { $0.id == owner }) ?? actors.first(where: { $0.sessionId != nil && $0.sessionId == desktop.ownerSession }) {
            now.shownAs = actor.id
            if now.ownerSession == nil { now.ownerSession = actor.sessionId }
            if !now.isNamed { now.name = ActiveActors.shortName(for: actor.name) }
        } else if desktop.ownerSession == nil, let name = desktop.ownerName {
            let same = actors.filter { $0.name == name }
            if same.count == 1 { now.ownerID = same[0].id }
        }
        if now != desktop { change(desktop.id) { $0 = now } }
    }

    /// What stands on it now, front to back. Read from the screen, never remembered.
    public func windows(on id: String) -> [PlacedWindow] {
        self[id]?.displayID.map { places.windows(on: $0) } ?? []
    }

    /// Takes its place in the list at once, as starting. `ready` waits until it can be used.
    @discardableResult
    public func open(name: String?, ownerID: String? = nil, ownerName: String? = nil, session: String? = nil, width: Int = 1280, height: Int = 800) -> String {
        let desktop = AIDesktop(id: "desktop:\(UUID().uuidString)", name: name ?? ownerName.map(ActiveActors.shortName) ?? "Desktop", isNamed: name != nil,
                                ownerID: ownerID, ownerSession: session, ownerName: ownerName)
        all.append(desktop)
        recognise(desktop)
        starts[desktop.id] = Task { await start(desktop, width: width, height: height) }
        return desktop.id
    }

    /// Where it is on this computer, once it's live. Nil when it could not be made, or was closed first.
    public func ready(_ id: String) async -> CGRect? { await starts[id]?.value }

    private func start(_ desktop: AIDesktop, width: Int, height: Int) async -> CGRect? {
        guard self[desktop.id] != nil else { return nil }
        guard backend.isAvailable else { return fail(desktop.id, "This computer can't make extra desktops right now.") }
        let taken = Set(handles.values.map(\.spec.serialNumber))
        // Never a number macOS saw lately: it puts the windows that once stood on that screen back on it by itself, also the ones
        // that are the person's again (measured Dec 24 2026). It keeps a note about each number, so they go round.
        var serial = Self.nextNumber()
        while taken.contains(serial) { serial = Self.nextNumber() }
        let spec = VirtualDisplaySpec(name: "xdive · \(desktop.name)", width: UInt32(clamping: width), height: UInt32(clamping: height), serialNumber: serial)
        let id = desktop.id
        guard let handle = backend.createDisplay(actorID: id, spec: spec, onTerminated: { [weak self] in
            Task { @MainActor in self?.forget(id) }
        }) else { return fail(id, "macOS didn't allow another desktop. Close one and try again.") }
        handles[id] = handle
        // macOS tells where it is a moment later, and only while the main thread is free: so this waits without holding it.
        for turn in 0..<120 {
            guard self[id] != nil else { return nil }
            // Where macOS doesn't let it stand aside, it's still better than none.
            if let frame = places.frame(displayID: handle.displayID), frame.width >= 100, backend.standsAside(handle) || turn > 80 {
                keepAside()
                change(id) { $0.displayID = handle.displayID; $0.state = .live }
                return frame
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        handles.removeValue(forKey: id).map(backend.destroyDisplay)
        return fail(id, "The new desktop didn't start. Try again.")
    }

    /// When a screen goes or comes, macOS moves the others together. The desktops then go back to their corner.
    private func keepAside() {
        screens = Self.screensNow()
        guard screensWatch == nil else { return }
        screensWatch = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).sink { [weak self] _ in
            MainActor.assumeIsolated {
                // Only which screens there are, and how big: moving a desktop is told here too.
                guard let self, self.screens != Self.screensNow() else { return }
                self.screens = Self.screensNow()
                Task {
                    for _ in 0..<40 where !self.handles.values.allSatisfy(self.backend.standsAside) { try? await Task.sleep(for: .milliseconds(50)) }
                }
            }
        }
    }

    private static func nextNumber() -> UInt32 {
        let next = UserDefaults.standard.integer(forKey: "lastDesktopNumber") % 1000 + 1
        UserDefaults.standard.set(next, forKey: "lastDesktopNumber")
        return UInt32(next)
    }

    private static func screensNow() -> Set<String> {
        Set(NSScreen.screens.map { "\($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] ?? "") \($0.frame.size)" })
    }

    private func fail(_ id: String, _ words: String) -> CGRect? {
        change(id) { $0.state = .failed(words) }
        return nil
    }

    private func change(_ id: String, _ edit: (inout AIDesktop) -> Void) {
        guard let at = all.firstIndex(where: { $0.id == id }) else { return }
        edit(&all[at])
    }

    private func forget(_ id: String) {
        handles.removeValue(forKey: id)
        starts.removeValue(forKey: id)?.cancel()
        all.removeAll { $0.id == id }
    }

    /// Its windows go back where they were: macOS does that.
    public func close(_ id: String) {
        let handle = handles[id]
        forget(id)
        handle.map(backend.destroyDisplay)
    }

    public func closeAll() { all.map(\.id).forEach(close) }

    // MARK: - Whose hands

    public nonisolated static let personIsIn = "the person is using your desktop now. Wait: you'll get a message when they hand it back."

    public func stepIn(_ id: String) { change(id) { $0.personIsIn = true } }

    /// True when the AI is waiting to hear it.
    @discardableResult
    public func handBack(_ id: String) -> Bool {
        let waited = self[id]?.aiIsWaiting == true
        change(id) { ($0.personIsIn, $0.aiIsWaiting) = (false, false) }
        return waited
    }

    /// Whether the AI may do something there now. When it may not, that is remembered.
    public func mayAct(on id: String) -> Bool {
        guard self[id]?.personIsIn == true else { return true }
        change(id) { $0.aiIsWaiting = true }
        return false
    }

    // MARK: - Windows

    /// Moves one window onto a desktop. It keeps its size, unless the desktop is smaller. Nothing comes to the front.
    /// `home` is where it goes back to, when that is not where it stands now.
    @discardableResult
    public func move(_ window: PlacedWindow, to id: String, home: CGRect? = nil) async -> Bool {
        guard await ready(id) != nil, let displayID = self[id]?.displayID, let frame = places.frame(displayID: displayID) else { return false }
        // From one desktop to another: its home is still the first place it came from.
        let home = all.lazy.compactMap { $0.homes[window.windowID] }.first ?? home ?? window.frame
        guard await mover.move(window, to: Self.fit(window.frame.size, in: frame)) else { return false }
        for desktop in all where desktop.homes[window.windowID] != nil { change(desktop.id) { $0.homes[window.windowID] = nil } }
        change(id) { $0.homes[window.windowID] = home }
        await personKeepsTheKeys(after: window)
        return true
    }

    /// The windows that are the person's: on none of these desktops.
    private var personsWindows: [PlacedWindow] {
        let screens = all.compactMap { $0.displayID.flatMap(places.frame(displayID:)) }
        return places.windows().filter { window in !screens.contains { $0.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) } }
    }

    /// The window that left may be the one the person was typing in. Their next words belong to what they see now: another window of
    /// that app, or the one that stood behind it.
    private func personKeepsTheKeys(after window: PlacedWindow) async {
        let theirs = personsWindows.filter { $0.windowID != window.windowID }
        if let other = theirs.first(where: { $0.pid == window.pid }) {
            await mover.giveKeys(to: other)
        } else if frontPID() == window.pid, let next = theirs.first {
            await mover.bringForward(next)
        }
    }

    /// Puts one window back where it was. A window that was opened on the desktop goes to the main screen.
    /// `inFront` when the person asked for it, so they see it.
    @discardableResult
    public func takeBack(_ window: PlacedWindow, from id: String, inFront: Bool = false) async -> Bool {
        // The main screen is also for a window whose own monitor is gone.
        let spots = [self[id]?.homes[window.windowID], places.frame(displayID: CGMainDisplayID()).map { Self.fit(window.frame.size, in: $0) }]
        for spot in spots.compactMap({ $0 }) {
            guard await mover.move(window, to: spot) else { continue }
            change(id) { $0.homes[window.windowID] = nil }
            if inFront { await mover.bringForward(PlacedWindow(windowID: window.windowID, pid: window.pid, appName: window.appName, title: window.title, frame: spot)) }
            return true
        }
        return false
    }

    /// Moves the person's front window of an app here. They were asked first.
    @discardableResult
    public func place(app name: String, on id: String) async -> Bool {
        guard let pid = Apps.find(name)?.processIdentifier, let window = personsWindows.first(where: { $0.pid == pid }) else { return false }
        return await move(window, to: id)
    }

    /// Opens an app here, in a window of its own: the one the person has stays where it is. Says why when that can't be.
    /// One after the other: two AIs that open the same app at once each get their own window.
    public func open(app url: URL, on id: String) async -> String? {
        let before = opening
        let mine = Task { () -> String? in
            _ = await before?.value
            return await openNext(app: url, on: id)
        }
        opening = mine
        return await mine.value
    }

    private func openNext(app url: URL, on id: String) async -> String? {
        let name = url.deletingPathExtension().lastPathComponent
        let before = Set(places.windows().map(\.windowID))
        var window: PlacedWindow?
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle(url: url)?.bundleIdentifier ?? "").first {
            // It may already be here.
            if windows(on: id).contains(where: { $0.pid == running.processIdentifier }) { return nil }
            if case .opened(let new) = await mover.openWindow(pid: running.processIdentifier, places: places) { window = new }
            if window == nil { return "\(name) has one window, and the person has it. Ask for it: xdive_virtual_display with action place_window and app \"\(name)\"." }
        } else {
            guard let app = await launch(url) else { return "\(name) didn't open." }
            // An app brings back what the person had open last time. That stays theirs, so the app is asked for a new window. Only
            // one that can't make any gives the window it opened by itself.
            var its: [PlacedWindow] = [], calm = 0
            for _ in 0..<100 where calm < 10 {
                try? await Task.sleep(for: .milliseconds(100))
                let now = places.windows().filter { $0.pid == app.pid && !before.contains($0.windowID) }
                calm = app.isReady() && now.count == its.count ? calm + 1 : 0
                its = now
            }
            switch await mover.openWindow(pid: app.pid, places: places) {
            case .opened(let new): window = new
            case .hasNoMore: window = its.first
            case .none: break
            }
        }
        guard var window else { return "\(name) opened, but shows no window." }
        for _ in 0..<10 {
            // A new window still slides into its place, and it is known by where it stands.
            window = places.windows().first { $0.windowID == window.windowID } ?? window
            if await move(window, to: id) { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return "\(name) opened, but its window didn't move to your desktop."
    }

    /// In the middle, under the menu bar, and never bigger than the desktop.
    static func fit(_ size: CGSize, in screen: CGRect, menuBar: CGFloat = 32) -> CGRect {
        let room = CGRect(x: screen.minX, y: screen.minY + menuBar, width: screen.width, height: screen.height - menuBar)
        let width = min(size.width, room.width), height = min(size.height, room.height)
        return CGRect(x: (room.midX - width / 2).rounded(), y: (room.midY - height / 2).rounded(), width: width, height: height)
    }
}
