import AppKit
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

/// Desktops that open at once and show a drawn picture. Nothing real is made, captured or moved.
final class PretendMac: VirtualDisplayBackend, ActorSurfaceCaptureBackend, SurfacePlaces, WindowMover, @unchecked Sendable {
    var standing: [PlacedWindow] = []
    var movesWindows = true
    private(set) var moved: [(CGWindowID, CGRect)] = []
    func move(_ window: PlacedWindow, to frame: CGRect) async -> Bool {
        guard movesWindows, let n = standing.firstIndex(where: { $0.windowID == window.windowID }) else { return false }
        moved.append((window.windowID, frame))
        standing[n] = window.at(frame)
        return true
    }
    func bringForward(_ window: PlacedWindow) async {}
    func giveKeys(to window: PlacedWindow) async {}
    func openWindow(pid: pid_t, places: any SurfacePlaces) async -> NewWindow { .none }

    private let lock = NSLock()
    private var next: CGDirectDisplayID = 9000
    private var asks: [(id: String, edge: Int, fps: Int)] = []
    private var stopped = 0
    /// The pictures are asked for on other threads while a test looks here.
    var asked: [(id: String, edge: Int, fps: Int)] { lock.withLock { asks } }
    var running: Int { lock.withLock { asks.count - stopped } }
    var isAvailable: Bool { true }
    var hasScreenRecordingAccess: Bool { true }

    func createDisplay(actorID: String, spec: VirtualDisplaySpec, onTerminated: (@Sendable () -> Void)?) -> VirtualDisplayHandle? {
        lock.withLock { next += 1; return VirtualDisplayHandle(actorID: actorID, displayID: next, spec: spec) }
    }
    func destroyDisplay(_ handle: VirtualDisplayHandle) { handle.invalidate() }
    /// The last one asked for never gets ready, to show "Starting".
    var neverReady: Set<CGDirectDisplayID> = []
    func frame(displayID: CGDirectDisplayID) -> CGRect? { neverReady.contains(displayID) ? nil : CGRect(x: -1280, y: 0, width: 1280, height: 800) }
    func windows() -> [PlacedWindow] { standing }
    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { [] }
    func startWindowStream(actorID: String, candidate: ActorSurfaceWindowCandidate, maxEdgePx: Int, maxFPS: Int,
                           onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? { nil }
    func startDisplayStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int,
                            onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        lock.withLock { asks.append((actorID, maxEdgePx, maxFPS)) }
        onFrame(ActorSurfaceFrame(actorID: actorID, providerID: "virtual_display", image: Self.picture(label), appName: label, displayID: displayID))
        return ActorSurfaceStreamToken { [self] in lock.withLock { stopped += 1 } }
    }

    /// A small drawn desktop with one window, so the wall can be looked at.
    static func picture(_ name: String) -> CGImage {
        let c = CGContext(data: nil, width: 960, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dark = name.contains("Build")
        c.setFillColor(dark ? CGColor(red: 0.2, green: 0.23, blue: 0.28, alpha: 1) : CGColor(red: 0.86, green: 0.88, blue: 0.85, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 960, height: 600))
        c.setFillColor(dark ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 1, alpha: 1))
        c.fill(CGRect(x: 130, y: 90, width: 700, height: 430))
        for line in 0..<9 {
            c.setFillColor(dark ? CGColor(gray: 0.7, alpha: 0.8) : CGColor(gray: 0.3, alpha: line == 0 ? 0.9 : 0.35))
            c.fill(CGRect(x: 160, y: 470 - line * 40, width: line == 0 ? 220 : 300 + (line * 83) % 320, height: line == 0 ? 18 : 10))
        }
        return c.makeImage()!
    }
}

extension AIDesktops {
    /// As many at once as a test wants: no real screen changes.
    static func pretend(_ mac: PretendMac) -> AIDesktops {
        let desktops = AIDesktops(backend: mac, places: mac, mover: mac)
        (desktops.mostInAMinute, desktops.beat) = (.max, .milliseconds(1))
        return desktops
    }
}

extension PlacedWindow {
    func at(_ frame: CGRect) -> PlacedWindow { PlacedWindow(windowID: windowID, pid: pid, appName: appName, title: title, frame: frame) }
}

@MainActor
@Suite struct DesktopWallTests {
    private func ai(_ id: String, _ name: String, _ work: String?, speaking: Bool = false) -> ActorSeen {
        ActorSeen(id: "present:\(id)", name: name, voice: "af_heart", working_on: work, speaking: speaking, provider: "claude", on_call: true)
    }

    private func friend(_ computer: String?, _ who: String) -> SharedScreen {
        SharedScreen(id: "\(who)/screen", name: who, computer: computer) {
            let view = NSImageView(image: NSImage(cgImage: PretendMac.picture("Safari"), size: .zero))
            view.imageScaling = .scaleProportionallyUpOrDown
            return view
        }
    }

    private func friendTile(_ computer: String?, _ who: String) -> SurfaceTile { .fromShared(friend(computer, who)) }

    private func computer(_ name: String, ssh: [String]? = ["/usr/bin/false"], screen: Bool = false, _ state: ComputerNow.State = .answers, _ last: ComputerAnswer? = ComputerAnswer()) -> ComputerNow {
        ComputerNow(entry: OwnComputer(name: name, ssh: ssh, screen: screen), state: state, last: last)
    }

    private func job(_ what: String, _ seconds: Double?, _ lines: [String] = []) -> ComputerAnswer.Job { .init(what: what, seconds: seconds, lines: lines) }

    private func make(_ actors: [ActorSeen], _ computers: OwnComputers? = nil) -> (AppState, SurfaceViewerController, AIDesktops, PretendMac, () -> Void) {
        let suite = "ai.xdive.desktops.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let state = AppState(store: store)
        state.actors = actors
        let mac = PretendMac()
        let desktops = AIDesktops.pretend(mac)
        let viewer = SurfaceViewerController(appState: state, surfaceHub: ActorSurfaceStreamHub(desktops: desktops, computers: computers, captureBackend: mac))
        return (state, viewer, desktops, mac, { withExtendedLifetime(state) { viewer.stop() }; store.removePersistentDomain(forName: suite) })
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }

    @Test func thisComputerStandsFirstAndEveryOtherOneHasItsOwnColumn() {
        let mine = SurfaceTile.fromDesktop(AIDesktop(id: "desktop:1", name: "Inbox"), owner: nil, feedState: nil, frame: nil)
        let columns = DesktopWall.columns([friendTile("Studio", "Sam"), mine, friendTile(nil, "Ana"), friendTile("Studio", "Sam 2")])
        #expect(columns.map(\.title) == ["This Mac", "Ana's computer", "Studio"])
        #expect(columns.map(\.tiles.count) == [1, 1, 2])
    }

    @Test func thePersonsOwnComputersStandInTheirOrderBeforeFriends() {
        let mine = SurfaceTile.fromDesktop(AIDesktop(id: "desktop:1", name: "Inbox"), owner: nil, feedState: nil, frame: nil)
        let own = [computer("Windows PC"), computer("Laptop", ssh: nil), computer("Build 1")].map(SurfaceTile.fromComputer)
        let columns = DesktopWall.columns([friendTile("Attic", "Sam"), mine] + own)
        #expect(columns.map(\.title) == ["This Mac", "Windows PC", "Build 1", "Attic"])
        #expect(columns.map(\.tiles.count) == [2, 1, 1, 1], "this Mac's own entry stands with its desktops")
    }

    @Test func underAComputerStandsWhatItDoesAndSinceWhen() {
        func says(_ state: ComputerNow.State, _ last: ComputerAnswer?) -> [String?] {
            let lines = DesktopWall.lines(.fromComputer(computer("Build 1", state, last)))
            return [lines.first, lines.second]
        }
        let programs = ["swift-frontend", "node", "clang", "ld"].enumerated().map { ComputerAnswer.Program(name: $1, share: 90, seconds: Double(60 * (4 + $0))) }
        let answered = ComputerAnswer(jobs: [job("Night build", 32 * 60)])
        #expect(says(.answers, answered) == ["Night build", "32 min"])
        #expect(says(.answers, ComputerAnswer(jobs: [job("Night build", 32 * 60), job("Tests", 5), job("Upload", nil)], programs: programs)) == ["Night build", "32 min, and 2 more"])
        #expect(says(.answers, ComputerAnswer(jobs: [job("Night build", nil)])) == ["Night build", nil])
        #expect(says(.answers, ComputerAnswer(programs: programs)) == ["At work: swift-frontend, node, clang", "7 min"])
        #expect(says(.answers, ComputerAnswer(ready: ["Listening"])) == ["Nothing to do right now", nil])
        #expect(says(.asking, nil) == ["Asking…", nil])
        #expect(says(.silent, answered) == ["No answer since \(answered.at.formatted(date: .omitted, time: .shortened))", nil])
        #expect(says(.silent, nil) == ["It doesn't answer", nil])
    }

    @Test func timesAreSaidAsAPersonSaysThem() {
        let said: [(Double, String)] = [(-5, "under a minute"), (59, "under a minute"), (60, "1 min"), (7 * 60 + 50, "7 min"), (3600, "1 h"), (3 * 3600 + 1800, "3 h"), (86400, "1 day"), (2.5 * 86400, "2 days")]
        for (seconds, words) in said { #expect(DesktopWall.time(seconds) == words) }
        #expect(DesktopWall.time(.greatestFiniteMagnitude).hasSuffix("days"), "another computer can say any number")
    }

    @Test func underAnAIsPictureStandsWhatItDoesAndThenWho() {
        let busy = SurfaceTile.fromDesktop(AIDesktop(id: "desktop:1", name: "Inbox"), owner: ai("n", "Nova", "Answering Acme"), feedState: nil, frame: nil)
        let quiet = SurfaceTile.fromDesktop(AIDesktop(id: "desktop:2", name: "Budget"), owner: nil, feedState: nil, frame: nil)
        #expect(DesktopWall.lines(busy).first == DesktopWall.doing(busy) && DesktopWall.lines(busy).second == "Inbox")
        #expect(DesktopWall.lines(quiet).first == "Budget" && DesktopWall.lines(quiet).second == nil)
        #expect(DesktopWall.lines(quiet, words: "Notes is here now").first == "Notes is here now")
    }

    @Test func searchFindsAComputerByItsNameAndItsWork() {
        let busy = DesktopWall.words(for: .fromComputer(computer("Build 1", .answers, ComputerAnswer(jobs: [job("Night build", 60), job("Upload", 5)], programs: [.init(name: "node", share: 80, seconds: 9)]))), status: .idle)
        for typed in ["build 1", "night", "upload", "node", "working"] { #expect(DesktopWall.matches(typed, busy), "\(typed)") }
        #expect(!DesktopWall.matches("resting", busy) && !DesktopWall.matches("idle", busy))
        let idle = DesktopWall.words(for: .fromComputer(computer("Build 2")), status: .idle)
        #expect(DesktopWall.matches("resting", idle) && DesktopWall.matches("idle", idle) && !DesktopWall.matches("working", idle))
        let silent = DesktopWall.words(for: .fromComputer(computer("Build 2", .silent)), status: .idle)
        #expect(!DesktopWall.matches("idle", silent) && !DesktopWall.matches("working", silent), "nobody knows what it does now")
    }

    @Test func onlyComputersInSightAreAskedAndNoneIsAPersonInTheRoom() async throws {
        let answers = "while read q; do echo '{\"busy\":0,\"jobs\":[],\"programs\":[],\"ready\":[],\"picture\":0}'; done"
        let own = OwnComputers(["Studio Mac", "Build 1"].map { OwnComputer(name: $0, ssh: ["/bin/sh", "-c", answers], screen: $0 == "Studio Mac") }, pace: .init(wall: 0.02, open: 0.02), script: "")
        let (_, viewer, _, _, done) = make([ai("n", "Nova", nil), ai("k", "Kai", nil)], own)
        defer { done() }
        viewer.showsOnlyFriends = true
        func asked(_ n: Int) async throws -> Bool {
            // What was on its way when it was closed may still come.
            try await Task.sleep(for: .milliseconds(100))
            let before = own.all[n].version
            try await Task.sleep(for: .milliseconds(400))
            return own.all[n].version > before
        }
        viewer.open(actors: [])
        #expect(viewer.wallTiles().map(\.title) == ["Studio Mac", "Build 1"] && viewer.quietActors().isEmpty)
        #expect(viewer.showsOwnScreen, "it stays out of recordings")
        try await until { own.all.allSatisfy { $0.state == .answers } }

        let one = UUID(), other = UUID()
        viewer.setSeen(true, viewer.wallTiles()[1], by: one)
        viewer.setSeen(true, viewer.wallTiles()[1], by: other)
        viewer.setSeen(false, viewer.wallTiles()[1], by: one)
        #expect(try await asked(1), "it only changed its row")
        viewer.setSeen(false, viewer.wallTiles()[1], by: other)
        #expect(try await asked(0))
        #expect(try await !asked(1))
        viewer.focusTile(viewer.wallTiles()[1])
        #expect(viewer.openTile()?.title == "Build 1" && viewer.showsOwnScreen, "the other screen may still be fading out")
        #expect(try await asked(1))
        #expect(try await !asked(0))
        viewer.setWindowSeen(false)
        #expect(try await !asked(1))
        viewer.setWindowSeen(true)
        viewer.showWall()
        #expect(try await asked(0))

        viewer.isRoom = true
        viewer.open(actors: [])
        #expect(viewer.wallTiles().isEmpty && !viewer.showsOwnScreen, "a computer is nobody")
        #expect(try await !asked(0))
        viewer.isRoom = false
        viewer.showsOnlyFriends = false
        viewer.chosenActorIDs = ["present:n"]
        #expect(viewer.wallTiles().isEmpty, "a wall for a few AIs is only about them")
    }

    @Test func theScreenOfAnOwnComputerStaysOutOfRecordings() throws {
        _ = NSApplication.shared
        let own = OwnComputers(["Studio Mac", "Build 1"].map { OwnComputer(name: $0, ssh: ["/usr/bin/false"], screen: $0 == "Studio Mac") })
        let (state, _, desktops, mac, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: ActorSurfaceStreamHub(desktops: desktops, computers: own, captureBackend: mac))
        viewer.controller.showsOnlyFriends = true
        viewer.show(actors: [])
        defer { viewer.close() }
        let window = try #require(viewer.window)
        #expect(window.sharingType == NSWindow.SharingType.none && window.accessibilityLabel() == "Every computer")
        viewer.controller.focusTile(viewer.controller.wallTiles()[1])
        #expect(window.sharingType == NSWindow.SharingType.none, "the other screen may still be fading out")
    }

    @Test func withoutOwnComputersNothingIsThere() {
        let (_, viewer, _, _, done) = make([])
        defer { done() }
        viewer.showsOnlyFriends = true
        viewer.open(actors: [])
        #expect(viewer.computers.isEmpty && viewer.wallTiles().isEmpty && !viewer.showsOwnScreen)
    }

    @Test func moreComputersThanFitStandInEvenRows() {
        for (count, slots, inRow) in [(4, 4, 4), (6, 4, 3), (5, 4, 3), (6, 2, 2), (3, 1, 1), (0, 4, 1)] {
            #expect(DesktopWall.inRow(count, slots: slots) == inRow, "\(count) computers, room for \(slots)")
        }
    }

    @Test func roomGoesWhereThePicturesAreMostStacked() {
        #expect(DesktopWall.widths([5], slots: 3) == [3])
        #expect(DesktopWall.widths([2], slots: 6) == [2])
        #expect(DesktopWall.widths([6, 1, 2], slots: 5) == [3, 1, 1])
        #expect(DesktopWall.widths([1, 1, 1, 1], slots: 2) == [1, 1, 1, 1], "never none")
        #expect(DesktopWall.widths([], slots: 4) == [])
    }

    @Test func searchFindsWhoWhereWhatAndWhoNeedsMe() {
        let tile = SurfaceTile.fromDesktop(AIDesktop(id: "desktop:1", name: "Inbox"), owner: ai("n", "Nova", "Answering Acme"), feedState: nil, frame: nil)
        for typed in ["inbox", "nova", "acme", "this mac", "nova working", "INBOX acme"] {
            #expect(DesktopWall.matches(typed, DesktopWall.words(for: tile, status: .working)), "\(typed)")
        }
        #expect(DesktopWall.matches("needs me", DesktopWall.words(for: tile, status: .needsYou)))
        #expect(!DesktopWall.matches("needs me", DesktopWall.words(for: tile, status: .working)))
    }

    @Test func aNewDesktopIsOnTheWallAtOnceAndOnlyWhatIsSeenIsCaptured() async throws {
        let nova = ai("n", "Nova", "Answering Acme"), kai = ai("k", "Kai", nil)
        let (_, viewer, desktops, mac, done) = make([nova, kai])
        defer { done() }
        viewer.open(actors: [nova, kai])
        #expect(Set(viewer.quietActors().map(\.name)) == ["Nova", "Kai"])

        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        try await until { viewer.wallTiles().contains { $0.desktop?.id == id } }
        #expect(viewer.quietActors().map(\.name) == ["Kai"])
        try await until { viewer.frames[id] != nil && mac.running == 1 }
        #expect(mac.asked.last?.edge == 960 && mac.asked.last?.fps == 10)
        let tile = try #require(viewer.wallTiles().first)
        #expect(tile.title == "Inbox" && tile.actor.id == nova.id && tile.supportsInputRouting)

        viewer.setSeen(false, tile)
        try await until { mac.running == 0 }
        #expect(viewer.wallTiles().first?.frameImage != nil, "out of sight it keeps its last picture")
        viewer.setSeen(true, tile)
        try await until { mac.running == 1 }
        viewer.setWindowSeen(false)
        try await until { mac.running == 0 }
        viewer.setWindowSeen(true)

        viewer.focusActor(nova)
        #expect(viewer.openTile()?.desktop?.id == id, "an AI opens at its own desktop")
        try await until { mac.asked.last?.fps == PictureCare.open.fps && mac.running == 1 }
        viewer.stepIn()
        #expect(viewer.steppedIn)
        viewer.showWall()
        #expect(!viewer.steppedIn, "leaving hands it back")

        viewer.focusActor(nova)
        desktops.close(id)
        try await until { viewer.openTile() == nil && viewer.desktops.isEmpty }
        #expect(viewer.wallTiles().isEmpty)
    }

    /// Pictures to look at, written only when asked for. Drawn by a real window that is never shown.
    @Test func theWallDrawsInEveryLookAndSize() async throws {
        _ = NSApplication.shared
        let people = [ai("n", "Nova", "Answering Acme about the invoice"), ai("k", "Kai", "Adding up the third quarter"), ai("j", "Juno", "Building the app"),
                      ai("r", "Rex", "Reading three reports", speaking: true), ai("m", "Mira", nil), ai("t", "Theo", nil), ai("l", "Lena", "Checking tests")]
        let (state, viewer, desktops, mac, done) = make(people)
        defer { done() }
        viewer.open(actors: [])
        for (n, name) in ["Inbox", "Budget", "Build runner", "Research"].enumerated() { viewer.newDesktop(name: name, owner: people[n]) }
        for desktop in desktops.all { _ = await desktops.ready(desktop.id) }
        mac.neverReady = [9005]
        viewer.newDesktop(name: "Design review", owner: people[4])
        viewer.surfaceHub.shared = [friend("Sam's Studio", "Sam")]
        try await until { viewer.frames.count == 4 && viewer.wallTiles().count == 6 }
        #expect(viewer.nextOwner(people)?.name == "Theo", "the first one without a desktop")

        for (looks, dark) in [("dark", true), ("light", false)] {
            for (size, width, height) in [("large", 1240.0, 760.0), ("small", 560.0, 420.0)] {
                try draw(SurfaceViewerView(state: state, controller: viewer), "wall-\(looks)-\(size)", width, height, dark)
            }
            viewer.makingNew = true
            try draw(SurfaceViewerView(state: state, controller: viewer), "new-\(looks)", 900, 640, dark)
            viewer.makingNew = false
            viewer.focusActor(people[0])
            try draw(SurfaceViewerView(state: state, controller: viewer), "open-\(looks)", 900, 640, dark)
            viewer.stepIn()
            try draw(SurfaceViewerView(state: state, controller: viewer), "stepped-in-\(looks)", 900, 640, dark)
            viewer.focusActor(people[5])
            try draw(SurfaceViewerView(state: state, controller: viewer), "no-desktop-\(looks)", 900, 640, dark)
            viewer.showWall()
        }

        // The person's own computers, without the AIs' desktops. The window isn't open, so nobody is asked.
        let own = OwnComputers([])
        own.all = [
            computer("Studio Mac", screen: true, .answers, ComputerAnswer(busy: 64, jobs: [job("Cutting the film", 32 * 60, ["Scene 14 of 31", "Scene 15 of 31"]), job("Backup", 3 * 3600, ["812 GB of 1.2 TB"])],
                                                                          programs: [.init(name: "ffmpeg", share: 412, seconds: 1900)], ready: ["Listening", "Speaking"], picture: PretendMac.picture("Safari"))),
            computer("Build 1", .answers, ComputerAnswer(busy: 91, jobs: [job("Night build", 7 * 60, ["Compiling 212 of 640", "Compiling 213 of 640", "warning: unused variable 'edge'", "Compiling 214 of 640"])],
                                                         programs: [.init(name: "swift-frontend", share: 780, seconds: 420), .init(name: "node", share: 35, seconds: 60)], ready: ["Listening"])),
            computer("Build 2", .answers, ComputerAnswer(ready: ["Listening", "Speaking"])),
            computer("Build 3", .answers, ComputerAnswer(busy: 12, programs: [.init(name: "node", share: 88, seconds: 30)])),
            computer("Desk", .asking, nil),
            computer("Windows PC", screen: true, .silent, ComputerAnswer(jobs: [job("Rendering", 60)], picture: PretendMac.picture("Build"))),
        ]
        let (alone, wall, _, _, finished) = make([], own)
        defer { finished() }
        wall.showsOnlyFriends = true
        #expect(wall.wallTiles().count == 6 && !wall.canOpenDesktops && !wall.canTakeApps, "no new desktop while they are switched off")
        for (looks, dark) in [("dark", true), ("light", false)] {
            for (size, width, height) in [("large", 1240.0, 760.0), ("small", 560.0, 420.0)] {
                try draw(SurfaceViewerView(state: alone, controller: wall), "computers-\(looks)-\(size)", width, height, dark)
            }
            for (n, name) in [(0, "picture"), (1, "terminal")] {
                wall.focusTile(wall.wallTiles()[n])
                try draw(SurfaceViewerView(state: alone, controller: wall), "computer-open-\(name)-\(looks)", 900, 640, dark)
                wall.showWall()
            }
            wall.showBoard()
            try draw(SurfaceViewerView(state: alone, controller: wall), "computers-board-\(looks)", 1240, 760, dark)
            wall.showWall()
        }
    }

    private func draw(_ view: some View, _ name: String, _ width: Double, _ height: Double, _ dark: Bool) throws {
        let host = NSHostingView(rootView: view.environment(\.livingAvatarStatic, true).transaction { $0.animation = nil })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 8000, "\(name) is blank")
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_DESKTOPS_PICTURES"] else { return }
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
