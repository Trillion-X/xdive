import AppKit
import Combine
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

// The organized list of AIs, measured in a window that is never on the screen, scrolled by a script.
// Lines that start with MEASURED are the numbers. Times are the main thread's own processor time, which does not grow
// because this Mac is busy with something else; the clock time is beside them. Among all the other tests, which share the
// main thread, a time says nothing, and a job in the background gets the slow cores. So times are only judged when asked:
//   XDIVE_ALONE=1 sh scripts/test.sh --filter ActorListScrollTests
private let isAlone = ProcessInfo.processInfo.environment["XDIVE_ALONE"] == "1"

/// A window that is never on the person's screen but counts as seen, so what is in it moves as it would.
private final class OffScreenWindow: NSWindow {
    var seen = true
    override var occlusionState: NSWindow.OcclusionState { seen ? .visible : [] }
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
}

private func processorMs(_ id: clockid_t) -> Double { Double(clock_gettime_nsec_np(id)) / 1e6 }
private func threadMs() -> Double { processorMs(CLOCK_THREAD_CPUTIME_ID) }
private func processMs() -> Double { processorMs(CLOCK_PROCESS_CPUTIME_ID) }
private func wallMs() -> Double { CACurrentMediaTime() * 1000 }

private func load() -> String {
    var numbers = [0.0, 0.0, 0.0]
    getloadavg(&numbers, 3)
    return String(format: "%.0f", numbers[0])
}

private func percentile(_ values: [Double], _ share: Double) -> Double {
    let sorted = values.sorted()
    return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))]
}

private func say(_ line: String) { print("MEASURED \(line)") }

/// Made-up AIs that look like the real ones: a name, a chat's title, a program and a model, all of them on the call.
private enum Made {
    static let names = ["Ada", "Boris", "Cleo", "Dune", "Echo", "Fern", "Gus", "Halo", "Iris", "Juno", "Kit", "Lumen", "Moss", "Nova"]
    static let titles = ["Fix the login page", "Write the launch email for the spring release", "Tidy the tests",
                         "Why the build is slow on Tuesdays", "Plan", "Review the payment webhooks and retries", "Draw the onboarding art"]

    static func ai(_ i: Int, onCall: Bool = true, title: String? = nil, speaking: Bool = false) -> ActorSeen {
        ActorSeen(
            id: String(format: "seat:%03d", i),
            name: i < names.count ? names[i] : "\(names[i % names.count]) \(i / names.count + 1)",
            voice: nil, working_on: nil, speaking: speaking,
            provider: ["anthropic", "openai", "gemini"][i % 3],
            on_call: onCall,
            sessionTitle: title ?? titles[i % titles.count],
            lifecycle: "idle_ready",
            sessionId: "chat-\(i)",
            harnessId: ["claude-code", "codex", "t3-code"][i % 3]
        )
    }

    static func ais(_ count: Int, onCall: Bool = true) -> [ActorSeen] { (0..<count).map { ai($0, onCall: onCall) } }

    /// The list as the service sends it.
    static func sent(_ ais: [ActorSeen], quietFor seconds: Double) -> [String: Any] {
        ["actors": ais.map { ai -> [String: Any] in
            ["id": ai.id, "name": ai.name, "provider": ai.provider ?? "", "on_call": ai.on_call ?? false,
             "session_title": ai.sessionTitle ?? "", "lifecycle": ai.lifecycle ?? "", "session_id": ai.sessionId ?? "",
             "harness_id": ai.harnessId ?? "", "idle_s": seconds]
        }]
    }
}

@MainActor
private final class Menu {
    let state: AppState
    let window: OffScreenWindow
    /// What this menu draws, and no other.
    let probe = DrawProbe()
    private var host: NSHostingController<AnyView>?
    private let suite: String
    let openedMs: Double
    let rowsAtOpen: Int

    private struct ListSurface: View {
        @ObservedObject var state: AppState

        var body: some View {
            OrganizedActorsView(actors: state.liveAgents, list: state.aiList, width: PopoverView.fixedWidth - 32)
                .environment(\.popoverLookOverride, PopoverLookStore.standardID)
        }
    }

    init(_ actors: [ActorSeen], style: String = "illustrated-character", still: Bool = false, dark: Bool = false) throws {
        _ = NSApplication.shared
        let suite = "ai.xdive.actor-list-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.status = .connected
        state.onSoundCue = { _ in }  // never a sound on the person's computer
        state.actors = actors
        self.suite = suite
        self.state = state
        let began = threadMs()
        let view = ListSurface(state: state)
            .environment(\.avatarStyleOverride, AvatarStylePreference(rawValue: style))
            .environment(\.livingAvatarStatic, still)
            .environment(\.drawProbe, probe)
        let host = NSHostingController(rootView: AnyView(view))
        host.sizingOptions = [.preferredContentSize]
        let window = OffScreenWindow(contentViewController: host)
        window.styleMask = [.borderless]
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        self.window = window
        openedMs = threadMs() - began
        rowsAtOpen = probe.built.count
        self.host = host
    }

    /// Find the list by the listener in its rows. Other parts of the menu can scroll too.
    var list: NSScrollView? {
        views(ReorderListener.self, in: window.contentView).first { $0.axis == .vertical }?.enclosingScrollView
    }

    var offset: CGFloat { list?.contentView.bounds.origin.y ?? 0 }
    var farthest: CGFloat { max(0, (list?.documentView?.frame.height ?? 0) - (list?.contentSize.height ?? 0)) }

    func scroll(to y: CGFloat) {
        guard let list else { return }
        list.contentView.scroll(to: NSPoint(x: list.contentView.bounds.origin.x, y: y))
        list.reflectScrolledClipView(list.contentView)
        draw()
    }

    func draw() {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    func wait(_ ms: Int) async throws {
        try await Task.sleep(for: .milliseconds(ms))
        draw()
    }

    /// Where every row that exists is on the screen, by its id.
    func places() -> [String: CGRect] {
        probe.places.compactMapValues { $0() }
    }

    /// The probe counts down from the top of the screen. AppKit counts up from the bottom.
    private var top: CGFloat {
        guard let list else { return 0 }
        let frame = window.convertToScreen(list.convert(list.bounds, to: nil))
        return CGDisplayBounds(CGMainDisplayID()).height - frame.maxY
    }

    func seen() -> [(id: String, box: CGRect)] {
        guard let list else { return [] }
        let start = top, end = start + list.contentSize.height
        return places().filter { $0.value.maxY > start && $0.value.minY < end }
            .sorted { $0.value.minY < $1.value.minY }.map { ($0.key, $0.value) }
    }

    /// The first row whose top edge is inside the list.
    func firstSeen() -> (id: String, y: CGFloat)? {
        let start = top
        return seen().first { $0.box.minY >= start - 0.5 }.map { ($0.id, $0.box.minY) }
    }

    /// The pointer arriving over a tile, as the window would hear it from a finger that keeps still while the list moves.
    func point(at screen: CGPoint) {
        guard let view = window.contentView,
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: window.convertPoint(fromScreen: screen), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { return }
        view.mouseMoved(with: event)
        draw()
    }

    /// Closes it as the app does: off the screen, and its view dropped.
    func close() {
        window.orderOut(nil)
        window.contentViewController = nil
        host = nil
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// What happens in `ms` when nobody touches anything.
    func rest(_ ms: Int) async throws -> (rows: Int, faces: Int, mainMsPerSecond: Double, processMsPerSecond: Double) {
        let rows = probe.built.count, faces = probe.faces, main = threadMs(), all = processMs(), began = wallMs()
        try await Task.sleep(for: .milliseconds(ms))
        let seconds = (wallMs() - began) / 1000
        return (probe.built.count - rows, probe.faces - faces, (threadMs() - main) / seconds, (processMs() - all) / seconds)
    }
}

private struct Scrolled {
    var steps: [Double] = []
    var clock: [Double] = []
    var rows = 0
    var faces = 0
    var faceMs = 0.0
    /// The most a row moved inside the content, which only the offset may move.
    var moved: CGFloat = 0
    var heightChanges = 0
    /// Times the popover changed size or the list moved up or down, which would push what is under the pointer.
    var boxChanges = 0
}

/// Back and forth at a brisk swipe's speed, one step for each frame.
@MainActor
private func scrollByScript(_ menu: Menu, seconds: Double) async throws -> Scrolled {
    var out = Scrolled()
    var y = menu.offset, way: CGFloat = 1
    var known: [String: CGFloat] = [:]
    var height = menu.list?.documentView?.frame.height ?? 0
    func box() -> CGRect {
        guard let list = menu.list, let view = menu.window.contentView else { return .zero }
        return list.convert(list.bounds, to: nil).union(view.frame)
    }
    var shape = box()
    let probe = menu.probe, rows = probe.built.count, faces = probe.faces, faceSeconds = probe.faceSeconds
    let end = wallMs() + seconds * 1000
    while wallMs() < end {
        let began = threadMs(), clockBegan = wallMs()
        y += way * 16
        if y >= menu.farthest { y = menu.farthest; way = -1 }
        if y <= 0 { y = 0; way = 1 }
        menu.scroll(to: y)
        try await Task.sleep(for: .milliseconds(16))
        menu.draw()
        out.steps.append(threadMs() - began)
        out.clock.append(wallMs() - clockBegan)
        let offset = menu.offset
        y = offset
        for (id, rect) in menu.places() {
            let inContent = rect.minY + offset
            if let before = known[id] { out.moved = max(out.moved, abs(inContent - before)) }
            known[id] = inContent
        }
        let now = menu.list?.documentView?.frame.height ?? 0
        if abs(now - height) > 0.5 { out.heightChanges += 1; height = now }
        if box() != shape { out.boxChanges += 1; shape = box() }
    }
    out.rows = probe.built.count - rows
    out.faces = probe.faces - faces
    out.faceMs = (probe.faceSeconds - faceSeconds) * 1000
    return out
}

private func line(_ s: Scrolled) -> String {
    String(format: "step main-thread p50 %.1f p99 %.1f max %.1f ms; clock p99 %.1f max %.1f ms; %d steps; %d rows built; %d faces drawn (%.0f ms); row moved %.1f pt; content height changed %d times; popover changed size %d times",
           percentile(s.steps, 0.5), percentile(s.steps, 0.99), s.steps.max() ?? 0,
           percentile(s.clock, 0.99), s.clock.max() ?? 0, s.steps.count, s.rows, s.faces, s.faceMs, Double(s.moved), s.heightChanges, s.boxChanges)
}

/// A process sample of the main thread while the list scrolls, to see where the time goes.
private func sample(to name: String, seconds: Int) -> Process? {
    guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return nil }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
    task.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "\(seconds)", "5", "-mayDie", "-file", "\(folder)/\(name).txt"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    return (try? task.run()) == nil ? nil : task
}

@Suite(.serialized)
@MainActor
struct ActorListScrollTests {
    @Test(arguments: [40, 100, 300])
    func theListScrollsSmoothly(_ count: Int) async throws {
        let menu = try Menu(Made.ais(count))
        defer { menu.close() }
        try await menu.wait(700)
        try #require(menu.farthest > 0, "the list has to scroll")
        say("\(count) AIs, load \(load()): opened in \(Int(menu.openedMs)) ms of main thread, \(menu.rowsAtOpen) rows built; content \(Int(menu.list?.documentView?.frame.height ?? 0)) pt, seen \(Int(menu.list?.contentSize.height ?? 0)) pt")

        let idle = try await menu.rest(3000)  // no longer does a row of them go without a blink
        say("\(count) AIs idle: \(idle.rows) rows built, \(idle.faces) faces drawn in 3 s; main thread \(Int(idle.mainMsPerSecond)) ms each second, process \(Int(idle.processMsPerSecond)) ms")
        #expect(idle.faces > 0, "nothing moves in this window, so the numbers do not stand for the menu")

        let scrolled = try await scrollByScript(menu, seconds: 5)
        say("\(count) AIs scrolling, load \(load()): \(line(scrolled))")
        #expect(scrolled.moved < 0.5, "content moved by itself while scrolling")
        if isAlone {
            #expect(percentile(scrolled.steps, 0.99) < 16)
            if count <= 100 { #expect((scrolled.steps.max() ?? 0) < 16) }
        }
        #expect(menu.rowsAtOpen < 40, "rows that can't be seen are built")
    }

    /// What happens to the rows and to their places when AIs change, join and leave under a list that is scrolled.
    @Test func aChangeMovesNothingAndBuildsOnlyItsRow() async throws {
        var ais = Made.ais(40)
        let menu = try Menu(ais)
        defer { menu.close() }
        try await menu.wait(500)
        menu.scroll(to: 900)
        try await menu.wait(500)

        /// No row that is seen and did not change may be built again. One just out of sight may come into reach anew.
        func happens(_ what: String, changes: [String] = [], _ change: () -> Void) async throws {
            let before = try #require(menu.firstSeen())
            let there = Set(menu.seen().map(\.id))
            let first = menu.probe.built.count
            let began = threadMs()
            change()
            menu.draw()
            let ms = threadMs() - began
            try await menu.wait(400)
            let after = menu.places()[before.id]?.minY
            let moved = after.map { abs($0 - before.y) }
            let built = menu.probe.built.dropFirst(first)
            let again = Set(built).intersection(there).subtracting(changes)
            say("\(what): \(built.count) rows built, \(again.count) of them unchanged ones built again, \(String(format: "%.1f", ms)) ms, what was seen moved \(moved.map { String(format: "%.1f pt", Double($0)) } ?? "out of sight")")
            #expect((moved ?? .infinity) < 0.5, "\(what) moved the list")
            #expect(again.isEmpty, "\(what) built \(again.count) unchanged rows again")
        }

        let chats: [[String: Any]] = (0..<40).map { ["id": "chat-\($0)", "state": "working", "kind": "work", "say": "Reading", "since_ms": 1.0] }
        // Every row says in words what its AI does, so each of them has something new to show.
        try await happens("every AI's word changes (ais:doing)", changes: ais.map(\.id)) {
            menu.state.handleCoordinatorActivityEvent(type: "ais:doing", payload: ["rows": chats])
        }
        try await happens("the same words arrive again (ais:doing)") {
            menu.state.handleCoordinatorActivityEvent(type: "ais:doing", payload: ["rows": chats])
        }
        // The service counts how long each AI has been quiet, so a list that arrives again is never quite the same.
        menu.state.handleCoordinatorActivityEvent(type: "actors:updated", payload: Made.sent(ais, quietFor: 5))
        try await menu.wait(400)
        var told = 0
        let listening = menu.state.objectWillChange.sink { _ in told += 1 }
        try await happens("the whole list arrives again (actors:updated), only the quiet seconds counted on") {
            menu.state.handleCoordinatorActivityEvent(type: "actors:updated", payload: Made.sent(ais, quietFor: 10))
        }
        listening.cancel()
        say("the same list again told the popover to draw \(told) times")
        #expect(told == 0)
        // Somebody else changed. For the others only the seconds went on, and that is not news.
        let titled = ais.map { var ai = $0; if ai.id == ais[2].id { ai.sessionTitle = "Something new" }; return ai }
        let before = menu.state.actors
        menu.state.handleCoordinatorActivityEvent(type: "actors:updated", payload: Made.sent(titled, quietFor: 15))
        #expect(zip(before, menu.state.actors).filter { $0 != $1 }.map(\.0.id) == [ais[2].id])
        ais = menu.state.actors
        try await happens("one AI starts working on something", changes: [ais[30].id]) {
            menu.state.handleCoordinatorActivityEvent(type: "actor:update", payload: ["id": ais[30].id, "working_on": "reading"])
            ais = menu.state.actors
        }
        try await happens("an AI further along starts speaking", changes: [ais[33].id]) {
            ais[33].speaking = true
            menu.state.actors = ais
        }
        ais[33].speaking = false
        menu.state.actors = ais
        try await menu.wait(400)
        try await happens("an AI joins at the front of the list") {
            ais.insert(Made.ai(77, speaking: true), at: 0)
            menu.state.actors = ais
        }
        try await happens("an AI before what is seen leaves") {
            ais.removeAll { $0.id == Made.ai(1).id }
            menu.state.actors = ais
        }
        try await happens("an AI before what is seen gets a longer title", changes: [Made.ai(2).id]) {
            if let i = ais.firstIndex(where: { $0.id == Made.ai(2).id }) {
                ais[i].sessionTitle = "A much longer title that takes two lines beside the name of this AI"
            }
            menu.state.actors = ais
        }
    }

    /// A still finger while the list moves under the pointer: what hovering builds.
    @Test func thePointerPassingOverTiles() async throws {
        let menu = try Menu(Made.ais(40), still: true)
        defer { menu.close() }
        try await menu.wait(500)
        let list = try #require(menu.list)
        let frame = menu.window.convertToScreen(list.convert(list.bounds, to: nil))
        let first = menu.probe.built.count
        for step in 0..<40 {
            menu.point(at: CGPoint(x: frame.minX + 72, y: frame.maxY - 10 - CGFloat(step) * 12))
            try await menu.wait(20)
        }
        let built = menu.probe.built.dropFirst(first)
        say("the pointer crosses \(Int(frame.height)) pt of tiles: \(built.count) rows built for \(Set(built).count) tiles (0 means a made-up pointer is not heard here)")
    }

    /// While a person scrolls, the list under their fingers stays as it was. When they stop, the change shows and what
    /// they were looking at has not moved.
    @Test func theListHoldsStillWhileSomebodyScrolls() async throws {
        var ais = Made.ais(40)
        let menu = try Menu(ais)
        defer { menu.close() }
        try await menu.wait(500)
        menu.scroll(to: 900)
        try await menu.wait(500)
        let list = try #require(menu.list)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list)
        try await menu.wait(200)
        let before = try #require(menu.firstSeen())
        let height = list.documentView?.frame.height ?? 0
        ais.removeAll { $0.id == Made.ai(1).id }
        ais.append(Made.ai(88))
        menu.state.actors = ais
        try await menu.wait(400)
        let during = menu.places()[before.id]?.minY
        let heightDuring = list.documentView?.frame.height ?? 0
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: list)
        try await menu.wait(400)
        let after = menu.places()[before.id]?.minY
        say("a list that changes under a scroll: moved \(during.map { Double(abs($0 - before.y)) } ?? -1) pt during it and \(after.map { Double(abs($0 - before.y)) } ?? -1) pt after; content \(Int(height)) pt, \(Int(heightDuring)) during, \(Int(list.documentView?.frame.height ?? 0)) after")
        #expect(abs((during ?? .infinity) - before.y) < 0.5 && heightDuring == height, "the list changed while somebody scrolled it")
        #expect(abs((after ?? .infinity) - before.y) < 0.5, "what was seen moved when the change showed")
    }

    /// Where the time of a step goes, taken one thing at a time.
    @Test func whereTheTimeGoes() async throws {
        let configurations: [(String, [ActorSeen], String, Bool)] = [
            ("100 working: faces and spinning rings", Made.ais(100), "illustrated-character", false),
            ("100 not on the call: faces, no rings", Made.ais(100, onCall: false), "illustrated-character", false),
            ("100 held still: no faces or rings move", Made.ais(100), "illustrated-character", true),
            ("100 working with picture-pack faces", Made.ais(100), "dimensional-studio", false),
        ]
        for (index, (what, ais, style, still)) in configurations.enumerated() {
            let menu = try Menu(ais, style: style, still: still)
            try await menu.wait(700)
            let idle = try await menu.rest(1500)
            let watching = index == 0 ? sample(to: "sample-of-scrolling-100", seconds: 4) : nil
            let scrolled = try await scrollByScript(menu, seconds: 4)
            watching?.waitUntilExit()
            say("\(what): idle main \(Int(idle.mainMsPerSecond)) ms/s, \(idle.faces) faces in 1.5 s | \(line(scrolled))")
            menu.close()
        }
        let ais = Made.ais(300)
        for count in [40, 100, 300] {
            let began = threadMs()
            for _ in 0..<5 { _ = PopoverView.distinctAvatarKeys(for: Array(ais.prefix(count))) }
            say("picking \(count) distinct faces takes \(String(format: "%.1f", (threadMs() - began) / 5)) ms each time the list is rebuilt")
        }
    }

    @Test func nothingDrawsWhileTheMenuIsClosed() async throws {
        let menu = try Menu(Made.ais(40))
        try await menu.wait(700)
        menu.window.seen = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: menu.window)
        try await menu.wait(500)
        let covered = try await menu.rest(2000)
        say("40 AIs, menu kept but not seen: \(covered.faces) faces drawn, \(covered.rows) rows built in 2 s; main thread \(Int(covered.mainMsPerSecond)) ms each second")
        #expect(covered.faces == 0, "something moves in a menu nobody can see")
        if isAlone { #expect(covered.mainMsPerSecond < 30) }
        menu.close()
        // Among all the other tests somebody always draws. That is not this menu, so it must not count.
        let another = try Menu(Made.ais(20))
        defer { another.close() }
        try await Task.sleep(for: .milliseconds(500))
        let before = another.probe.faces
        let closed = try await menu.rest(2000)
        #expect(another.probe.faces > before, "the other menu rests, so this shows nothing")
        say("40 AIs, menu closed: \(closed.faces) faces drawn, \(closed.rows) rows built in 2 s; main thread \(Int(closed.mainMsPerSecond)) ms each second")
        #expect(closed.faces == 0 && closed.rows == 0)
    }

    @Test(arguments: [false, true])
    func picturesOfTheList(_ dark: Bool) async throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        var ais = Made.ais(30)
        ais[1].speaking = true
        ais[3].on_call = false
        ais[4].sessionTitle = nil
        let menu = try Menu(ais, still: true, dark: dark)
        defer { menu.close() }
        for (name, y) in [("start", CGFloat(0)), ("scrolled", 430), ("end", 100_000)] {
            try await menu.wait(400)
            menu.scroll(to: min(y, menu.farthest))
            try await menu.wait(400)
            let view = try #require(menu.window.contentView)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "\(folder)/list-\(dark ? "dark" : "light")-\(name).png"))
        }
    }
}
