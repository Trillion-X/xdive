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

    private func make(_ actors: [ActorSeen]) -> (AppState, SurfaceViewerController, AIDesktops, PretendMac, () -> Void) {
        let suite = "ai.xdive.desktops.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let state = AppState(store: store)
        state.actors = actors
        let mac = PretendMac()
        let desktops = AIDesktops.pretend(mac)
        let viewer = SurfaceViewerController(appState: state, surfaceHub: ActorSurfaceStreamHub(desktops: desktops, captureBackend: mac))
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
