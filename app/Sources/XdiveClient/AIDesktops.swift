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
    /// The person made it, or gave it a window with their own hand. Then it stays while they show AIs only one app.
    public var isTheirs = false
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
/// When xDive quits or crashes, macOS itself puts the windows back, place and size (measured Dec 24 2026, within half a second). So
/// nothing here saves window places to disk.
///
/// Each time a screen comes or goes, macOS tells every open app and waits for its answer, and it may throw windows off other screens.
/// A few dozen times in a row held up the whole Mac (Dec 24 2026). So screens change one at a time and rarely: a closed desktop's
/// screen stays, empty, for the next AI.
@MainActor
public final class AIDesktops: ObservableObject {
    public static let shared = AIDesktops()

    /// Per-user key in `~/.xdive/capabilities-settings.json`. Absent/omitted defaults to `true` (ON).
    public nonisolated static let settingsKey = "ai_desktops_enabled"

    /// Posted whenever `ai_desktops_enabled` changes live so windows, popovers, and `HandOver`/`StepBack` update without restarting.
    public nonisolated static let didChangeNotification = Notification.Name("xdive.aiDesktopsEnabledDidChange")

    /// Canonical per-user settings file shared with `xdive-daemon`.
    public nonisolated static var defaultSettingsURL: URL {
        if let dir = ProcessInfo.processInfo.environment["XDIVE_DATA_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir).appendingPathComponent("capabilities-settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/capabilities-settings.json")
    }

    private nonisolated(unsafe) static var _settingsURLOverride: URL?
    private nonisolated static let settingsLock = NSLock()

    /// Optional thread-safe override for tests or custom user data directories.
    public nonisolated static var settingsURLOverride: URL? {
        get { settingsLock.withLock { _settingsURLOverride } }
        set { settingsLock.withLock { _settingsURLOverride = newValue } }
    }

    /// Extracts an actual JSON boolean (`true`/`false`), rejecting numeric `0`/`1` that Objective-C `NSNumber` would bridge as `Bool`.
    public nonisolated static func strictBool(_ raw: Any?) -> Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return nil
        }
        return num.boolValue
    }

    /// Only an omitted key in a valid profile uses the default.
    public nonisolated static func areOn(in settings: [String: Any]) -> Bool {
        guard let value = settings[settingsKey] else { return true }
        return strictBool(value) ?? false
    }

    /// A missing file is a new profile. Existing unreadable or malformed data keeps desktops off.
    public nonisolated static func areOn(at settingsURL: URL = defaultSettingsURL) -> Bool {
        do {
            let data = try Data(contentsOf: settingsURL)
            guard let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return areOn(in: settings)
        } catch CocoaError.fileReadNoSuchFile {
            // A broken settings link is a damaged profile, not a new one.
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: settingsURL.path)) == nil
        } catch {
            return false
        }
    }

    /// Live per-user switch read from `~/.xdive/capabilities-settings.json` (`ai_desktops_enabled`, default `true`).
    public nonisolated static var areOn: Bool {
        areOn(at: settingsURLOverride ?? defaultSettingsURL)
    }

    @Published public private(set) var all: [AIDesktop] = []

    private let backend: any VirtualDisplayBackend
    private let places: any SurfacePlaces
    private let mover: any WindowMover
    private var handles: [String: VirtualDisplayHandle] = [:]
    private var starts: [String: Task<CGRect?, Never>] = [:]
    private var opening: Task<String?, Never>?
    private var actors: [ActorSeen] = []
    /// The screens of closed desktops, empty, for the next AI.
    private var parked: [VirtualDisplayHandle] = []
    private var unparking: Task<Void, Never>?
    /// The screens come and go one after the other.
    private var line: Task<Void, Never>?
    /// When a new screen was made, in the last minute. Each one holds up every open app for a moment, so there is a limit.
    private var made: [ContinuousClock.Instant] = []
    /// Replaceable in tests.
    var mostInAMinute = 4
    static let notNow = "Too many new desktops at once. Try again in a minute."
    /// Which window stands where on each desktop, from its corner.
    private var stood: [String: [CGWindowID: CGPoint]] = [:]
    private var looking: Task<Void, Never>?
    /// A screen came or went, and macOS is still moving the others. The AIs wait until everything is back in its place.
    public private(set) var isSettling = false
    /// How long empty screens stay after the last desktop closed, how often they are looked at while they settle, and how long
    /// macOS gets before it is asked to move them again. Replaceable in tests.
    var keepsEmptyOnes: Duration = .seconds(600)
    var beat: Duration = .milliseconds(50)
    var asksAgainAfter: Duration = .seconds(1)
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
    public func open(name: String?, ownerID: String? = nil, ownerName: String? = nil, session: String? = nil, width: Int = 1280, height: Int = 800, byPerson: Bool = false) -> String {
        let desktop = AIDesktop(id: "desktop:\(UUID().uuidString)", name: name ?? ownerName.map(ActiveActors.shortName) ?? "Desktop", isNamed: name != nil,
                                isTheirs: byPerson, ownerID: ownerID, ownerSession: session, ownerName: ownerName)
        all.append(desktop)
        recognise(desktop)
        starts[desktop.id] = Task { await start(desktop, width: width, height: height) }
        return desktop.id
    }

    /// Where it is on this computer, once it's live. Nil when it could not be made, or was closed first.
    public func ready(_ id: String) async -> CGRect? { await starts[id]?.value }

    private func start(_ desktop: AIDesktop, width: Int, height: Int) async -> CGRect? {
        guard backend.isAvailable else { return fail(desktop.id, "This computer can't make extra desktops right now.") }
        return await next { await self.giveScreen(to: desktop, width: UInt32(clamping: width), height: UInt32(clamping: height)) }
    }

    /// After whatever is still going on with the screens.
    private func next<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let before = line
        let mine = Task {
            await before?.value
            return await work()
        }
        line = Task { _ = await mine.value }
        return await mine.value
    }

    /// An empty one that is there already, else a new one.
    private func giveScreen(to desktop: AIDesktop, width: UInt32, height: UInt32) async -> CGRect? {
        let id = desktop.id
        guard self[id] != nil else { return nil }
        let there = parked.filter { places.frame(displayID: $0.displayID) != nil }
        if let same = there.first(where: { $0.spec.width == width && $0.spec.height == height }) {
            parked.removeAll { $0 === same }
            handles[id] = same
        } else if let other = there.first, remember(), let resized = backend.resize(other, width: width, height: height) {
            parked.removeAll { $0 === other }
            handles[id] = resized
            await settle()
        } else {
            let now = ContinuousClock().now
            made.removeAll { now - $0 > .seconds(60) }
            guard made.count < mostInAMinute else { return fail(id, Self.notNow) }
            made.append(now)
            remember()
            let before = places.windows()
            // macOS keeps a colour profile for every screen it ever saw, and reads them all each time it is asked about one. With a new
            // identity for each desktop there were 171 of them, and the Mac stood still (Dec 24 2026). So the first desktop is always the
            // same screen to macOS, the second always the same second one, and so on.
            let taken = Set((handles.values + parked).map(\.spec.serialNumber))
            let number = (1...).first { !taken.contains($0) } ?? 1
            let key = UUID().uuidString
            guard let handle = backend.createDisplay(actorID: key, spec: VirtualDisplaySpec(name: "xdive", width: width, height: height, serialNumber: number), onTerminated: { [weak self] in
                Task { @MainActor in self?.lost(key) }
            }) else { return fail(id, "macOS didn't allow another desktop. Close one and try again.") }
            handles[id] = handle
            await settle(handle, before: before)
        }
        guard self[id] != nil, let handle = handles[id] else { return nil }
        guard let frame = places.frame(displayID: handle.displayID), frame.width >= 100 else {
            handles.removeValue(forKey: id).map(backend.destroyDisplay)
            return fail(id, "The new desktop didn't start. Try again.")
        }
        change(id) { $0.displayID = handle.displayID; $0.state = .live }
        watchTheScreens()
        return frame
    }

    /// After a screen came or went, macOS lines them all up again. The desktops go back to their corner, all in one go, and the windows
    /// it threw off go back onto them. Until then the AIs wait. Where macOS doesn't let them stand aside, it's still better than none.
    ///
    /// macOS also puts windows onto a screen it knows, because they stood there once. `new` was empty, so those go back to where they
    /// stood `before`.
    private func settle(_ new: VirtualDisplayHandle? = nil, before: [PlacedWindow] = []) async {
        let stoodAt = Dictionary(before.map { ($0.windowID, $0.frame) }, uniquingKeysWith: { first, _ in first })
        isSettling = true
        defer {
            isSettling = false
            screens = Self.screensNow()
        }
        let ours = (Array(handles.values) + parked).sorted { $0.createdAt < $1.createdAt }
        let clock = ContinuousClock()
        var asks = 0, asked = clock.now - .seconds(60), calm = 0
        for _ in 0..<200 where calm < 6 {
            // macOS tells where they are a moment later, and only while the main thread is free: so this waits without holding it.
            try? await Task.sleep(for: beat)
            guard ours.allSatisfy({ (places.frame(displayID: $0.displayID)?.width ?? 0) >= 100 }) else { calm = 0; continue }
            if asks < 3, !backend.standAside(ours) {
                calm = 0
                if clock.now - asked >= asksAgainAfter {
                    backend.putAside(ours)
                    (asks, asked) = (asks + 1, clock.now)
                }
                continue
            }
            let off = thrownOff(), astray = (new.map { places.windows(on: $0.displayID) } ?? []).filter { window in stoodAt[window.windowID].map { $0 != window.frame } == true }
            calm = off.isEmpty && astray.isEmpty ? calm + 1 : 0
            for (window, spot) in off { _ = await mover.move(window, to: spot) }
            for window in astray { _ = await home(window, was: stoodAt[window.windowID]) }
        }
    }

    /// The windows that stood on a desktop and don't now, and where they belong.
    private func thrownOff() -> [(PlacedWindow, CGRect)] {
        let there = places.windows()
        return stood.flatMap { id, spots in
            guard let screen = self[id]?.displayID.flatMap(places.frame(displayID:)) else { return [(PlacedWindow, CGRect)]() }
            return there.compactMap { window in
                guard let spot = spots[window.windowID], !screen.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) else { return nil }
                return (window, CGRect(origin: CGPoint(x: screen.minX + spot.x, y: screen.minY + spot.y), size: window.frame.size))
            }
        }
    }

    /// Notes which window stands where. Not while the screens still move: then the last note counts.
    @discardableResult
    private func remember() -> Bool {
        guard !isSettling, screens == Self.screensNow() || screens.isEmpty else { return true }
        let there = places.windows()
        stood = Dictionary(uniqueKeysWithValues: all.compactMap { desktop in
            // Off for a while: what was noted before still counts.
            guard let screen = desktop.displayID.flatMap(places.frame(displayID:)) else { return stood[desktop.id].map { (desktop.id, $0) } }
            let its = there.filter { screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            return (desktop.id, Dictionary(its.map { ($0.windowID, CGPoint(x: $0.frame.minX - screen.minX, y: $0.frame.minY - screen.minY)) }, uniquingKeysWith: { first, _ in first }))
        })
        return true
    }

    /// While there are desktops: a monitor that is plugged in or out moves them too, and nobody says so before.
    private func watchTheScreens() {
        if screensWatch == nil {
            screensWatch = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification).sink { [weak self] _ in
                MainActor.assumeIsolated {
                    // Only which screens there are, and how big: moving a desktop is told here too.
                    guard let self, !self.isSettling, self.screens != Self.screensNow() else { return }
                    Task { await self.next { await self.settle() } }
                }
            }
        }
        guard looking == nil else { return }
        looking = Task { [weak self] in
            while let self, !Task.isCancelled, !(self.all.isEmpty && self.parked.isEmpty) {
                self.remember()
                // An app may open a window where its last one stood. On an empty screen nobody would ever see it.
                for handle in self.parked { await self.sendHome(self.places.windows(on: handle.displayID), homes: [:]) }
                try? await Task.sleep(for: .seconds(2))
            }
            self?.looking = nil
        }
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
        stood.removeValue(forKey: id)
        starts.removeValue(forKey: id)?.cancel()
        all.removeAll { $0.id == id }
    }

    /// macOS closed a screen by itself.
    private func lost(_ key: String) {
        parked.removeAll { $0.actorID == key }
        handles.first { $0.value.actorID == key }.map { forget($0.key) }
    }

    /// Its windows go back where they were, and its screen stays for the next AI.
    public func close(_ id: String) {
        let handle = handles[id], homes = self[id]?.homes ?? [:]
        forget(id)
        guard let handle else { return }
        Task {
            await next {
                await self.sendHome(self.places.windows(on: handle.displayID), homes: homes)
                // macOS lists a window where it stood for a moment after it moved.
                for _ in 0..<20 where !self.places.windows(on: handle.displayID).isEmpty { try? await Task.sleep(for: self.beat) }
                if self.places.windows(on: handle.displayID).isEmpty {
                    self.parked.append(handle)
                } else {
                    // An app that doesn't let its window be moved: macOS moves it when the screen goes.
                    self.remember()
                    self.backend.destroyDisplay(handle)
                    await self.settle()
                }
            }
            unparkLater()
        }
    }

    /// A while after the last desktop closed, the empty screens go.
    private func unparkLater() {
        unparking?.cancel()
        unparking = Task {
            try? await Task.sleep(for: keepsEmptyOnes)
            guard !Task.isCancelled else { return }
            await next {
                guard self.all.isEmpty else { return }
                self.parked.forEach(self.backend.destroyDisplay)
                self.parked = []
            }
        }
    }

    /// For when xDive quits: everything goes at once, and macOS puts the windows back.
    public func closeAll() {
        let screens = Array(handles.values) + parked
        unparking?.cancel()
        parked = []
        all.map(\.id).forEach(forget)
        screens.forEach(backend.destroyDisplay)
    }

    // MARK: - Whose hands

    public nonisolated static let personIsIn = "the person is using your desktop now. Wait: you'll get a message when they hand it back."

    public func personGave(_ id: String) { change(id) { $0.isTheirs = true } }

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
        remember()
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
        let stands = stood[id]?.removeValue(forKey: window.windowID)
        guard let spot = await home(window, was: self[id]?.homes[window.windowID]) else {
            stood[id]?[window.windowID] = stands
            return false
        }
        change(id) { $0.homes[window.windowID] = nil }
        if inFront { await mover.bringForward(PlacedWindow(windowID: window.windowID, pid: window.pid, appName: window.appName, title: window.title, frame: spot)) }
        return true
    }

    private func sendHome(_ windows: [PlacedWindow], homes: [CGWindowID: CGRect]) async {
        for window in windows { _ = await home(window, was: homes[window.windowID]) }
    }

    /// Where it stands now. The main screen is also for a window whose own monitor is gone.
    private func home(_ window: PlacedWindow, was: CGRect?) async -> CGRect? {
        let main = places.frame(displayID: CGMainDisplayID()).map { Self.fit(window.frame.size, in: $0) }
        for spot in [was, main].compactMap({ $0 }) where await mover.move(window, to: spot) { return spot }
        return nil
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
