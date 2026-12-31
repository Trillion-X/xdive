import AppKit
import Combine
import ScreenLookMacChrome
import SwiftUI
import Testing
import WebRTC
@testable import XdiveClient
import XdiveCore
import struct XdiveRoomKit.RoomFragmentLink
@testable import XdiveApp

/// Desktops that open at once and show a drawn picture. Nothing real is made, captured or moved.
final class PretendMac: VirtualDisplayBackend, ActorSurfaceCaptureBackend, SurfacePlaces, WindowMover, @unchecked Sendable {
    var standing: [PlacedWindow] = []
    var movesWindows = true
    var candidates: [ActorSurfaceWindowCandidate] = []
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
    private var lists = 0
    private var send: [String: @Sendable (ActorSurfaceFrame) -> Void] = [:]
    var windowRequests: Int { lock.withLock { lists } }
    func show(_ frame: ActorSurfaceFrame) { lock.withLock { send[frame.actorID] }?(frame) }
    func captureCallback(for id: String) -> (@Sendable (ActorSurfaceFrame) -> Void)? {
        lock.withLock { send[id] }
    }

    /// The pictures are asked for on other threads while a test looks here.
    var asked: [(id: String, edge: Int, fps: Int)] { lock.withLock { asks } }
    var running: Int { lock.withLock { asks.count - stopped } }
    var isAvailable = true
    var hasScreenRecordingAccess: Bool { true }

    func createDisplay(actorID: String, spec: VirtualDisplaySpec, onTerminated: (@Sendable () -> Void)?) -> VirtualDisplayHandle? {
        lock.withLock { next += 1; return VirtualDisplayHandle(actorID: actorID, displayID: next, spec: spec) }
    }
    func destroyDisplay(_ handle: VirtualDisplayHandle) { handle.invalidate() }
    /// The last one asked for never gets ready, to show "Starting".
    var neverReady: Set<CGDirectDisplayID> = []
    func frame(displayID: CGDirectDisplayID) -> CGRect? { neverReady.contains(displayID) ? nil : CGRect(x: -1280, y: 0, width: 1280, height: 800) }
    func windows() -> [PlacedWindow] { standing }
    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] {
        lock.withLock { lists += 1 }
        return candidates
    }
    func startWindowStream(actorID: String, candidate: ActorSurfaceWindowCandidate, maxEdgePx: Int, maxFPS: Int,
                           onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        onFrame(ActorSurfaceFrame(actorID: actorID, providerID: "desktop_independent_window", image: Self.picture(candidate.appName),
                                  appName: candidate.appName, windowTitle: candidate.title, windowID: candidate.windowID))
        return ActorSurfaceStreamToken {}
    }
    func startDisplayStream(actorID: String, displayID: CGDirectDisplayID, label: String, maxEdgePx: Int, maxFPS: Int,
                            onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void, onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        lock.withLock {
            asks.append((actorID, maxEdgePx, maxFPS))
            send[actorID] = onFrame
        }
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
@Suite(.serialized) struct DesktopWallTests {
    private func ai(_ name: String, _ work: String? = nil, speaking: Bool = false) -> ActorSeen {
        ActorSeen(id: "present:\(name)", name: name, voice: "af_heart", working_on: work, speaking: speaking,
                  provider: "claude", on_call: false, sessionId: name, atWork: work != nil)
    }

    private func friend(_ computer: String?, _ who: String) -> SharedScreen {
        SharedScreen(id: "\(who)/screen", name: who, computer: computer) {
            let view = NSImageView(image: NSImage(cgImage: PretendMac.picture("Safari"), size: .zero))
            view.imageScaling = .scaleProportionallyUpOrDown
            return view
        }
    }

    private func make(_ actors: [ActorSeen], _ computers: OwnComputers? = nil, screens: OwnScreens? = nil,
                      mine: @escaping () -> [OwnScreen] = { [] }) -> (AppState, SurfaceViewerController, AIDesktops, PretendMac, () -> Void) {
        let suite = "ai.xdive.desktops.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        _ = NSApplication.shared
        let state = AppState(store: store)
        state.overlay.opensWindows = false
        state.actors = actors
        let mac = PretendMac()
        let desktops = AIDesktops.pretend(mac)
        let hub = ActorSurfaceStreamHub(desktops: desktops, computers: computers, captureBackend: mac)
        let viewer = SurfaceViewerController(appState: state, surfaceHub: hub, ownScreens: screens, mine: mine)
        return (state, viewer, desktops, mac, { withExtendedLifetime(state) { viewer.stop() }; store.removePersistentDomain(forName: suite) })
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done())
    }

    @Test func turningOffAIDesktopsDiscardsQueuedPicturesAndLeavesTheWallOpen() async throws {
        let nova = ai("Nova", "Reviewing")
        let (state, existing, desktops, mac, done) = make([nova])
        defer { done() }
        let wall = SurfaceViewerWindowController(state: state, surfaceHub: existing.surfaceHub)
        let viewer = wall.controller
        defer { viewer.stop() }
        wall.syncAIDesktopsEnabled(true)
        let id = viewer.newDesktop(name: "Review", owner: nova)
        _ = await desktops.ready(id)
        try await until { viewer.desktops.first?.displayID != nil }
        let display = try #require(viewer.desktops.first?.displayID)
        viewer.open(actors: [nova])
        try await until { mac.running == 1 && viewer.surfaceHub.frames[id] != nil }
        let before = try #require(viewer.surfaceHub.frames[id])
        let oldCapture = try #require(mac.captureCallback(for: id))
        let late = ActorSurfaceFrame(actorID: id, providerID: "virtual_display", image: PretendMac.picture("Late"),
                                     appName: "Late", displayID: display)
        oldCapture(late)
        wall.syncAIDesktopsEnabled(false)
        await Task { @MainActor in }.value
        #expect(viewer.isVisible && viewer.openTileID == nil)
        #expect(viewer.desktops.isEmpty && desktops.all.isEmpty)
        #expect(!viewer.canOpenDesktops && mac.running == 0)
        #expect(viewer.surfaceHub.frames[id]?.capturedAt == before.capturedAt)
    }

    @Test func timesAreSaidAsAPersonSaysThem() {
        let said: [(Double, String)] = [(-5, "under a minute"), (59, "under a minute"), (60, "1 min"), (7 * 60 + 50, "7 min"), (3600, "1 h"), (3 * 3600 + 1800, "3 h"), (86400, "1 day"), (2.5 * 86400, "2 days")]
        for (seconds, words) in said { #expect(DesktopWall.time(seconds) == words) }
        #expect(DesktopWall.time(.greatestFiniteMagnitude).hasSuffix("days"), "another computer can say any number")
    }

    /// The answer says whether the wall asked for a picture, and whose chats started the jobs.
    private func remote(_ name: String, screen: Bool = false, chats: [String] = []) -> OwnComputer {
        let jobs = chats.map { #"{"what":"Night build","chat":"\#($0)","lines":[],"seconds":420}"# }.joined(separator: ",")
        let answer = """
            while read -r q; do
                case "$q" in *'edge": 0}'*) size=status;; *'edge": 640}'*) size=small;; *'edge": 1728}'*) size=large;; *) size=unknown;; esac
                echo '{"busy":30,"jobs":[\(jobs)],"programs":[],"ready":["'"$size"'"],"picture":0}'
            done
            """
        return OwnComputer(name: name, ssh: ["/bin/sh", "-c", answer], screen: screen)
    }

    private func answered(_ entries: [OwnComputer]) async throws -> OwnComputers {
        let own = OwnComputers(entries, script: "")
        defer { own.look(.nobody) }
        own.look(.wall(seen: Set(entries.map(\.name))))
        try await until { own.all.allSatisfy { $0.state == .answers } }
        return own
    }

    @Test(arguments: [0, 1, 7, 120])
    func picturesHaveRoomEvenBeforeTheWindowHasASize(_ count: Int) throws {
        for room in [CGSize.zero, CGSize(width: 260, height: 500), CGSize(width: 1440, height: 900)] {
            let kinds = Array(repeating: WallPlan.Kind.screen, count: count)
            let plan = WallPlan(kinds, in: room) { i, wide in wide / 1.6 + (i.isMultiple(of: 2) ? 48 : 76) }
            try #require(plan.frames.count == count)
            #expect(plan.size.height == (plan.frames.map(\.maxY).max() ?? 0))
            for (i, frame) in plan.frames.enumerated() {
                #expect(frame.width > 0 && frame.maxX <= max(1, room.width) && frame.minX >= 0)
                #expect(!plan.frames.prefix(i).contains { frame.intersects($0) })
                if room.width <= 260 { #expect(frame.minX == 0) }
            }
        }
    }

    @Test func thoseWithoutScreensStandBelowTheHeadingAndAllThePictures() throws {
        let kinds: [WallPlan.Kind] = [.rest, .screen, .rest, .screen, .heading]
        for room in [CGSize.zero, CGSize(width: 300, height: 500), CGSize(width: 1100, height: 700)] {
            let frames = WallPlan(kinds, in: room) { i, wide in
                kinds[i] == .screen ? wide / 1.6 + 48 : kinds[i] == .heading ? 24 : 44
            }.frames
            try #require(frames.count == kinds.count)
            #expect(frames.allSatisfy { $0.width > 0 })
            #expect(max(frames[1].maxY, frames[3].maxY) < frames[4].minY)
            #expect(frames[4].maxY < min(frames[0].minY, frames[2].minY))
            #expect(!frames[0].intersects(frames[2]))
        }
    }

    @Test func picturesThatFitExactlyStayFullSize() {
        let wide = WallPlan.screenWidths.upperBound, high = wide / 1.6 + 48
        let room = CGSize(width: 900, height: 2 * high + WallPlan.gap)
        let plan = WallPlan([.screen, .screen], in: room) { _, width in width / 1.6 + 48 }
        #expect(plan.frames.map(\.width) == [wide, wide])
        #expect(plan.size.height == room.height)
    }

    @Test func aComputerSaysWhenItLastAnsweredAndWhatItWasDoing() {
        let entry = OwnComputer(name: "Build 1", ssh: [])
        let work = ComputerAnswer(jobs: [.init(what: "Night build", seconds: 1900, lines: [])])
        func says(_ state: ComputerNow.State, _ answer: ComputerAnswer?) -> String? {
            DesktopWall.state(ComputerNow(entry: entry, state: state, last: answer))
        }
        #expect(says(.asking, nil) == "Asking…")
        #expect(says(.answers, work) == "Night build, 31 min")
        #expect(says(.answers, ComputerAnswer()) == "Nothing to do right now")
        #expect(says(.silent, work) == "No answer since \(work.at.formatted(date: .omitted, time: .shortened))")
        #expect(says(.silent, nil) == "It doesn't answer")
    }

    @Test func searchFindsJobsAndProgramsWithoutCallingASilentComputerIdle() {
        let busy = ComputerAnswer(jobs: [.init(what: "Night build", seconds: 60, lines: []), .init(what: "Upload", seconds: 5, lines: [])],
                                  programs: [.init(name: "node", share: 80, seconds: 9)])
        func words(_ state: ComputerNow.State, _ last: ComputerAnswer) -> [String] {
            let now = ComputerNow(entry: OwnComputer(name: "Build 1", ssh: []), state: state, last: last)
            return DesktopWall.words(for: WallSpot(tile: .fromComputer(now)), from: .computers) { _ in .idle }
        }
        let working = words(.answers, busy), idle = words(.answers, ComputerAnswer()), silent = words(.silent, busy)
        #expect(DesktopWall.matches("build 1 NIGHT upload node working", working))
        #expect(!DesktopWall.matches("idle", working))
        #expect(DesktopWall.matches("resting idle", idle) && !DesktopWall.matches("working", idle))
        #expect(!DesktopWall.matches("idle", silent) && !DesktopWall.matches("working", silent))
    }

    @Test func everyoneNamesThePersonAndComputersNamesTheirScreen() async throws {
        let nova = ai("Nova", "Reading notes")
        let own = OwnComputers([OwnComputer(name: "Desk")], script: nil)
        let (_, viewer, _, _, done) = make([nova], own)
        defer { done() }
        viewer.surfaceHub.shared = [friend("Studio Mac", "Sam")]
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        try await until { viewer.shared.count == 1 && viewer.desktops.first?.id == id }
        let everyone = viewer.wall().screens.map { DesktopWall.name($0, from: viewer.side) }
        #expect(everyone.map(\.first) == ["You", "Nova", "Sam"])
        #expect(everyone.map(\.place) == ["on this Mac", "on this Mac", "on Studio Mac"])
        viewer.query = "NOVA inbox this mac reading"
        #expect(viewer.wall().all.map(\.id) == ["tile:\(id)"])
        viewer.query = ""
        viewer.order = .computers
        let machines = viewer.wall().screens.map { DesktopWall.name($0, from: viewer.side) }
        #expect(machines.map(\.first) == ["This Mac", "Inbox", "Studio Mac"])
        #expect(machines.allSatisfy { $0.place == nil })
    }

    @Test func everyoneNamesEachComputerWhereTheAIWorks() async throws {
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai"]), remote("Build 1", chats: ["Kai"])])
        let kai = ai("Kai", "Writing notes")
        let (_, viewer, _, _, done) = make([kai, ai("Lena", "Reading")], own)
        defer { done() }
        let names = viewer.wall().all.map { DesktopWall.name($0, from: .everyone) }
        #expect(names.map(\.first) == ["Kai", "Lena"])
        #expect(names.map(\.place) == ["on Studio Mac and Build 1", "on this Mac"])
        let alone = try #require(viewer.wall().screens.first)
        #expect(DesktopWall.says(alone, from: .everyone) == "Writing notes")
        viewer.open(alone)
        #expect(viewer.openTile()?.actor.id == kai.id && viewer.openTile()?.computer?.id == "Studio Mac")
    }

    @Test func aPressOpensTheComputerThatWasPressed() async throws {
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai", "Juno"]), remote("Desk", screen: true, chats: ["Kai"])])
        let (_, viewer, _, _, done) = make([ai("Kai", "Writing"), ai("Juno", "Building")], own)
        defer { done() }
        let desk = try #require(viewer.wall().screens.first { $0.tile.computer?.id == "Desk" })
        #expect(desk.people.map(\.name) == ["Kai"])
        viewer.open(desk)
        #expect(viewer.openTile()?.computer?.id == "Desk")
    }

    @Test func beforeAnybodyHasAPlaceOnlyTheFirstOfThemSendPictures() async throws {
        let own = OwnComputers((1...14).map { remote("Mac \($0)", screen: true) }, pace: .init(wall: 0.02, open: 0.02), script: "")
        let (_, viewer, _, _, done) = make([], own)
        defer { done() }
        viewer.order = .computers
        let last = try #require(viewer.wallTiles().last)
        viewer.open(actors: [])
        try await until { own.all.prefix(12).allSatisfy { $0.last?.ready == ["small"] } }
        #expect(own.all.suffix(2).allSatisfy { $0.last == nil })
        viewer.stands(last, at: first, in: room, by: UUID())
        try await until { own.all.last?.last?.ready == ["small"] }
    }

    @Test func aPictureOnlyFillsItsPlaceWhenASliverIsLost() {
        let place = CGSize(width: 320, height: 200)
        #expect(DesktopWall.size(of: CGSize(width: 1728, height: 1117), in: place, fills: true).width == 320)
        #expect(DesktopWall.size(of: CGSize(width: 1728, height: 1117), in: place, fills: false).height == 200)
        #expect(DesktopWall.size(of: CGSize(width: 1920, height: 1080), in: place, fills: true).width == 320)
        #expect(DesktopWall.size(of: CGSize(width: 1080, height: 1920), in: place, fills: true).height == 200)
    }

    @Test func aSharedComputerKeepsOnePlaceAsMorePeopleJoin() async throws {
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai", "Juno", "Rex", "Theo"])])
        let (state, viewer, _, _, done) = make([ai("Kai", "Writing"), ai("Juno", "Building")], own)
        defer { done() }
        let shared = try #require(viewer.wall().screens.first)
        #expect(viewer.wall().all.count == 1 && shared.tile.isComputer)
        #expect(shared.people.map(\.name) == ["Kai", "Juno"])
        let name = DesktopWall.name(shared, from: .everyone)
        #expect(name.first == "Kai and Juno" && name.place == "on Studio Mac")
        viewer.open(shared)
        #expect(viewer.openTile()?.isComputer == true && viewer.openSpot()?.people == shared.people)
        viewer.showWall()
        viewer.stands(shared.tile, at: first, in: room, by: UUID())
        viewer.arrange(shared.id, by: CGSize(width: 36, height: 50), in: room)
        let before = try #require(viewer.board.placements[shared.id])
        state.actors.insert(ai("Rex", "Reading"), at: 0)
        #expect(viewer.wall().all.map(\.id) == [shared.id])
        #expect(viewer.wall().screens.first?.people.map(\.name) == ["Kai", "Juno", "Rex"])
        #expect(viewer.board.placements[shared.id] == before)
        viewer.board.saveNow()
        state.actors.append(ai("Theo", "Writing"))
        let four = try #require(viewer.wall().screens.first)
        #expect(DesktopWall.name(four, from: .everyone).first == "Kai, Juno and 2 others")
        viewer.order = .computers
        #expect(viewer.wall().screens.first?.people == four.people)
    }

    @Test func aRestingAIOnlyAppearsWhenSearchedFor() {
        let people = [ai("Nova", "Writing"), ai("Kai", speaking: true), ai("Theo"), ai("Mira")]
        let (state, viewer, _, _, done) = make(people)
        defer { done() }
        state.pendingDecisions = [.init(id: "pick", title: "Which one?", madeBy: "Theo")]
        #expect(Set(viewer.quietActors().map(\.name)) == ["Nova", "Kai", "Theo"])
        viewer.query = "needs me"
        #expect(viewer.quietActors().map(\.name) == ["Theo"])
        viewer.query = "MIRA"
        #expect(viewer.quietActors().map(\.name) == ["Mira"])
        viewer.query = ""
        #expect(!viewer.quietActors().contains { $0.name == "Mira" })
    }

    @Test func aChosenWindowComesBeforeTheComputerAndADesktopBeforeBoth() async throws {
        let nova = ai("Nova", "Reading notes")
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Nova"])])
        own.all[0].last?.picture = PretendMac.picture("Notes")
        let (_, viewer, _, mac, done) = make([nova], own)
        defer { done() }
        let studio = try #require(viewer.wall().screens.first)
        let name = DesktopWall.name(studio, from: .everyone)
        #expect(name.first == "Nova" && name.place == "on Studio Mac")
        #expect(studio.people == [nova] && studio.tile.computer?.last?.picture != nil)
        let notes = ActorSurfaceWindowCandidate(windowID: 42, appName: "Notes", bundleIdentifier: "com.apple.Notes", title: "Inbox", bounds: CGRect(origin: .zero, size: room))
        mac.candidates = [notes]
        viewer.attachWindow(notes, for: nova)
        try await until { viewer.wallTiles().first?.windowID == 42 }
        viewer.open(actors: [])
        try await until { viewer.frames[nova.id]?.windowID == 42 }
        #expect(viewer.wall().all.count == 1 && viewer.wallTiles().first?.computer == nil)
        #expect(viewer.wallTiles().first?.picture === viewer.frames[nova.id]?.image)
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        try await until { viewer.wallTiles().first?.desktop?.id == id && viewer.frames[id] != nil }
        #expect(viewer.wall().all.count == 1 && viewer.wallTiles().first?.picture === viewer.frames[id]?.image)
        viewer.focusActor(nova)
        #expect(viewer.openTile()?.desktop?.id == id)
    }

    @Test func theSamePeopleWorkOnBuildOneFromEitherSideWithoutAPicture() async throws {
        let own = try await answered([remote("Build 1", chats: ["Nova", "Kai"])])
        let (_, viewer, _, _, done) = make([ai("Nova", "Writing"), ai("Kai", "Building"), ai("Lena", "Reading")], own)
        defer { done() }
        let there = viewer.wall().rest.filter { DesktopWall.name($0, from: .everyone).place == "on Build 1" }
        #expect(there.map(\.tile.actor.name) == ["Nova", "Kai"] && viewer.wallTiles().isEmpty)
        viewer.order = .computers
        let build = try #require(viewer.wall().rest.first { $0.tile.title == "Build 1" })
        #expect(build.people.map(\.id) == there.map(\.tile.actor.id))
        viewer.query = "nova night build"
        #expect(viewer.wall().all.map(\.id) == [build.id])
    }

    @Test func seatsStayPutUntilTheWallReopens() {
        let (state, viewer, _, _, done) = make([ai("Nova", "Writing"), ai("Kai", "Building"), ai("Theo")])
        defer { done() }
        state.pendingDecisions = [.init(id: "pick", title: "Which one?", madeBy: "Theo")]
        viewer.open(actors: [])
        #expect(viewer.quietActors().map(\.name) == ["Theo", "Nova", "Kai"])
        state.actors[1].speaking = true
        #expect(viewer.quietActors().map(\.name) == ["Theo", "Nova", "Kai"])
        state.actors.insert(ai("Juno", "Reading"), at: 0)
        state.pendingDecisions = [.init(id: "pick", title: "Which one?", madeBy: "Juno")]
        #expect(viewer.quietActors().map(\.name) == ["Nova", "Kai", "Juno"])
        viewer.stop()
        viewer.open(actors: [])
        #expect(viewer.quietActors().map(\.name) == ["Juno", "Kai", "Nova"])
    }

    /// What to call for each picture so that it ends by itself, as when a screen goes away.
    @MainActor private final class Ends {
        var all: [@Sendable () -> Void] = []
        func add(_ one: @escaping @Sendable () -> Void) { all.append(one) }
    }

    private let room = CGSize(width: 800, height: 600)
    private let first = CGRect(x: 24, y: 16, width: 320, height: 220)

    @Test func lettingGoMovesOnlyTheOneInHand() throws {
        let (_, viewer, _, _, done) = make([ai("Nova", "Reading"), ai("Kai", "Writing")])
        defer { done() }
        let nova = try #require(viewer.wall().rest.first { $0.tile.actor.name == "Nova" })
        let kai = try #require(viewer.wall().rest.first { $0.tile.actor.name == "Kai" })
        let second = first.offsetBy(dx: 350, dy: 0)
        viewer.stands(nova.tile, at: first, in: room, by: UUID())
        viewer.stands(kai.tile, at: second, in: room, by: UUID())
        #expect(!viewer.isArranged)
        viewer.arrange(nova.id, by: CGSize(width: 50, height: 100), in: room)
        let board = viewer.board
        #expect(viewer.isArranged && board.panOffset == .zero && board.zoom == 1)
        func whereOnScreen(_ id: String) throws -> CGRect {
            let place = try #require(board.placements[id])
            let origin = SpatialCanvasMath.canvasToScreen(place.frame.origin, panOffset: board.panOffset, zoom: board.zoom, viewportSize: room)
            return CGRect(origin: origin, size: place.frame.size)
        }
        #expect(try whereOnScreen(nova.id) == first.offsetBy(dx: 50, dy: 100))
        #expect(try whereOnScreen(kai.id) == second)
        board.saveNow()
    }

    @Test func eachSideRemembersItsOwnBoardAndCleanUpLasts() throws {
        let own = OwnComputers([OwnComputer(name: "Desk")], script: nil)
        let (state, viewer, _, _, done) = make([], own)
        defer { done() }
        let tile = try #require(viewer.wallTiles().first)
        viewer.stands(tile, at: first, in: room, by: UUID())
        viewer.arrange(tile.id, by: CGSize(width: 36, height: 50), in: room)
        let everyone = viewer.board.placements
        #expect(!everyone.isEmpty)
        viewer.query = "this mac"
        #expect(!viewer.isArranged && viewer.wallTiles().count == 1)
        viewer.arrange(tile.id, by: CGSize(width: 90, height: 90), in: room)
        viewer.query = ""
        #expect(viewer.isArranged && viewer.board.placements == everyone)
        viewer.board.saveNow()
        viewer.order = .computers
        #expect(!viewer.isArranged)
        viewer.stands(tile, at: first, in: room, by: UUID())
        viewer.arrange(tile.id, by: CGSize(width: 12, height: 20), in: room)
        viewer.board.saveNow()

        let next = SurfaceViewerController(appState: state, surfaceHub: viewer.surfaceHub)
        #expect(next.side == .computers && next.isArranged && next.board.placements == viewer.board.placements)
        #expect(next.board.placements != everyone)
        next.order = .everyone
        #expect(next.isArranged && next.board.placements == everyone)
        next.cleanUp()
        #expect(!next.isArranged)
        next.board.saveNow()
        let again = SurfaceViewerController(appState: state, surfaceHub: viewer.surfaceHub)
        #expect(again.side == .everyone && !again.isArranged)
        again.order = .computers
        #expect(again.isArranged && again.board.placements == viewer.board.placements)
    }

    @Test func computersWithPeopleComeFirstAndMoreArriveAPageAtATime() async throws {
        let own = try await answered([remote("Build 300", chats: ["Nova"])])
        own.have((1..<300).map { OwnComputer(name: "Build \($0)", ssh: []) } + own.all.map(\.entry))
        let (_, viewer, _, _, done) = make([ai("Nova", "Building")], own)
        defer { done() }
        viewer.order = .computers
        let page = viewer.wall()
        #expect(page.all.count == 120 && page.isMore)
        #expect(page.all.first?.tile.title == "Build 300" && page.all.first?.people.first?.name == "Nova")
        viewer.showMore()
        let two = viewer.wall()
        #expect(two.all.count == 240 && two.isMore && two.all.starts(with: page.all))
        viewer.showMore()
        let full = viewer.wall()
        #expect(full.all.count == 300 && !full.isMore)
        #expect(Set(full.all.map(\.tile.title)) == Set(own.all.map(\.id)))
        #expect(full.all.starts(with: two.all), "loading the last page keeps people in place")
    }

    @Test func aComputerCanJoinAndLeaveWhileTheWallIsOpen() async throws {
        let own = OwnComputers([], script: nil)
        let (_, viewer, _, _, done) = make([], own)
        defer { done() }
        viewer.order = .computers
        viewer.open(actors: [])
        #expect(viewer.wall().all.isEmpty)
        own.have([OwnComputer(name: "Build 1", ssh: [])])
        try await until { viewer.wall().rest.first?.tile.title == "Build 1" }
        viewer.focusTile(try #require(viewer.wall().rest.first?.tile))
        #expect(viewer.openTile()?.title == "Build 1")
        own.have([])
        try await until { viewer.openTileID == nil && viewer.wall().all.isEmpty }
        #expect(viewer.isVisible)
    }

    @Test func onlyComputersInSightSendPicturesAndTheOldViewCanLeaveLast() async throws {
        let entries = [remote("Studio Mac", screen: true)] + (1...11).map { OwnComputer(name: "Build \($0)", ssh: []) }
        let own = OwnComputers(entries + [remote("Desk", screen: true)], pace: .init(wall: 0.02, open: 0.02), script: "")
        let (_, viewer, _, _, done) = make([], own)
        defer { done() }
        viewer.order = .computers
        let studio = try #require(viewer.wallTiles().first { $0.title == "Studio Mac" })
        let desk = try #require(viewer.wallTiles().first { $0.title == "Desk" })
        let old = UUID(), new = UUID(), away = first.offsetBy(dx: 0, dy: room.height)
        viewer.stands(studio, at: away, in: room, by: UUID())
        viewer.stands(desk, at: first, in: room, by: old)
        viewer.stands(desk, at: first, in: room, by: new)
        viewer.leaves(desk, by: old)
        viewer.open(actors: [])
        try await until { own.all.first?.last?.ready == ["status"] && own.all.last?.last?.ready == ["small"] }
        #expect(viewer.wallPlaces[desk.id] == first)
        viewer.leaves(desk, by: new)
        viewer.stands(studio, at: first, in: room, by: UUID())
        try await until { own.all.first?.last?.ready == ["small"] }
        try await Task.sleep(for: .milliseconds(50))
        let before = own.all.last?.version
        try await Task.sleep(for: .milliseconds(100))
        #expect(own.all.last?.version == before && viewer.wallPlaces[desk.id] == nil)
        viewer.focusTile(desk)
        try await until { own.all.last?.last?.ready == ["large"] && own.all.first?.last?.ready == ["status"] }
        viewer.setWindowSeen(false)
        try await Task.sleep(for: .milliseconds(50))
        let paused = own.all.map(\.version)
        try await Task.sleep(for: .milliseconds(100))
        #expect(own.all.map(\.version) == paused)
        viewer.setWindowSeen(true)
        viewer.showWall()
        try await until { own.all.first?.last?.ready == ["small"] }
        viewer.isRoom = true
        viewer.open(actors: [])
        #expect(viewer.wall().all.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        let inRoom = own.all.map(\.version)
        try await Task.sleep(for: .milliseconds(100))
        #expect(own.all.map(\.version) == inRoom)
    }

    @Test func aNewDesktopIsOnTheWallAtOnceAndOnlyWhatIsSeenIsCaptured() async throws {
        let nova = ai("Nova", "Reading notes"), kai = ai("Kai", "Building")
        let (_, viewer, desktops, mac, done) = make([nova, kai])
        defer { done() }
        viewer.open(actors: [])
        #expect(Set(viewer.quietActors().map(\.name)) == ["Nova", "Kai"])
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        try await until { viewer.frames[id] != nil && mac.running == 1 }
        let tile = try #require(viewer.wallTiles().first)
        #expect(tile.desktop?.id == id && tile.actor.id == nova.id && tile.supportsInputRouting)
        #expect(viewer.quietActors().map(\.name) == ["Kai"])
        #expect(mac.asked.last?.edge == PictureCare.wall.edge && mac.asked.last?.fps == PictureCare.wall.fps)
        let old = UUID(), new = UUID()
        viewer.stands(tile, at: first, in: room, by: old)
        viewer.stands(tile, at: first, in: room, by: new)
        viewer.leaves(tile, by: old)
        #expect(viewer.wallPlaces[tile.id] == first && mac.running == 1)
        viewer.stands(tile, at: first.offsetBy(dx: room.width, dy: 0), in: room, by: new)
        try await until { mac.running == 0 }
        #expect(viewer.wallTiles().first?.picture != nil)
        viewer.stands(tile, at: first, in: room, by: new)
        try await until { mac.running == 1 }
        viewer.leaves(tile, by: new)
        try await until { mac.running == 0 }
        viewer.focusActor(nova)
        #expect(viewer.openTile()?.desktop?.id == id)
        try await until { mac.asked.last?.fps == PictureCare.open.fps && mac.running == 1 }
        viewer.setWindowSeen(false)
        try await until { mac.running == 0 }
        viewer.setWindowSeen(true)
        try await until { mac.running == 1 }
        viewer.stepIn()
        #expect(viewer.steppedIn)
        viewer.showWall()
        #expect(!viewer.steppedIn)
        viewer.focusActor(nova)
        desktops.close(id)
        try await until { viewer.openTileID == nil && viewer.desktops.isEmpty }
        #expect(viewer.wallTiles().isEmpty && viewer.quietActors().count == 2)
    }

    @Test func thisMacShowsOnlyMyScreensAndOnlyWhileIAmLooking() async throws {
        let counter = PretendMac()
        let ends = Ends()
        let screens = OwnScreens { id, care, _, ended in
            await ends.add(ended)
            return await counter.startDisplayStream(actorID: String(id), displayID: id, label: "Desk", maxEdgePx: care.edge,
                                             maxFPS: care.fps, onFrame: { _ in }, onEnded: { _ in })
        }
        let own = OwnComputers([OwnComputer(name: "Desk")], script: nil)
        let mine = OwnScreen(id: 1, frame: first), other = OwnScreen(id: 2, frame: first.offsetBy(dx: 320, dy: 0))
        var displays = [mine, other]
        let nova = ai("Nova", "Writing")
        let (_, viewer, desktops, _, done) = make([nova], own, screens: screens, mine: { displays })
        defer { done() }
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        _ = await desktops.ready(id)
        try await until { viewer.desktops.first?.displayID != nil }
        let virtual = try #require(viewer.desktops.first?.displayID)
        displays.append(OwnScreen(id: virtual, frame: first.offsetBy(dx: -320, dy: 0)))
        let desk = try #require(viewer.wallTiles().first { $0.isComputer })
        let view = UUID()
        viewer.stands(desk, at: first.offsetBy(dx: room.width, dy: 0), in: room, by: view)
        viewer.open(actors: [])
        #expect(screens.all.isEmpty && counter.asked.isEmpty)
        viewer.stands(desk, at: first, in: room, by: view)
        try await until { counter.running == 2 }
        #expect(screens.all.map(\.id) == [1, 2])
        #expect(counter.asked.allSatisfy { $0.edge == PictureCare.wall.edge })
        ends.all.first?()
        try await until { screens.hasEnded }
        viewer.setWindowSeen(false)
        viewer.setWindowSeen(true)
        try await until { counter.asked.count == 4 && counter.running == 2 && !screens.hasEnded }
        viewer.focusTile(desk)
        viewer.leaves(desk, by: view)
        try await until { counter.asked.count == 6 && counter.running == 2 }
        #expect(counter.asked.suffix(2).allSatisfy { $0.edge == PictureCare.open.edge && $0.fps == PictureCare.open.fps })
        #expect(PictureCare.open.edge > PictureCare.wall.edge)
        #expect(Set(counter.asked.map(\.id)) == ["1", "2"])
        viewer.showWall()
        try await until { screens.all.isEmpty && counter.running == 0 }
        viewer.stands(desk, at: first, in: room, by: view)
        try await until { counter.running == 2 }
        viewer.setWindowSeen(false)
        try await until { counter.running == 0 }
    }

    @Test func theMarkNamesWhatCannotSeeTheWall() {
        #expect(DesktopWall.keptOut(of: [], isShared: false) == nil)
        #expect(DesktopWall.keptOut(of: [.stream], isShared: false)?.words == "Kept out of your stream")
        #expect(DesktopWall.keptOut(of: [.recording], isShared: false)?.words == "Kept out of your recording")
        #expect(DesktopWall.keptOut(of: [.camera], isShared: false)?.words == "Kept out of your camera picture")
        #expect(DesktopWall.keptOut(of: [.unknown], isShared: false)?.words == "Kept out of OBS")
        #expect(DesktopWall.keptOut(of: [.stream, .recording], isShared: false)?.words == "Kept out of your stream and your recording")
        #expect(DesktopWall.keptOut(of: [], isShared: true)?.words == "Kept out of what you share")
        #expect(DesktopWall.keptOut(of: [], isShared: false, isSeenByAIs: true)?.words == "Kept out of what your AIs see")
        #expect(DesktopWall.keptOut(of: [.stream, .app("zoom.us"), .app("Google Chrome")], isShared: false)?.words == "Kept out of your stream, Google Chrome and zoom.us")
        #expect(DesktopWall.keptOut(of: [.nobodySays], isShared: false)?.words == "Kept out of screenshots")
        #expect(DesktopWall.keptOut(of: [.notYet], isShared: false) == nil, "Nothing is said about a moment nobody notices.")
    }

    /// Both ways of opening set the frame, publish visibility, then order the panel in.
    /// Read its intended place and move it past every display before it can appear.
    private func offscreen(_ viewer: SurfaceViewerWindowController, placed: @escaping (CGRect) -> Void = { _ in }) -> AnyCancellable {
        viewer.controller.$isVisible.sink { [weak viewer] visible in
            guard visible, let window = viewer?.window else { return }
            window.delegate = nil // Never save the offscreen position as the person’s own.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            placed(window.frame)
            let right = NSScreen.screens.map { $0.frame.maxX }.max() ?? 0
            window.setFrameOrigin(CGPoint(x: right + 2000, y: 0))
        }
    }

    @Test func theWindowStaysOutOnlyWhileARecordingRuns() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appendingPathComponent("2026-12-28 18-32-03.txt")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let watch = RecordingWatch(logs: folder, running: { [.distantPast] })
        let (state, wall, _, _, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: wall.surfaceHub, recording: watch, saysAfter: .zero)
        let hide = offscreen(viewer)
        defer { viewer.close(); hide.cancel() }
        viewer.show(actors: [])
        let window = try #require(viewer.window)
        #expect(window.sharingType == .readOnly && viewer.controller.keptOut == nil)
        try handle.write(contentsOf: Data("18:32:03.390: ==== Recording Start ====\n".utf8))
        try await until { watch.now == [.recording] }
        #expect(window.sharingType == NSWindow.SharingType.none)
        try await until { viewer.controller.keptOut?.words == "Kept out of your recording" }
        try handle.write(contentsOf: Data("18:32:04.390: ==== Recording Stop ====\n".utf8))
        try await until { watch.now.isEmpty }
        #expect(window.sharingType == .readOnly && viewer.controller.keptOut == nil)
        state.letModelSeeXdive = true
        try await until { viewer.controller.keptOut?.words == "Kept out of what your AIs see" }
        #expect(window.sharingType == NSWindow.SharingType.none)
        state.letModelSeeXdive = false
        #expect(window.sharingType == .readOnly)

        // Closed or set aside, it is off the screen before anybody stops watching who films. Back again, it is watched again.
        try handle.write(contentsOf: Data("18:32:05.390: ==== Recording Start ====\n".utf8))
        try await until { watch.now == [.recording] }
        var seen: [Bool] = []
        let unmarks = watch.$now.dropFirst().sink { if $0.isEmpty { seen.append(window.isVisible) } }
        defer { unmarks.cancel() }
        viewer.close()
        viewer.show(actors: [])
        #expect(watch.now == [.recording] && window.sharingType == NSWindow.SharingType.none)
        viewer.stepAside()
        #expect(!window.isVisible)
        viewer.comeBack()
        #expect(window.isVisible && watch.now == [.recording] && window.sharingType == NSWindow.SharingType.none)
        #expect(!seen.isEmpty && !seen.contains(true))
    }

    @Test func screensCaptureVisibilitySeparatesExternalFromAIAndPeers() {
        let excluded = SurfaceViewerWindowController.captureExclusion
        #expect(excluded(false, false, false, false, true).system)
        #expect(excluded(false, false, true, false, false).system)
        #expect(!excluded(false, false, false, false, false).system)
        #expect(excluded(true, false, false, false, true).separate)
        #expect(excluded(true, false, true, false, true).separate)
        #expect(excluded(true, false, true, true, true).system)
        #expect(excluded(true, true, false, false, true).system)
    }

    @Test func screensCanAppearInRecordingsWithoutChangingAIPrivacy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("18:32:03.390: ==== Streaming Start ====\n".utf8)
            .write(to: folder.appendingPathComponent("2026-12-28 18-32-03.txt"))
        let watch = RecordingWatch(logs: folder, running: { [.distantPast] })
        let (state, wall, _, _, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: wall.surfaceHub, recording: watch, saysAfter: .zero)
        let hide = offscreen(viewer)
        defer { viewer.close(); hide.cancel() }
        viewer.show(actors: [])
        let window = try #require(viewer.window)
        try await until { watch.now == [.stream] }
        #expect(window.sharingType == .none)
        state.showsScreensInCaptures = true
        #expect(window.sharingType == .readOnly)
        #expect(state.defaults.bool(forKey: AppState.showsScreensInCapturesKey))
        state.letModelSeeXdive = true
        #expect(window.sharingType == .readOnly, "the full-display AI filter protects the panel separately")
        let windowID = try #require(CGWindowID(exactly: window.windowNumber))
        #expect(OwnWindows.screensCaptureProtection().ids.contains(windowID))
        state.letModelSeeXdive = false
        #expect(window.sharingType == .readOnly)
        state.showsScreensInCaptures = false
        #expect(window.sharingType == .none)
    }

    /// macOS lists whoever takes a screenshot for a moment, like somebody who begins to film.
    @Test func aScreenshotMarksTheWindowButNothingIsSaid() async throws {
        _ = NSApplication.shared
        func line(_ list: String) -> String { #"echo '{"eventMessage":"Sorted active attributions from SystemStatus update: [\#(list)]"}'"# }
        let script = [line(""), "sleep 0.3", line("[scr] zoom.us (us.zoom.xos)"), "sleep 0.3", line(""), "exec sleep 600"].joined(separator: "; ")
        let watch = RecordingWatch(running: { [] }, films: WhoFilms(command: ["/bin/sh", "-c", script]), waits: .seconds(600))
        let (state, wall, _, _, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: wall.surfaceHub, recording: watch, saysAfter: .seconds(600))
        let hide = offscreen(viewer)
        defer { viewer.close(); hide.cancel() }
        var said = 0, marked = 0
        let hears = viewer.controller.$keptOut.sink { if $0 != nil { said += 1 } }
        defer { hears.cancel() }
        viewer.show(actors: [])
        let window = try #require(viewer.window)
        #expect(window.sharingType == NSWindow.SharingType.none, "Nobody knows yet.")
        let marks = watch.$now.sink { if $0 == [.app("zoom.us")] { marked += 1 } }
        defer { marks.cancel() }
        try await until { marked == 1 && watch.now.isEmpty }
        #expect(window.sharingType == .readOnly && said == 0)
    }

    @Test func restingOnTheSignOpensTheWallUntilThePointerLeavesBoth() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main?.visibleFrame)
        let sign = CGRect(x: screen.midX - 12, y: screen.maxY - 32, width: 24, height: 24)
        var pointer = CGPoint(x: sign.midX, y: sign.midY), placed = CGRect.zero
        let (state, wall, _, _, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: wall.surfaceHub,
                                                   recording: RecordingWatch(running: { [] }), pointer: { pointer })
        let hide = offscreen(viewer) { placed = $0 }
        defer { viewer.close(); hide.cancel() }
        let group = ScreenLookHoverPopoverGroup(coldDwellMs: 15, leaveGraceMs: 150)
        let id = SurfaceViewerWindowController.sign
        viewer.joins(group, at: { sign })
        group.beginHover(id: id)
        #expect(!viewer.isPeek)
        try await until { viewer.isPeek && viewer.window?.isVisible == true }
        let panel = try #require(viewer.window as? SurfaceViewerPanel)
        #expect(!placed.isEmpty && screen.contains(placed) && placed.maxY <= sign.minY)
        #expect(abs(placed.midX - sign.midX) <= 1)
        pointer = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        group.endHover(id: id)
        try await Task.sleep(for: .milliseconds(250))
        #expect(viewer.isPeek && panel.isVisible && group.activeID == id)
        pointer = CGPoint(x: -20_000, y: -20_000)
        try await until { !viewer.isPeek && !panel.isVisible }
        #expect(group.activeID == nil && !viewer.controller.isVisible)
        pointer = CGPoint(x: sign.midX, y: sign.midY)
        group.beginHover(id: id)
        try await until { viewer.isPeek && panel.isVisible }
        viewer.stepAside()
        #expect(!viewer.isPeek && !panel.isVisible && group.activeID == nil)
        viewer.comeBack()
        #expect(!panel.isVisible && !viewer.controller.isVisible, "A look in passing doesn't come back.")
    }

    @Test func aScreenOfThisMacThatNeverCameIsTriedAgainAndAnOldPictureIsPale() async throws {
        @MainActor final class Tries { var count = 0, works = false }
        let tries = Tries()
        let screens = OwnScreens { _, _, _, _ in
            await MainActor.run {
                tries.count += 1
                return tries.works ? ActorSurfaceStreamToken {} : nil
            }
        }
        let mine = OwnScreen(id: 1, frame: first)
        let (_, viewer, _, _, done) = make([], OwnComputers([OwnComputer(name: "Desk")], script: nil), screens: screens, mine: { [mine] })
        defer { done() }
        viewer.open(actors: [])
        try await until { screens.hasEnded }
        tries.works = true
        viewer.stands(try #require(viewer.wallTiles().first), at: first, in: room, by: UUID())
        try await until { tries.count == 2 && !screens.hasEnded }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!screens.hasEnded)
        screens.areOld()
        #expect(screens.hasEnded)

        func tile(_ status: ActorSurfaceFeedState.Status, _ image: CGImage?) -> SurfaceTile {
            .fromLocal(actor: ai("Nova"), feedState: ActorSurfaceFeedState(actorID: "n", providerID: "virtual_display", tierID: "live", status: status, isIsolatedDesktop: true),
                       frame: image.map { ActorSurfaceFrame(actorID: "n", providerID: "virtual_display", image: $0, appName: "Inbox") }, attachment: nil)
        }
        let picture = PretendMac.picture("Inbox")
        #expect(tile(.noAttachedSurface(reason: "It stopped"), picture).isOld && !tile(.streaming(fps: 5, width: 960, height: 600), picture).isOld)
        #expect(!tile(.noAttachedSurface(reason: "No desktop yet"), nil).isOld)
    }

    @Test func anotherPanelClosesAPeekButAPressOrAnExplicitOpenKeepsIt() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main?.visibleFrame)
        let sign = CGRect(x: screen.midX, y: screen.maxY - 32, width: 24, height: 24)
        var pointer = CGPoint(x: sign.midX, y: sign.midY)
        let (state, wall, _, _, done) = make([])
        defer { done() }
        let viewer = SurfaceViewerWindowController(state: state, surfaceHub: wall.surfaceHub,
                                                   recording: RecordingWatch(running: { [] }), pointer: { pointer })
        let hide = offscreen(viewer)
        defer { viewer.close(); hide.cancel() }
        let group = ScreenLookHoverPopoverGroup(coldDwellMs: 0, leaveGraceMs: 100)
        let id = SurfaceViewerWindowController.sign
        viewer.joins(group, at: { sign })
        group.register(id: "invite", onPresent: {}, onDismiss: {})
        group.beginHover(id: id)
        let panel = try #require(viewer.window as? SurfaceViewerPanel)
        #expect(viewer.isPeek && panel.isVisible)
        group.beginHover(id: "invite")
        #expect(!viewer.isPeek && !panel.isVisible && group.activeID == "invite")
        group.beginHover(id: id)
        #expect(viewer.isPeek)
        panel.onUse?()
        pointer = CGPoint(x: screen.midX, y: screen.minY)
        group.endHover(id: id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(panel.isVisible && !viewer.isPeek && group.activeID == nil)
        viewer.close()
        viewer.show(actors: [])
        try await Task.sleep(for: .milliseconds(200))
        #expect(panel.isVisible && !viewer.isPeek && viewer.controller.isVisible)
    }

    @Test func aNewPictureChangesOnlyItsScreenUntilItsSizeChanges() async throws {
        let (_, viewer, _, mac, done) = make([])
        defer { done() }
        viewer.open(actors: [])
        let id = viewer.newDesktop(name: "Inbox", owner: nil)
        try await until { viewer.feedStates[id]?.isLiveStreaming == true && viewer.wallTiles().first?.picture != nil }
        let tile = try #require(viewer.wallTiles().first)
        let display = try #require(tile.displayID)
        var changes = 0
        let listen = viewer.objectWillChange.sink { changes += 1 }
        defer { listen.cancel() }
        func send(_ image: CGImage) {
            mac.show(ActorSurfaceFrame(actorID: id, providerID: "virtual_display", image: image, appName: "Inbox", displayID: display))
        }
        for n in 0..<20 {
            let image = PretendMac.picture(n.isMultiple(of: 2) ? "Build" : "Inbox")
            send(image)
            try await until { tile.picture === image }
        }
        #expect(changes == 0)
        let smaller = try #require(PretendMac.picture("Build").cropping(to: CGRect(x: 0, y: 0, width: 480, height: 300)))
        send(smaller)
        try await until { viewer.frames[id]?.image === smaller }
        #expect(changes > 0 && tile.picture === smaller)
    }

    @Test func changingSpeakersDoesNotKeepAskingForWindows() async throws {
        let (state, viewer, _, mac, done) = make([ai("Nova", "Writing"), ai("Kai", "Reading")])
        defer { done() }
        viewer.open(actors: [])
        try await until { mac.windowRequests > 0 && viewer.feedStates.count == 2 }
        let before = mac.windowRequests
        var changes = 0
        let listen = viewer.objectWillChange.sink { changes += 1 }
        defer { listen.cancel() }
        for n in 0..<10 {
            let last = changes
            state.actors = [ai("Nova", "Writing", speaking: n.isMultiple(of: 2)), ai("Kai", "Reading", speaking: !n.isMultiple(of: 2))]
            try await until { changes > last }
        }
        #expect(mac.windowRequests <= before + 1)
    }

    /// The window draws without ever being shown. All the screens, including this Mac, are drawn here.
    @Test func theWallDrawsInEveryLookAndSize() async throws {
        _ = NSApplication.shared
        let nova = ai("Nova", "Answering the mail"), kai = ai("Kai", "Adding up the third quarter"), lena = ai("Lena", "Reading three reports")
        let people = [nova, kai, ai("Juno", "Cutting the film"), ai("Rex", "Building the app"),
                      lena, ai("Theo"), ai("Mira")]
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai", "Juno"]), remote("Build 1", chats: ["Rex"])])
        own.all[0].last?.picture = PretendMac.picture("Notes")
        own.all[0].last?.jobs = [.init(what: "Cutting the film", seconds: 1900, lines: ["Scene 15 of 31"])]
        own.all[1].last?.jobs = [.init(what: "Night build", seconds: 420, lines: ["Compiling 213 of 640", "Compiling 214 of 640"])]
        own.all.insert(ComputerNow(entry: OwnComputer(name: "This Mac"), state: .answers, last: ComputerAnswer()), at: 0)
        own.all += [
            ComputerNow(entry: OwnComputer(name: "Windows PC", ssh: [], screen: true), state: .answers, last: ComputerAnswer(picture: PretendMac.picture("Build"))),
            ComputerNow(entry: OwnComputer(name: "Build 2", ssh: []), state: .asking),
            ComputerNow(entry: OwnComputer(name: "Desk", ssh: []), state: .silent, last: ComputerAnswer(at: Date().addingTimeInterval(-600))),
        ]
        let screen = OwnScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117))
        screen.show(StepBackRoomTests.Day.screen(864, 558))
        let screens = OwnScreens { _, _, _, _ in ActorSurfaceStreamToken {} }
        let (state, viewer, desktops, _, done) = make(people, own, screens: screens, mine: { [screen] })
        defer { done() }
        state.pendingDecisions = [.init(id: "pick", title: "Which cut should I use?", madeBy: "Theo")]
        viewer.surfaceHub.shared = [friend("Sam’s Mac", "Sam")]
        viewer.surfaceHub.friends = [RoomFriend(id: "Sam", name: "Sam", watches: false), RoomFriend(id: "Pax", name: "Pax", watches: true)]
        let desktop = viewer.newDesktop(name: "Inbox", owner: nova)
        _ = await desktops.ready(desktop)
        // Keep the answers above still while the drawn desktop sends its first picture.
        viewer.surfaceHub.setActiveTargets([], desktops: [desktop])
        try await until { viewer.frames[desktop] != nil && viewer.shared.count == 1 && viewer.friends.count == 2 && viewer.desktops.first?.displayID != nil }
        let view = SurfaceViewerView(state: state, controller: viewer)
        #expect(viewer.wall().screens.count == 4)
        #expect(Set(viewer.quietActors().map(\.name)) == ["Rex", "Lena", "Theo", "Pax"])
        #expect(viewer.nextOwner(people)?.id == kai.id)

        for (look, dark) in [("dark", true), ("light", false)] {
            screens.open([screen], near: PictureCare.wall, far: PictureCare.wall)
            for side in WallOrder.allCases {
                viewer.order = side
                for (size, width, height) in [("large", 1240.0, 760.0), ("small", 560.0, 420.0)] {
                    try draw(view, "wall-\(side.rawValue)-\(look)-\(size)", width, height, dark)
                }
            }
            viewer.order = .everyone
            arrangeForPicture(viewer)
            try draw(view, "wall-arranged-\(look)", 1240, 760, dark)
            viewer.cleanUp()
            viewer.board.saveNow()
            viewer.query = "Studio Mac"
            try draw(view, "wall-search-\(look)", 900, 640, dark)
            viewer.query = ""
            viewer.keptOut = DesktopWall.keptOut(of: [.recording], isShared: false)
            try draw(view, "wall-kept-out-\(look)", 1240, 760, dark)
            viewer.keptOut = nil
            viewer.makingNew = true
            try draw(view, "new-\(look)", 900, 640, dark)
            viewer.makingNew = false

            viewer.focusActor(kai)
            #expect(viewer.openTile()?.computer?.id == "Studio Mac" && viewer.openTile()?.isComputer == false)
            try draw(view, "open-ai-at-a-computer-\(look)", 900, 640, dark)
            viewer.focusActor(lena)
            #expect(viewer.openTile()?.hasScreen == false)
            try draw(view, "open-ai-without-a-screen-\(look)", 900, 640, dark)
            viewer.order = .computers
            for (name, file) in [("Studio Mac", "open-computer"), ("Build 1", "open-computer-without-a-screen")] {
                let spot = try #require(viewer.wall().all.first { $0.tile.title == name })
                viewer.open(spot)
                #expect(viewer.openTile()?.isComputer == true)
                try draw(view, "\(file)-\(look)", 900, 640, dark)
            }
            viewer.showWall()
        }
        try await drawManyAndNobody()
    }

    private func arrangeForPicture(_ viewer: SurfaceViewerController) {
        let room = CGSize(width: 1240, height: 716)
        let wall = viewer.wall()
        for (i, spot) in wall.screens.enumerated() {
            let frame = CGRect(x: 48 + (i % 2) * 408, y: 28 + (i / 2) * 336, width: 360, height: 274)
            viewer.stands(spot.tile, at: frame, in: room, by: UUID())
        }
        for (i, spot) in wall.rest.enumerated() {
            viewer.stands(spot.tile, at: CGRect(x: 902, y: 95 + i * 100, width: 278, height: 54), in: room, by: UUID())
        }
        if let inbox = wall.screens.first(where: { $0.tile.desktop != nil }) {
            viewer.arrange(inbox.id, by: CGSize(width: 24, height: 48), in: room)
        }
    }

    private func drawManyAndNobody() async throws {
        let names = ["Nova", "Kai", "Juno", "Rex", "Lena", "Theo"]
        let people = (0..<30).map { ai("\(names[$0 % names.count]) \($0 / names.count + 1)", $0.isMultiple(of: 2) ? "Reading notes" : "Building the app") }
        let entries = (0..<4).map { i in
            remote("Studio Mac \(i + 1)", screen: true, chats: [people[2 * i].name, people[2 * i + 1].name])
        }
        let own = try await answered(entries)
        for i in own.all.indices { own.all[i].last?.picture = PretendMac.picture(i.isMultiple(of: 2) ? "Build" : "Notes") }
        own.all += (1...10).map { ComputerNow(entry: OwnComputer(name: "Build \($0)", ssh: []), state: .answers, last: ComputerAnswer()) }
        let (state, viewer, _, _, done) = make(people, own)
        defer { done() }
        let (empty, nobody, _, _, finish) = make([])
        defer { finish() }
        #expect(viewer.computers.count == 14 && viewer.wall().screens.count == 4 && viewer.quietActors().count == 22)
        #expect(nobody.wall().all.isEmpty)
        for (look, dark) in [("dark", true), ("light", false)] {
            try draw(SurfaceViewerView(state: state, controller: viewer), "wall-many-\(look)", 1240, 760, dark)
            try draw(SurfaceViewerView(state: empty, controller: nobody), "wall-nobody-\(look)", 900, 640, dark)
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

    // MARK: - 6 Root-Cause Fixes (Focus Ring, Search Border, Studio Surface, Hover Popover, Blank/Duplicate Screens, Raw Tool Names)

    @Test func segmentedControlFocusRingOnlyShowsForKeyboardOrVoiceOver() {
        #expect(!SegmentFocusPolicy.shouldShowFocusRing(focused: false, eventType: .keyDown))
        #expect(!SegmentFocusPolicy.shouldShowFocusRing(focused: true, eventType: nil), "Window open automatic first responder must not show white focus ring")
        #expect(!SegmentFocusPolicy.shouldShowFocusRing(focused: true, eventType: .leftMouseDown), "Mouse click must not paint focus ring")
        #expect(!SegmentFocusPolicy.shouldShowFocusRing(focused: true, eventType: .leftMouseUp))
        #expect(SegmentFocusPolicy.shouldShowFocusRing(focused: true, eventType: .keyDown), "Deliberate keyboard Tab/arrow navigation shows focus ring")
        #expect(SegmentFocusPolicy.shouldShowFocusRing(focused: true, eventType: nil, isVoiceOverEnabled: true), "VoiceOver focus shows focus ring")
    }

    @Test func searchFieldMatchesSegmentedControlDepthWithZeroOuterBorder() {
        let field = MacLook.current.rows(FieldLook.self).search
        let segments = MacLook.current.rows(SegmentsRows.self)
        #expect(field.stroke == nil, "Search field uses unified borderless recessed well (lifted-not-boxed)")
        #expect(field.height == segments.trackHeight, "Header controls side by side share the same height")
        #expect(field.cornerRadius == segments.trackCornerRadius, "Header controls share the same corner radius")
    }

    @Test func studioSurfaceReplacesPitchBlackWithWarmObsidianAndHonorsHouseLook() throws {
        let darkStandard = NSColor(WallStudioSurface.canvasBase(dark: true, isHouse: false)).usingColorSpace(.sRGB)
        let darkHouse = NSColor(WallStudioSurface.canvasBase(dark: true, isHouse: true)).usingColorSpace(.sRGB)
        let lightStandard = NSColor(WallStudioSurface.canvasBase(dark: false, isHouse: false)).usingColorSpace(.sRGB)
        let s = try #require(darkStandard)
        #expect(s.redComponent > 0.05 && s.greenComponent > 0.05 && s.blueComponent > 0.05, "Dark studio surface must never be flat pitch-black #000000")
        let h = try #require(darkHouse)
        #expect(h.blueComponent > h.redComponent, "House dark look uses warm slate palette")
        #expect(try #require(lightStandard).redComponent > 0.90)
    }

    @Test func unattachedLocalActorsStayInWithoutAScreenInsteadOfDuplicatingHostDesktop() async throws {
        let drew = ai("Drew", "Coordinating launch")
        let linda = ai("Linda", "Reviewing copy")
        let own = OwnComputers([OwnComputer(name: "This Mac")], script: nil)
        let (_, viewer, _, mac, done) = make([drew, linda], own)
        defer { done() }
        // Host workspace window matching Drew's name sits on This Mac (already shown in "You on this Mac").
        mac.candidates = [
            ActorSurfaceWindowCandidate(windowID: 501, appName: "T3 Code", bundleIdentifier: "dev.t3.code", title: "Drew — Lead 14", bounds: CGRect(x: 0, y: 0, width: 1728, height: 1080)),
            ActorSurfaceWindowCandidate(windowID: 502, appName: "Electron", bundleIdentifier: "com.example.electron", title: "Linda", bounds: CGRect(x: 0, y: 0, width: 900, height: 600)),
        ]
        viewer.open(actors: [])
        try await Task.sleep(for: .milliseconds(60))
        // Top row shows only "You on this Mac"; Drew and Linda stay honestly in "Without a screen".
        #expect(viewer.wall().screens.map(\.tile.isComputer) == [true])
        #expect(Set(viewer.quietActors().map(\.name)) == ["Drew", "Linda"])
    }

    @Test func blankBlackWindowCapturesAreRejectedAndNeverPromoteToTopScreenRow() throws {
        let linda = ai("Linda", "Reviewing copy")
        let blackCtx = try #require(CGContext(
            data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        blackCtx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        blackCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let blackImage = try #require(blackCtx.makeImage())
        #expect(ActorSurfaceGlanceCapturer.isMostlyBlankOrBlack(blackImage))

        // Closed/blank pinned window with .noAttachedSurface and no frameImage must have hasScreen == false.
        let closedTile = SurfaceTile.fromLocal(
            actor: linda,
            feedState: ActorSurfaceFeedState(actorID: linda.id, providerID: "activity_canvas", tierID: "live", status: .noAttachedSurface(reason: "Window has no visible picture")),
            frame: nil,
            attachment: ActorSurfaceAttachment(actorID: linda.id, providerID: "desktop_independent_window", windowID: 777, label: "Electron", isolatesUserDesktop: false)
        )
        #expect(!closedTile.hasScreen, "Blank/closed window with no visible picture must not appear in the top screens row")
    }

    @Test func rawToolIdentifiersNeverLeakUnderAvatars() {
        #expect(ActiveActors.plainActivity("Running call_mcp_tool") == "Working")
        #expect(ActiveActors.plainActivity("Running update_steps") == "Planning")
        #expect(ActiveActors.plainActivity("Running read_file") == "Reading")
        #expect(ActiveActors.plainActivity("Running edit_file") == "Editing a file")
        #expect(ActiveActors.plainActivity("Running t3_thread_send") == "Talking to another AI")
        #expect(ActiveActors.plainActivity("Cutting the edit") == "Cutting the edit")

        let rawActor = ActorSeen(
            id: "present:raw", name: "Nova", voice: nil, working_on: "Running call_mcp_tool",
            speaking: false, provider: "gemini", on_call: true, atWork: true
        )
        #expect(ActiveActors.activityLine(for: rawActor) == "Working")
        let tile = SurfaceTile.fromLocal(actor: rawActor, feedState: nil, frame: nil, attachment: nil)
        #expect(DesktopWall.doing(tile) == "Working")
    }

    @Test func wallHoverWiringDrivesCanonicalActorHoverGlanceController() {
        let mina = ai("Mina", "Planning launch")
        let (state, viewer, _, _, done) = make([mina])
        defer { done() }
        state.overlay.actorHoverGlance.ordersPanelFront = false
        let anchor = ActorHoverAnchorBox()
        viewer.presentHoverGlance(for: mina, avatarKey: "mina", anchor: anchor)
        #expect(state.overlay.actorHoverGlance.isPresented)
        #expect(state.overlay.actorHoverGlance.state.actor?.id == mina.id)
        viewer.dismissHoverGlance()
        #expect(!state.overlay.actorHoverGlance.isPresented)
    }

    // MARK: - Computer View & Drawing UX Fixes (Calm Rail, Interactive Computer View, Unified Draw, Author Pill, Persistence)

    @Test func computerSummaryHidesRawScriptsPathsAndErrorLogs() {
        let entry = OwnComputer(name: "Studio Mac", ssh: [], screen: true)
        let noisyJob = ComputerAnswer.Job(
            what: "job.sh",
            seconds: 420,
            lines: ["FAIL frame 67", "/var/tmp/runner/frame_67.log", "exit 1"]
        )
        let noisy = ComputerNow(entry: entry, state: .answers, last: ComputerAnswer(jobs: [noisyJob]))
        let summary = DesktopWall.humanComputerSummary(noisy)
        #expect(summary.headline == "Working on a task")
        #expect(summary.detail == "Running for 7 min")
        #expect(summary.hasRawDetails)
        #expect(!summary.headline.contains("job.sh") && !summary.headline.contains("FAIL") && !summary.headline.contains("/var/tmp"))

        let clean = ComputerNow(entry: entry, state: .answers, last: ComputerAnswer(jobs: [.init(what: "Night build", seconds: 1900, lines: [])]))
        let cleanSummary = DesktopWall.humanComputerSummary(clean)
        #expect(cleanSummary.headline == "Night build")
        #expect(cleanSummary.detail == "Running for 31 min")

        let appsOnly = ComputerNow(
            entry: entry,
            state: .answers,
            last: ComputerAnswer(programs: [.init(name: "Safari", share: 12, seconds: 60), .init(name: "Notes", share: 4, seconds: 30)])
        )
        #expect(DesktopWall.humanComputerSummary(appsOnly).headline == "2 apps open")

        let idle = ComputerNow(entry: entry, state: .answers, last: ComputerAnswer())
        #expect(DesktopWall.humanComputerSummary(idle).headline == "Nothing running right now")
    }

    @Test func knockOnComputerSendsPartyKnockAndFallsBackToSteer() async {
        let kai = ai("Kai", "Building")
        let (state, _, _, _, done) = make([kai])
        defer { done() }
        let computer = ComputerNow(entry: OwnComputer(name: "Studio Mac", ssh: [], screen: true), state: .answers, last: ComputerAnswer())

        var sentOps: [[String: Any]] = []
        state.controlSocketSend = { _, payload, _ in
            sentOps.append(payload)
            return ["ok": true]
        }
        let knocked = await state.knockOnComputer(computer, people: [kai])
        #expect(knocked)
        #expect((sentOps.first?["op"] as? String) == "party_knock")
        #expect((sentOps.first?["to_actor_id"] as? String) == kai.id)
        #expect((sentOps.first?["from_name"] as? String)?.isEmpty == false)

        // When party_knock returns ok: false, knock falls back cleanly to steerActor.
        sentOps.removeAll()
        state.controlSocketSend = { _, payload, _ in
            sentOps.append(payload)
            if (payload["op"] as? String) == "party_knock" { return ["ok": false] }
            return ["ok": true]
        }
        let fallback = await state.knockOnComputer(computer, people: [kai])
        #expect(fallback)
        #expect(sentOps.contains { ($0["op"] as? String) == "actor_steer" })
    }

    @Test func drawingDockUsesFourBrandLockedReadableSwatchesAndClampsAuthorPill() {
        #expect(SurfaceDrawingState.swatches.map(\.hex) == ["#FFC629", "#E04A3A", "#2D6BE4", "#FFFFFF"])
        #expect(SurfaceDrawingState.swatches.last?.needsDarkRing == true)

        let canvas = CGSize(width: 640, height: 400)
        let pill = CGSize(width: 68, height: 22)
        let topLeftStroke = SurfaceDrawingStroke(
            colorHex: "#FFC629", lineWidth: 3.5,
            points: [CGPoint(x: 0.0, y: 0.0), CGPoint(x: 0.04, y: 0.02)],
            authorID: "actor:local", authorName: "Sam"
        )
        let tlOrigin = SurfaceDrawingLayout.authorTagOrigin(for: [topLeftStroke], in: canvas, pillSize: pill, inset: 8)
        #expect(tlOrigin.x >= 8 && tlOrigin.y >= 8)
        #expect(tlOrigin.x + pill.width <= canvas.width - 8)
        #expect(tlOrigin.y + pill.height <= canvas.height - 8)

        let bottomRightStroke = SurfaceDrawingStroke(
            colorHex: "#E04A3A", lineWidth: 3.5,
            points: [CGPoint(x: 0.96, y: 0.95), CGPoint(x: 1.0, y: 1.0)],
            authorID: "actor:local", authorName: "Sam"
        )
        let brOrigin = SurfaceDrawingLayout.authorTagOrigin(for: [bottomRightStroke], in: canvas, pillSize: pill, inset: 8)
        #expect(brOrigin.x >= 8 && brOrigin.y >= 8)
        #expect(brOrigin.x + pill.width <= canvas.width - 8)
        #expect(brOrigin.y + pill.height <= canvas.height - 8)
    }

    @Test func pinnedDrawingsSurviveClosingAndShareCanonicalKeyBetweenComputerAndActor() async throws {
        let kai = ai("Kai", "Building")
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai"])])
        own.all[0].last?.picture = PretendMac.picture("Build")
        let (state, viewer, _, _, done) = make([kai], own)
        defer { done() }

        viewer.order = .computers
        let computerSpot = try #require(viewer.wall().screens.first)
        viewer.focusActor(kai)
        let actorTileOnStudio = try #require(viewer.openTile())
        #expect(!actorTileOnStudio.isComputer && actorTileOnStudio.computer?.id == "Studio Mac" && computerSpot.tile.isComputer)
        #expect(DesktopWall.annotationKey(for: computerSpot.tile) == DesktopWall.annotationKey(for: actorTileOnStudio))
        #expect(DesktopWall.annotationKey(for: computerSpot.tile) == "computer:Studio Mac")

        let stroke = SurfaceDrawingStroke(
            colorHex: "#FFC629", lineWidth: 3.5,
            points: [CGPoint(x: 0.25, y: 0.30), CGPoint(x: 0.45, y: 0.55)],
            authorID: "actor:local", authorName: "Sam"
        )
        let pinned = try #require(viewer.pinDrawing(for: actorTileOnStudio, strokes: [stroke], authorID: "actor:local", authorName: "Sam"))
        #expect(viewer.drawings(for: computerSpot.tile).count == 1)
        #expect(viewer.drawings(for: actorTileOnStudio).first?.authorName == "Sam")

        // Simulate leaving to Wall and reopening a brand-new SurfaceViewerController backed by the same UserDefaults.
        let reopened = SurfaceViewerController(appState: state, surfaceHub: viewer.surfaceHub)
        defer { reopened.stop() }
        #expect(reopened.drawings(for: computerSpot.tile).count == 1)
        #expect(reopened.drawings(for: actorTileOnStudio).first?.id == pinned.id)

        // Clearing immediately removes strokes from both tiles and persists the removal.
        reopened.clearDrawing(id: pinned.id, for: computerSpot.tile)
        #expect(reopened.drawings(for: computerSpot.tile).isEmpty)
        #expect(reopened.drawings(for: actorTileOnStudio).isEmpty)
        let afterClear = SurfaceViewerController(appState: state, surfaceHub: viewer.surfaceHub)
        defer { afterClear.stop() }
        #expect(afterClear.drawings(for: computerSpot.tile).isEmpty)
    }

    @Test func sendQuickDropAttachesAuthorMetadataWhilePreservingActorLocalDefault() async throws {
        let kai = ai("Kai", "Building")
        let (state, _, _, _, done) = make([kai])
        defer { done() }
        var captured: [String: Any]?
        state.controlSocketSend = { _, payload, _ in
            captured = payload
            return ["ok": true]
        }
        let ok = await state.sendQuickDrop(
            to: kai,
            text: "Look here",
            strokes: [SurfaceDrawingStroke(colorHex: "#FFC629", lineWidth: 3.5, points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.4, y: 0.4)]).serialized(authorID: "actor:local", authorName: "Sam")],
            imageData: nil,
            authorName: "Sam"
        )
        #expect(ok)
        #expect((captured?["from_actor_id"] as? String) == "actor:local")
        #expect((captured?["from_name"] as? String) == "Sam")
        let payload = try #require(captured?["payload"] as? [String: Any])
        #expect((payload["author_name"] as? String) == "Sam")
        #expect((payload["author_id"] as? String) == "actor:local")
    }

    // MARK: - Canonical Actor Screen Truth & Popover Host Computer

    @Test func actorWithoutAScreenNeverShowsFakeHostThumbnailAndDisplaysHostComputer() async throws {
        let drizol = ai("Drizol", "Running call_mcp_tool")
        let own = OwnComputers([OwnComputer(name: "This Mac")], script: nil)
        let (state, viewer, _, mac, done) = make([drizol], own)
        defer { done() }
        // Host Mac has an active front window matching Drizol's harness, yet Drizol owns no virtual desktop or attached window.
        mac.candidates = [
            ActorSurfaceWindowCandidate(
                windowID: 801, appName: "T3 Code (Nightly)", bundleIdentifier: "dev.t3.code",
                title: "Drizol — Coordinator", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
            )
        ]

        let truth = viewer.surfaceHub.screenTruth(for: drizol)
        #expect(!truth.hasOwnScreen, "Unattached local actor listed under Without a screen has no own screen")
        #expect(truth.computerLabel == "on this Mac")
        #expect(truth.computerSymbol == "laptopcomputer")

        // Capturer MUST return nil immediately — never falling back to the user's own front Mac window.
        let snapshot = await ActorSurfaceGlanceCapturer.captureThumbnail(for: drizol, hub: viewer.surfaceHub)
        #expect(snapshot == nil)

        // Hover popover receives the exact same canonical truth: shows "on this Mac" with zero fake thumbnail.
        state.overlay.actorHoverGlance.ordersPanelFront = false
        viewer.presentHoverGlance(for: drizol, avatarKey: "drizol", anchor: ActorHoverAnchorBox())
        try await Task.sleep(for: .milliseconds(30))
        let glanceState = state.overlay.actorHoverGlance.state
        #expect(glanceState.computerLabel == "on this Mac")
        #expect(glanceState.computerSymbol == "laptopcomputer")
        #expect(!glanceState.hasOwnScreen)
        #expect(glanceState.thumbnail == nil)
        #expect(!glanceState.awaitsPicture)
        viewer.dismissHoverGlance()
    }

    @Test func actorOnRemoteComputerOrVirtualDesktopShowsOwnScreenTruthAndHostComputer() async throws {
        let kai = ai("Kai", "Running tests")
        let rex = ai("Rex", "Building app")
        let ada = ai("Ada", "Cutting the edit")
        let own = try await answered([remote("Studio Mac", screen: true, chats: ["Kai"]), remote("Build 1", screen: false, chats: ["Rex"])])
        let studioPic = PretendMac.picture("Build")
        own.all[0].last?.picture = studioPic
        let (state, viewer, _, _, done) = make([kai, rex, ada], own)
        defer { done() }

        // 1. Remote computer with screen ("Studio Mac"): hasOwnScreen == true, host label "on Studio Mac", captures real Studio Mac picture.
        let kaiTruth = viewer.surfaceHub.screenTruth(for: kai)
        #expect(kaiTruth.hasOwnScreen)
        #expect(kaiTruth.computerLabel == "on Studio Mac")
        #expect(kaiTruth.computerSymbol == "desktopcomputer")
        let kaiShot = await ActorSurfaceGlanceCapturer.captureThumbnail(for: kai, hub: viewer.surfaceHub)
        #expect(kaiShot?.providerID == "remote_computer")
        #expect(kaiShot?.appName == "Studio Mac")
        #expect(kaiShot?.image === studioPic)

        // 2. Headless remote server ("Build 1"): hasOwnScreen == false, host label "on Build 1", server symbol, nil thumbnail.
        let rexTruth = viewer.surfaceHub.screenTruth(for: rex)
        #expect(!rexTruth.hasOwnScreen)
        #expect(rexTruth.computerLabel == "on Build 1")
        #expect(rexTruth.computerSymbol == "server.rack")
        #expect(await ActorSurfaceGlanceCapturer.captureThumbnail(for: rex, hub: viewer.surfaceHub) == nil)

        // 3. Owned isolated virtual desktop on this Mac: hasOwnScreen == true, host label "on this Mac".
        let desktopID = viewer.newDesktop(name: "Edit bay", owner: ada)
        try await until { viewer.desktops.first?.id == desktopID }
        let adaTruth = viewer.surfaceHub.screenTruth(for: ada)
        #expect(adaTruth.hasOwnScreen)
        #expect(adaTruth.computerLabel == "on this Mac")
        #expect(adaTruth.computerSymbol == "laptopcomputer")

        // Hovering Kai populates canonical host computer + real screen truth on ActorHoverGlanceState.
        state.overlay.actorHoverGlance.ordersPanelFront = false
        viewer.presentHoverGlance(for: kai, avatarKey: "kai", anchor: ActorHoverAnchorBox())
        try await until { state.overlay.actorHoverGlance.state.thumbnail === studioPic }
        #expect(state.overlay.actorHoverGlance.state.computerLabel == "on Studio Mac")
        #expect(state.overlay.actorHoverGlance.state.hasOwnScreen)
        viewer.dismissHoverGlance()
    }

    // MARK: - Wave 1: DATA-Driven Surface Capability Contract (`surface.capabilities.v1`) & Own-Computer Remote Control

    private final class RecordingRemoteTransport: RemoteSurfaceInputTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [(computerID: String, event: SurfaceInputEvent)] = []
        var failureMessage: String? = nil

        var events: [(computerID: String, event: SurfaceInputEvent)] { lock.withLock { recorded } }

        func send(_ event: SurfaceInputEvent, to computerID: String) async throws {
            if let failureMessage {
                throw SurfaceInputAccessError.remoteControlFailed(failureMessage)
            }
            lock.withLock { recorded.append((computerID, event)) }
        }
    }

    @Test func surfaceCapabilityContractDrivesOwnComputersFriendScreensAndLocalActorsWithoutHardcoding() {
        let remoteEntry = OwnComputer(name: "Mac 2", ssh: ["ssh", "mac2"], screen: true)
        let remoteNow = ComputerNow(entry: remoteEntry, state: .answers, last: ComputerAnswer(picture: PretendMac.picture("Build")))
        let computerTile = SurfaceTile.fromComputer(remoteNow)
        #expect(computerTile.supportsInputRouting, "Own remote computer with screen supports owner control")

        let computerContract = SurfaceCapabilityContract.resolve(for: computerTile, targetName: "Mac 2", hasPeople: true, hasPinnedDrawings: false)
        #expect(computerContract.schemaVersion == "surface.capabilities.v1")
        #expect(computerContract.ownership == "owner")
        #expect(computerContract.controlState == "granted")
        #expect(computerContract.transportKind == "own_computer_ssh")
        #expect(computerContract.primaryActions.map(\.id) == ["control", "draw", "talk"])
        #expect(computerContract.overflowActions.map(\.id) == ["knock"])

        // Actor working on Mac 2 (`Crokon on Mac 2`) gets the exact same Control · Draw · Talk + Knock in `...`.
        let crokon = ai("Crokon", "Building")
        let actorAtMac2 = SurfaceTile.fromLocal(actor: crokon, feedState: nil, frame: nil, attachment: nil, on: remoteNow)
        #expect(actorAtMac2.supportsInputRouting)
        let actorContract = SurfaceCapabilityContract.resolve(for: actorAtMac2, targetName: "Mac 2", hasPeople: true, hasPinnedDrawings: true)
        #expect(actorContract.primaryActions.map(\.id) == ["control", "draw", "talk"])
        #expect(actorContract.overflowActions.map(\.id) == ["knock", "clear_drawings"])

        // This Mac never advertises self-control loop.
        let thisMac = ComputerNow(entry: OwnComputer(name: "This Mac"), state: .answers, last: ComputerAnswer())
        let thisMacTile = SurfaceTile.fromComputer(thisMac)
        #expect(!thisMacTile.supportsInputRouting)
        let thisMacContract = SurfaceCapabilityContract.resolve(for: thisMacTile, targetName: "This Mac", hasPeople: false)
        #expect(thisMacContract.controlState == "unavailable")
        #expect(thisMacContract.primaryActions.map(\.id) == ["draw"])

        // Friend's shared screen exposes Request control / Requested… / Control + Draw + Knock inline.
        let friendTile = SurfaceTile.fromShared(friend("Sam's Mac", "Sam"))
        let friendContract = SurfaceCapabilityContract.resolve(for: friendTile, targetName: "Sam", hasPeople: false)
        #expect(friendContract.ownership == "guest")
        #expect(friendContract.controlState == "requestable")
        #expect(friendContract.primaryActions.map(\.id) == ["request_control", "draw", "knock"])

        for (state, label, tooltip) in [
            ("sending", "Sending…", "Sending request to Sam · Click to cancel"),
            ("requested", "Requested…", "Waiting for Sam · Click to cancel"),
        ] {
            let screen = SharedScreen(id: "sam/req", name: "Sam", computer: "Sam's Mac", controlState: state) { NSView() }
            let contract = SurfaceCapabilityContract.resolve(for: SurfaceTile.fromShared(screen), targetName: "Sam", hasPeople: false)
            #expect(contract.controlState == state)
            #expect(contract.primaryActions.map(\.id) == ["cancel_control_request", "draw", "knock"])
            #expect(contract.primaryActions.first?.label == label)
            #expect(contract.primaryActions.first?.tooltip == tooltip)
        }

        let grantedScreen = SharedScreen(id: "sam/ok", name: "Sam", computer: "Sam's Mac", controlState: "granted") { NSView() }
        let grantedTile = SurfaceTile.fromShared(grantedScreen)
        #expect(grantedTile.supportsInputRouting)
        let grantedContract = SurfaceCapabilityContract.resolve(for: grantedTile, targetName: "Sam", hasPeople: false)
        #expect(grantedContract.controlState == "granted")
        #expect(grantedContract.primaryActions.map(\.id) == ["control", "draw", "knock"])
    }

    @Test func surfaceInputRouterForwardsOwnRemoteComputerEventsThroughRemoteTransport() async throws {
        let remoteEntry = OwnComputer(name: "Mac 2", ssh: ["ssh", "mac2"], screen: true)
        let remoteNow = ComputerNow(entry: remoteEntry, state: .answers, last: ComputerAnswer(picture: PretendMac.picture("Build")))
        let actorTile = SurfaceTile.fromLocal(actor: ai("Crokon", "Building"), feedState: nil, frame: nil, attachment: nil, on: remoteNow)

        let transport = RecordingRemoteTransport()
        let router = SurfaceInputRouter(poster: CGEventPoster(), remoteTransport: transport)
        let routedClick = try await router.send(SurfaceInputEvent(kind: .click, u: 0.5, v: 0.25), to: actorTile)
        #expect(routedClick.mappedPoint != nil)
        _ = try await router.send(SurfaceInputEvent(kind: .text, text: "hello"), to: actorTile)
        #expect(transport.events.count == 2)
        #expect(transport.events[0].computerID == "Mac 2" && transport.events[0].event.kind == .click)
        #expect(transport.events[1].computerID == "Mac 2" && transport.events[1].event.text == "hello")

        // Fail-closed remote error propagates cleanly.
        transport.failureMessage = "Allow Accessibility on Mac 2 to control it"
        do {
            _ = try await router.send(SurfaceInputEvent(kind: .click, u: 0.2, v: 0.2), to: actorTile)
            Issue.record("Expected remoteControlFailed error")
        } catch let err as SurfaceInputAccessError {
            #expect(err == .remoteControlFailed("Allow Accessibility on Mac 2 to control it"))
        }
    }

    @Test func ownComputersSendsRemoteInputOverOpenLineAndHandlesAccessibilityError() async throws {
        let inputScript = """
            while read -r q; do
                case "$q" in
                    *'"input"'*'"kind":"text"'*)
                        echo '{"busy":10,"jobs":[],"programs":[],"ready":[],"picture":0,"input_ok":false,"input_error":"Allow Accessibility on Mac 2 to control it"}'
                        ;;
                    *'"input"'*)
                        echo '{"busy":10,"jobs":[],"programs":[],"ready":[],"picture":0,"input_ok":true}'
                        ;;
                    *)
                        echo '{"busy":10,"jobs":[],"programs":[],"ready":[],"picture":0}'
                        ;;
                esac
            done
            """
        let entry = OwnComputer(name: "Mac 2", ssh: ["/bin/sh", "-c", inputScript], screen: true)
        let own = OwnComputers([entry], pace: .init(wall: 0.2, open: 0.2), script: "")
        defer { own.look(.nobody) }
        own.look(.open("Mac 2"))
        try await until { own.all.first?.state == .answers }

        try await own.sendInput(SurfaceInputEvent(kind: .click, u: 0.4, v: 0.6), to: "Mac 2")

        do {
            try await own.sendInput(SurfaceInputEvent(kind: .text, text: "hi"), to: "Mac 2")
            Issue.record("Expected Accessibility error")
        } catch let err as SurfaceInputAccessError {
            #expect(err == .remoteControlFailed("Allow Accessibility on Mac 2 to control it"))
        }
    }

    // MARK: - Wave 2: Friend Request Control -> BiometricGate + Stranger Cooldown + ONE Door + Esc×2 Stop

    enum ControlRelayResult: CaseIterable, Sendable {
        case delivered, rejected, noHost, offline
    }

    private struct ControlRequestRoom: RoomVideoRoomTransport {
        let result: ControlRelayResult
        var didJoin: @Sendable () -> Void = {}

        func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
            switch path {
            case "rooms/test-room/join":
                return ["peer": ["actor_id": "guest"], "snapshot": ["host_actor": "host"]]
            case "rooms/test-room/control-request":
                switch result {
                case .delivered: return ["ok": true, "delivered": 1]
                case .rejected: return ["ok": false]
                case .noHost: return ["ok": true, "delivered": 0]
                case .offline: throw URLError(.notConnectedToInternet)
                }
            default:
                return [:]
            }
        }

        func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                        onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
            onOpen()
            didJoin()
            try await Task.sleep(for: .seconds(3600))
        }
    }

    private func controlRoomLink() throws -> RoomFragmentLink {
        try RoomFragmentLink(roomID: "test-room", token: "visitor", keyData: Data(repeating: 7, count: 32),
                             origin: URL(string: "https://share.example")!)
    }

    @Test func disconnectedGuestReportsFailureAndKeepsControlRequestable() throws {
        let suite = "ControlRequestReceipt-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        state.actorSurfaceHub = ActorSurfaceStreamHub()
        let sender = RoomVideoSender(room: ControlRequestRoom(result: .offline))
        let controller = LiveSurfaceShareController(appState: state, videoSender: RoomVideoSender(), guestRoom: sender,
                                                    transport: { _ in [:] }, defaults: defaults)
        controller.joinLinkDraft = try controlRoomLink().pageURL.absoluteString
        #expect(controller.joinSharedScreen())
        sender.stop()

        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "test-track")
        sender.onScreens?([RoomScreen(from: "host", name: "Sam", surfaceID: "screen", size: nil, track: track)])
        let request = try #require(state.actorSurfaceHub.shared.first?.onRequestControl)
        let publish = sender.onControlRequestReceipt
        var states: [ControlRequestReceiptState] = []
        sender.onControlRequestReceipt = { receipt in
            states.append(receipt.state)
            publish?(receipt)
        }
        request()

        #expect(states == [.failed])
        #expect(sender.controlRequestReceipts["screen"]?.state == .failed)
        #expect(controller.joinError == "Not connected to the room")
        #expect(state.actorSurfaceHub.shared.first?.controlState == "requestable")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ControlRelayResult.allCases)
    func controlRequestReceiptReflectsRelayDeliveryWithoutAPeer(_ result: ControlRelayResult) async throws {
        let sender = RoomVideoSender(room: ControlRequestRoom(result: result))
        defer { sender.stop() }
        let (receipts, continuation) = AsyncStream.makeStream(of: ControlRequestReceipt.self)
        sender.onControlRequestReceipt = { continuation.yield($0) }
        sender.join(try controlRoomLink()) { _ in }
        var updates = receipts.makeAsyncIterator()

        sender.requestControl(on: "screen")
        #expect(sender.controlRequestReceipts["screen"]?.state == .sending)
        let delivering = await updates.next()
        let delivered = await updates.next()
        let expected: ControlRequestReceiptState = result == .delivered ? .delivered : .failed
        #expect(delivering?.state == .sending)
        #expect(delivered?.state == expected)
        #expect(delivered?.reason == (expected == .failed ? "Couldn't reach the host — try again" : nil))
        #expect(sender.controlRequestReceipts["screen"] == delivered)
        #expect(!sender.mayControl)
    }

    @Test(.timeLimit(.minutes(1))) func hostControlReplyAndDisconnectSettlePendingReceipts() async throws {
        let (joins, joined) = AsyncStream<Void>.makeStream()
        let sender = RoomVideoSender(room: ControlRequestRoom(result: .delivered, didJoin: { joined.yield(()) }))
        defer { sender.stop() }
        let (receipts, continuation) = AsyncStream.makeStream(of: ControlRequestReceipt.self)
        sender.onControlRequestReceipt = { continuation.yield($0) }
        sender.join(try controlRoomLink()) { _ in }
        var joinEvents = joins.makeAsyncIterator()
        await joinEvents.next()
        var updates = receipts.makeAsyncIterator()

        sender.requestControl(on: "cancelled")
        sender.cancelControlRequest(on: "cancelled")
        #expect(await updates.next()?.state == .sending)
        #expect(await updates.next()?.state == .cancelled)

        for (surfaceID, reason, state) in [
            ("declined", "declined", ControlRequestReceiptState.declined),
            ("expired", "expired", .expired),
            ("unnamed", "", .declined),
        ] {
            sender.requestControl(on: surfaceID)
            #expect(await updates.next()?.state == .sending)
            #expect(await updates.next()?.state == .delivered)
            var message: [String: Any] = ["surface_id": surfaceID, "approved": false]
            if !reason.isEmpty { message["reason"] = reason }
            sender.receiveControlState(message, from: "host")
            #expect(sender.controlRequestReceipts[surfaceID]?.state == state)
            let reply = await updates.next()
            #expect(reply?.state == state)
            #expect(reply?.reason != nil)
        }

        sender.requestControl(on: "allowed")
        #expect(await updates.next()?.state == .sending)
        #expect(await updates.next()?.state == .delivered)
        let approval: [String: Any] = ["approved": true, "surface_id": "allowed"]
        sender.receiveControlState(approval, from: "other-guest")
        #expect(!sender.mayControl)
        #expect(sender.controlRequestReceipts["allowed"]?.state == .delivered)
        sender.receiveControlState(approval, from: "host")
        #expect(sender.mayControl)
        #expect(await updates.next()?.state == .idle)
        sender.receiveControlState(["approved": false, "surface_id": "allowed"], from: "host")
        #expect(!sender.mayControl)

        sender.requestControl(on: "delivered")
        #expect(await updates.next()?.state == .sending)
        #expect(await updates.next()?.state == .delivered)
        sender.requestControl(on: "sending")
        sender.stop()
        for surfaceID in ["delivered", "sending"] {
            #expect(sender.controlRequestReceipts[surfaceID]?.state == .failed)
            #expect(sender.controlRequestReceipts[surfaceID]?.reason == "Disconnected from room")
        }
        #expect(!sender.mayControl)
        #expect(sender.controlRequestReceipts["cancelled"]?.state == .cancelled)
    }

    @Test func hostControlSafetySanitizesBiometricReasonChunksTypingAndEnforcesStrangerCooldown() {
        // H12 biometric prompt sanitization & <= 70-byte limit matching crates/xdive-hands/real-hand.
        #expect(HostControlSafety.biometricReason(for: "Sam") == "Sam and their AIs can do what you can do on this computer")
        #expect(HostControlSafety.biometricReason(for: " \u{3164}\u{115F}\u{1160}\u{FFA0} ") == "Somebody and their AIs can do what you can do on this computer")
        for tricky in ["Christopher Bella", "$(rm -rf)\n<b>x</b>", String(repeating: "x", count: 200), "🦊"] {
            let reason = HostControlSafety.biometricReason(for: tricky)
            #expect(!reason.isEmpty && reason.utf8.count <= HostControlSafety.maxBiometricPromptBytes)
            #expect(!reason.contains("\n") && !reason.contains("$("))
        }

        // H6 typing chunked <= 16 UTF-16 units.
        let chunks = HostControlSafety.chunkText("Hello from a friend controlling this screen!")
        #expect(chunks.count == 3)
        #expect(chunks.allSatisfy { $0.utf16.count <= HostControlSafety.maxRemoteTextChunk })
        #expect(chunks.joined() == "Hello from a friend controlling this screen!")

        // H10 & H13 Brand-locked copy + 30s stranger cooldown vs instant known peer.
        #expect(HostControlSafety.h10Disclosure == "Password boxes stay blank. Everything else open on your screen can be clicked and read.")
        #expect(HostControlSafety.strangerWarning == "You haven\u{2019}t met here before")

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let stranger = HostControlRequest(roomID: "r1", actorID: "a1", displayName: "Devon", peerKey: "k-new", surfaceID: "s1", requestedAt: t0, isStranger: true)
        #expect(stranger.remainingCooldownSeconds(at: t0) == 30)
        #expect(!stranger.canApprove(at: t0.addingTimeInterval(29.1)))
        #expect(stranger.canApprove(at: t0.addingTimeInterval(30.0)))

        let known = HostControlRequest(roomID: "r1", actorID: "a2", displayName: "Sam", peerKey: "k-known", surfaceID: "s1", requestedAt: t0, isStranger: false)
        #expect(known.remainingCooldownSeconds(at: t0) == 0)
        #expect(known.canApprove(at: t0))
    }

    private struct TestControlBiometric: BiometricVerifier {
        let answer: @Sendable () async -> Bool
        func verify(reason: String) async -> Bool { await answer() }
    }

    private static func controlApprovalReply() -> [String: Any] {
        ["ok": true, "stop_generation": 1,
         "control_approval": ["expires_at": Date().addingTimeInterval(900).timeIntervalSince1970 * 1000]]
    }

    @Test func hostControlDoorEnforcesStopGenerationProtectedTargetsAndReleaseAll() {
        let poster = RecordingPoster()
        let gate = HostControlStopGate(initialGeneration: 1)
        let door = HostControlDoor(
            stopGate: gate,
            poster: poster,
            windows: { [.init(id: 20, pid: 90, bounds: CGRect(x: 0, y: 0, width: 100, height: 500), title: nil)] },
            frontPID: { 91 },
            displayBounds: { _ in CGRect(x: 0, y: 0, width: 500, height: 500) },
            refusal: { pid, _, _ in pid == 90 ? "xdive_own_window" : nil }
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let click = RoomControlInputFrame(room_id: "r1", surface_id: "s1", from_actor: "actor:sam", stop_generation: 1, kind: "click", screen_x: 320, screen_y: 240)

        // Fail-closed before host activates approval.
        #expect(door.execute(click, now: t0) == .ignoredNotApproved)
        #expect(poster.log.isEmpty)

        // Activate approval.
        door.activate(ActiveGuestController(roomID: "r1", actorID: "actor:sam", displayName: "Sam", surfaceID: "s1", expiresAt: t0.addingTimeInterval(600), stopGeneration: 1), on: .display(7))
        #expect(door.execute(click, now: t0) == .executed(events: 3))

        // Protected xDive window refused fail-closed.
        let ownClick = RoomControlInputFrame(room_id: "r1", surface_id: "s1", from_actor: "actor:sam", stop_generation: 1, kind: "click", screen_x: 40, screen_y: 40)
        #expect(door.execute(ownClick, now: t0) == .refusedProtectedTarget("xdive_own_window"))

        // Chunked typing <= 16 UTF-16 units (36 chars -> 3 chunks).
        let beforeType = poster.log.count
        let textFrame = RoomControlInputFrame(room_id: "r1", surface_id: "s1", from_actor: "actor:sam", stop_generation: 1, kind: "text", text: "0123456789abcdef0123456789abcdef1234")
        #expect(door.execute(textFrame, now: t0) == .executed(events: 3))
        #expect(poster.log.count == beforeType + 3)

        // Held mouse button & key are released synchronously on stopAll() (Esc×2, H6) and stale generation is ignored.
        _ = door.execute(RoomControlInputFrame(room_id: "r1", surface_id: "s1", from_actor: "actor:sam", stop_generation: 1, kind: "mouse_down", screen_x: 200, screen_y: 200), now: t0)
        _ = door.execute(RoomControlInputFrame(room_id: "r1", surface_id: "s1", from_actor: "actor:sam", stop_generation: 1, kind: "key_down", key: "shift"), now: t0)
        let newGen = door.stopAll()
        #expect(newGen == 2)
        let tail = poster.log.suffix(2)
        #expect(tail.contains { $0.0.kind == .mouseUp } && tail.contains { $0.0.kind == .keyUp && $0.0.key == "shift" })
        #expect(door.execute(click, now: t0) == .ignoredStaleStopGeneration)
    }

    @Test func liveSurfaceShareControllerEnforcesBiometricGateStrangerCooldownAndStop() async {
        let suite = "xdive-wave2-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var sentOps: [[String: Any]] = []
        let door = HostControlDoor(poster: RecordingPoster())

        // 1. Denied BiometricGate must fail closed even after cooldown.
        let deniedCtrl = LiveSurfaceShareController(
            biometricGate: BiometricGate(verifier: TestControlBiometric { false }),
            controlDoor: door,
            controlSurface: { _, _ in .display(7) },
            transport: { payload in sentOps.append(payload); return Self.controlApprovalReply() },
            defaults: defaults
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        deniedCtrl.receiveControlRequest(roomID: "r1", actorID: "actor:devon", displayName: "Devon", peerKey: "key-devon", surfaceID: "surf-1", now: t0)
        #expect(deniedCtrl.pendingControlRequest?.isStranger == true)
        #expect(await deniedCtrl.approvePendingControlRequest(now: t0.addingTimeInterval(5)) == false, "Must refuse during 30s stranger cooldown")
        #expect(await deniedCtrl.approvePendingControlRequest(now: t0.addingTimeInterval(31)) == false, "Must refuse when BiometricGate fails")
        #expect(deniedCtrl.activeGuestController == nil && sentOps.isEmpty)

        // 2. Approved BiometricGate after 30s stranger cooldown activates ONE Door & remembers peer key.
        let okCtrl = LiveSurfaceShareController(
            biometricGate: BiometricGate(verifier: TestControlBiometric { true }),
            controlDoor: door,
            controlSurface: { _, _ in .display(7) },
            transport: { payload in sentOps.append(payload); return Self.controlApprovalReply() },
            defaults: defaults
        )
        okCtrl.receiveControlRequest(roomID: "r1", actorID: "actor:devon", displayName: "Devon", peerKey: "key-devon", surfaceID: "surf-1", now: t0)
        #expect(await okCtrl.approvePendingControlRequest(now: t0.addingTimeInterval(31)) == true)
        #expect(okCtrl.activeGuestController?.actorID == "actor:devon")
        #expect(sentOps.last?["op"] as? String == "surface_acl")
        #expect(sentOps.last?["approve_control"] as? Bool == true)
        #expect(sentOps.last?["biometric_verified"] as? Bool == true)

        // 3. Emergency stop revokes immediately & bumps stop generation.
        let genBefore = door.stopGate.currentGeneration
        await okCtrl.stopGuestControl()?.value
        #expect(okCtrl.activeGuestController == nil)
        #expect(door.stopGate.currentGeneration == genBefore + 1)
        #expect(sentOps.last?["op"] as? String == "surface_control_stop")

        // 4. Returning peer with remembered key is no longer a stranger.
        okCtrl.receiveControlRequest(roomID: "r1", actorID: "actor:devon", displayName: "Devon", peerKey: "key-devon", surfaceID: "surf-1", now: t0.addingTimeInterval(100))
        #expect(okCtrl.pendingControlRequest?.isStranger == false)
        #expect(okCtrl.pendingControlRequest?.canApprove(at: t0.addingTimeInterval(100)) == true)
    }

    @Test func windowControlRefusesOcclusionAndWrongFocusAndOnlyReleasesOutside() {
        let poster = RecordingPoster()
        let shared = HostControlDoor.Window(id: 11, pid: 100, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), title: nil)
        let above = HostControlDoor.Window(id: 12, pid: 100, bounds: CGRect(x: 50, y: 0, width: 100, height: 100), title: nil)
        let door = HostControlDoor(poster: poster, windows: { [above, shared] }, frontPID: { 100 },
                                   focusedWindow: { _ in 12 }, refusal: { _, _, _ in nil })
        let active = ActiveGuestController(roomID: "room", actorID: "guest", displayName: "Guest", surfaceID: "shared",
                                           expiresAt: Date().addingTimeInterval(900), stopGeneration: 1)
        door.activate(active, on: .window(11, of: 100))
        func input(_ kind: String, x: Double? = nil, surface: String = "shared", key: String? = nil) -> HostControlExecutionResult {
            door.execute(.init(room_id: "room", surface_id: surface, from_actor: "guest", stop_generation: 1,
                               kind: kind, screen_x: x, screen_y: x.map { _ in 10 }, key: key))
        }

        #expect(input("click", x: 70) == .refusedProtectedTarget("outside_shared_window"))
        #expect(input("click", x: 10, surface: "different") == .ignoredNotApproved)
        #expect(input("key_tap", key: "a") == .refusedProtectedTarget("shared_window_not_focused"))
        #expect(input("key_up", key: "a") == .refusedProtectedTarget("shared_window_not_focused"))
        #expect(poster.log.isEmpty)

        let otherApp = HostControlDoor(poster: poster, windows: { [shared] }, frontPID: { 101 },
                                       focusedWindow: { _ in 11 }, refusal: { _, _, _ in nil })
        otherApp.activate(active, on: .window(11, of: 100))
        #expect(otherApp.execute(.init(room_id: "room", surface_id: "shared", from_actor: "guest", stop_generation: 1,
                                      kind: "text", text: "a")) == .executed(events: 1))
        #expect(poster.log.map { $0.1 } == [.window(11, of: 100, at: shared.bounds)])
        poster.clear()

        #expect(input("mouse_down", x: 10) == .executed(events: 1))
        #expect(input("mouse_drag", x: 160) == .refusedProtectedTarget("outside_shared_window"))
        #expect(input("mouse_up", x: 160) == .executed(events: 1))
        #expect(poster.log.map { $0.0.kind } == [.mouseDown, .mouseUp])
        #expect(poster.log.allSatisfy { $0.1 == .window(11, of: 100, at: shared.bounds) && $0.0.x == 10 })

        let focused = HostControlDoor(poster: poster, windows: { [shared] }, frontPID: { 100 },
                                      focusedWindow: { _ in 11 }, refusal: { _, _, _ in nil })
        focused.activate(active, on: .window(11, of: 100))
        #expect(focused.execute(.init(room_id: "room", surface_id: "shared", from_actor: "guest", stop_generation: 1,
                                     kind: "key_tap", key: "a")) == .executed(events: 2))
        #expect(poster.log.suffix(2).allSatisfy { $0.1 == .window(11, of: 100, at: shared.bounds) })
    }

    @Test func whatAFriendPressedComesUpAgainWhateverIsInFrontByThen() {
        final class Front: @unchecked Sendable { var isProtected = false }
        let poster = RecordingPoster(), front = Front()
        let door = HostControlDoor(poster: poster, windows: { [.init(id: 11, pid: 100, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), title: nil)] },
                                   frontPID: { 100 }, displayBounds: { _ in CGRect(x: 0, y: 0, width: 100, height: 100) },
                                   refusal: { _, _, _ in front.isProtected ? "protected" : nil })
        door.activate(.init(roomID: "room", actorID: "guest", displayName: "Guest", surfaceID: "display",
                            expiresAt: Date().addingTimeInterval(900), stopGeneration: 1), on: .display(5))
        func input(_ kind: String, x: Double? = nil, key: String? = nil) -> HostControlExecutionResult {
            door.execute(.init(room_id: "room", surface_id: "display", from_actor: "guest", stop_generation: 1,
                               kind: kind, screen_x: x, screen_y: x.map { _ in 10 }, key: key))
        }
        #expect(input("mouse_down", x: 10) == .executed(events: 1))
        #expect(input("key_down", key: "A") == .executed(events: 1))
        front.isProtected = true
        #expect(input("key_up", key: "a") == .executed(events: 1))
        #expect(input("mouse_up", x: 50) == .executed(events: 1))
        #expect(input("key_down", key: "b") == .refusedProtectedTarget("protected"))
        #expect(poster.log.map { $0.0.kind } == [.mouseDown, .keyDown, .keyUp, .mouseUp])
        #expect(poster.log.last?.0.x == 10)
    }

    @Test func displayControlStaysOnTheApprovedDisplay() {
        let poster = RecordingPoster()
        let door = HostControlDoor(poster: poster, windows: { [] },
                                   displayBounds: { _ in CGRect(x: -100, y: 0, width: 100, height: 100) })
        door.activate(.init(roomID: "room", actorID: "guest", displayName: "Guest", surfaceID: "display",
                            expiresAt: Date().addingTimeInterval(900), stopGeneration: 1), on: .display(5))
        func move(_ x: Double) -> HostControlExecutionResult {
            door.execute(.init(room_id: "room", surface_id: "display", from_actor: "guest", stop_generation: 1,
                               kind: "mouse_move", screen_x: x, screen_y: 50))
        }
        #expect(move(10) == .refusedProtectedTarget("outside_shared_display"))
        #expect(poster.log.isEmpty)
        #expect(move(-50) == .executed(events: 1))
        #expect(poster.log.last?.1 == .system)
    }

    @Test(.timeLimit(.minutes(1))) func aNewRequestInvalidatesApprovalWhileBiometricsWait() async {
        let (entered, enteredSink) = AsyncStream<Void>.makeStream()
        let (answers, answerSink) = AsyncStream<Bool>.makeStream()
        let gate = BiometricGate(verifier: TestControlBiometric {
            enteredSink.yield(())
            var answer = answers.makeAsyncIterator()
            return await answer.next() == true
        })
        var sent = false
        let controller = LiveSurfaceShareController(biometricGate: gate,
                                                    controlDoor: HostControlDoor(poster: RecordingPoster()),
                                                    controlSurface: { _, _ in .display(1) },
                                                    transport: { _ in sent = true; return Self.controlApprovalReply() })
        let now = Date()
        controller.receiveControlRequest(roomID: "room", actorID: "guest", displayName: "Guest", peerKey: nil,
                                         surfaceID: "first", now: now)
        let approving = Task { await controller.approvePendingControlRequest(now: now.addingTimeInterval(31)) }
        var events = entered.makeAsyncIterator()
        _ = await events.next()
        // The same request over the second line changes nothing.
        let first = controller.pendingControlRequest
        controller.receiveControlRequest(roomID: "room", actorID: "guest", displayName: "Guest", peerKey: nil,
                                         surfaceID: "first", now: now.addingTimeInterval(5))
        #expect(controller.pendingControlRequest == first)
        controller.receiveControlRequest(roomID: "room", actorID: "guest", displayName: "Guest", peerKey: nil,
                                         surfaceID: "second", now: now)
        answerSink.yield(true)
        #expect(await approving.value == false)
        #expect(!sent && controller.activeGuestController == nil)
        #expect(controller.pendingControlRequest?.surfaceID == "second")
    }

    enum ApprovalInterruption: CaseIterable, Equatable {
        case stop, decline, endShare, lock, replacement
    }

    @Test(.timeLimit(.minutes(1)), arguments: ApprovalInterruption.allCases)
    func interruptedServiceApprovalIsTakenBack(_ interruption: ApprovalInterruption) async throws {
        let suite = "ControlApproval-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        let (replies, replySink) = AsyncStream<Void>.makeStream()
        var revoked: [String] = []
        let controller = LiveSurfaceShareController(appState: state, biometricGate: BiometricGate(verifier: TestControlBiometric { true }),
            controlDoor: HostControlDoor(poster: RecordingPoster()), controlSurface: { _, _ in .display(1) },
            transport: { payload in
                if payload["op"] as? String == "surface_acl" {
                    startedSink.yield(())
                    var reply = replies.makeAsyncIterator()
                    _ = await reply.next()
                    return Self.controlApprovalReply()
                }
                if let actor = payload["actor_id"] as? String { revoked.append(actor) }
                return ["ok": true]
            }, defaults: defaults)
        state.surfaceShare = controller
        let now = Date()
        controller.receiveControlRequest(roomID: "room", actorID: "guest", displayName: "Guest", peerKey: nil,
                                         surfaceID: "screen", now: now)
        let approving = Task { await controller.approvePendingControlRequest(now: now.addingTimeInterval(31)) }
        var entries = started.makeAsyncIterator()
        _ = await entries.next()
        switch interruption {
        case .stop: controller.stopGuestControl()
        case .decline: controller.declinePendingControlRequest()
        case .endShare: _ = await controller.stopSharing()
        case .lock: state.screenLocked(true)
        case .replacement:
            controller.receiveControlRequest(roomID: "room", actorID: "other", displayName: "Other", peerKey: nil,
                                             surfaceID: "screen", now: now)
        }
        replySink.yield(())
        #expect(await approving.value == false)
        #expect(revoked == ["guest"])
        #expect(controller.activeGuestController == nil)
        #expect(controller.pendingControlRequest?.actorID == (interruption == .replacement ? "other" : nil))
    }

    enum ControlEnd: CaseIterable, Equatable {
        case lock, peerLoss, expiry
    }

    @Test(.timeLimit(.minutes(1)), arguments: ControlEnd.allCases)
    func endingGuestControlReleasesHeldInputAndRevokesTheService(_ ending: ControlEnd) async throws {
        let suite = "ControlEnd-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        let sender = RoomVideoSender()
        let (expiry, expire) = AsyncStream<Void>.makeStream()
        let (stops, stopped) = AsyncStream<String>.makeStream()
        let poster = RecordingPoster()
        let door = HostControlDoor(poster: poster, windows: { [] }, frontPID: { 100 },
                                   displayBounds: { _ in CGRect(x: 0, y: 0, width: 100, height: 100) }, refusal: { _, _, _ in nil })
        let controller = LiveSurfaceShareController(appState: state, videoSender: sender,
            biometricGate: BiometricGate(verifier: TestControlBiometric { true }),
            controlDoor: door, controlSurface: { _, _ in .display(1) }, waitForControlExpiry: { _ in
                var events = expiry.makeAsyncIterator()
                _ = await events.next()
            }, transport: { payload in
                if payload["op"] as? String == "surface_control_stop", let actor = payload["actor_id"] as? String {
                    stopped.yield(actor)
                }
                return Self.controlApprovalReply()
            }, defaults: defaults)
        state.surfaceShare = controller
        let now = Date()
        controller.receiveControlRequest(roomID: "room", actorID: "guest", displayName: "Guest", peerKey: nil,
                                         surfaceID: "screen", now: now)
        try #require(await controller.approvePendingControlRequest(now: now.addingTimeInterval(31)))
        let keyDown = RoomControlInputFrame(room_id: "room", surface_id: "screen", from_actor: "guest", stop_generation: 1,
                                            kind: "key_down", key: "shift")
        #expect(door.execute(keyDown) == .executed(events: 1))
        #expect(door.execute(.init(room_id: "room", surface_id: "screen", from_actor: "guest", stop_generation: 1,
                                   kind: "mouse_down", screen_x: 50, screen_y: 50)) == .executed(events: 1))
        switch ending {
        case .lock: state.screenLocked(true)
        case .peerLoss: sender.onControlPeerLost?("room", "guest")
        case .expiry: expire.yield(())
        }
        if ending != .expiry { #expect(controller.activeGuestController == nil) }
        var revoked = stops.makeAsyncIterator()
        #expect(await revoked.next() == "guest")
        #expect(controller.activeGuestController == nil)
        #expect(poster.log.map { $0.0.kind } == [.keyDown, .mouseDown, .mouseUp, .keyUp])
        #expect(door.execute(keyDown) == .ignoredStaleStopGeneration)
    }

    // MARK: - Wave 3: Contextual `⌘K` Surface Command Palette (`surface.capabilities.v1`)

    @Test func surfacePaletteContractGatesHonestLiveActionsAndEnforcesTwoStepEscape() {
        let remoteNow = ComputerNow(entry: OwnComputer(name: "Studio Mac", ssh: ["ssh", "mac2"], screen: true), state: .answers, last: ComputerAnswer(picture: PretendMac.picture("Build")))
        let computerTile = SurfaceTile.fromComputer(remoteNow)

        // Own computer (not in active room share): omits `hide_from_room` honestly, includes live capture/device/memory actions.
        let ownContract = SurfaceCapabilityContract.resolve(for: computerTile, targetName: "Studio Mac", hasPeople: true, isRoomShareActive: false)
        #expect(ownContract.hasPaletteCommand("drop_file"))
        #expect(ownContract.hasPaletteCommand("clip_last_30s"))
        #expect(ownContract.hasPaletteCommand("handwriting_to_text"))
        #expect(ownContract.hasPaletteCommand("export_overlay"))
        #expect(!ownContract.hasPaletteCommand("hide_from_room"), "Never show room-only privacy toggle when not sharing")
        #expect(ownContract.hasPaletteCommand("cursor_look"))
        #expect(ownContract.hasPaletteCommand("circle_and_speak"))
        #expect(ownContract.hasPaletteCommand("handoff_device"))
        #expect(ownContract.hasPaletteCommand("search_memory"))
        #expect(ownContract.hasPaletteCommand("spoken_words"))
        #expect(ownContract.hasPaletteCommand("ai_teams"))

        // Brand-locked sentence-case groups & plain English labels (zero raw endpoints, shortcut right-aligned).
        let circle = ownContract.paletteCommands.first { $0.id == "circle_and_speak" }
        #expect(circle?.shortcut == "⌃⌥" && circle?.title == "Circle and speak")
        let words = ownContract.paletteCommands.first { $0.id == "spoken_words" }
        #expect(words?.title == "Spoken words" && words?.subtitle.contains("ethös") == true)

        // Friend's shared screen: includes `hide_from_room`, omits local-only `clip_last_30s`.
        let friendTile = SurfaceTile.fromShared(friend("Sam's Mac", "Sam"))
        let friendContract = SurfaceCapabilityContract.resolve(for: friendTile, targetName: "Sam", hasPeople: false, isRoomShareActive: true)
        #expect(friendContract.hasPaletteCommand("hide_from_room"))
        #expect(!friendContract.hasPaletteCommand("clip_last_30s"))

        // Brand lock #4: two-step Escape inside drill-downs.
        var nav = SurfacePaletteNavigationState()
        nav.open()
        #expect(nav.isOpen && nav.activeSubViewID == nil)
        nav.drillInto("search_memory")
        #expect(nav.activeSubViewID == "search_memory")
        #expect(nav.handleEscape() == .steppedBack, "First Esc from sub-view returns to palette list")
        #expect(nav.isOpen && nav.activeSubViewID == nil)
        #expect(nav.handleEscape() == .closed, "Second Esc at root closes palette")
        #expect(!nav.isOpen)
    }

    @Test func wallPaletteOffersOnlyWallCommandsAndGatesRoomSharing() {
        let expected = [
            "clip_last_30s", "cursor_look", "circle_and_speak", "handoff_device",
            "search_memory", "spoken_words", "ai_teams",
        ]
        let wall = SurfaceCapabilityContract.resolveForWall()
        #expect(wall.schemaVersion == SurfaceCapabilityContract.currentSchemaVersion)
        #expect(wall.actions.isEmpty)
        #expect(!wall.supportsDirectControl)
        #expect(wall.paletteCommands.map(\.id) == expected)

        let sharing = SurfaceCapabilityContract.resolveForWall(isRoomShareActive: true)
        #expect(sharing.paletteCommands.map(\.id) == [expected[0], "hide_from_room"] + Array(expected.dropFirst()))
    }

    @Test func paletteGatesSlideQuestionAndRenameByTile() {
        let actor = ai("Kai")
        let noScreen = SurfaceTile.fromLocal(actor: actor, feedState: nil, frame: nil, attachment: nil)
        let attached = SurfaceTile.fromLocal(
            actor: actor, feedState: nil, frame: nil,
            attachment: ActorSurfaceAttachment(
                actorID: actor.id, providerID: "desktop_independent_window",
                windowID: 777, label: "Fixture editor", isolatesUserDesktop: false
            )
        )
        let computer = SurfaceTile.fromComputer(ComputerNow(
            entry: OwnComputer(name: "Studio Mac", ssh: ["ssh", "fixture"], screen: true),
            state: .answers, last: ComputerAnswer()
        ))
        let shared = SurfaceTile.fromShared(friend("Sam’s Mac", "Sam"))
        let friendWithoutScreen = SurfaceTile.fromFriend(RoomFriend(id: "sam", name: "Sam", watches: true))

        for (tile, hasScreen, canRename) in [
            (noScreen, false, true), (attached, true, true), (computer, true, false),
            (shared, true, false), (friendWithoutScreen, false, false),
        ] {
            let contract = SurfaceCapabilityContract.resolve(for: tile, targetName: tile.title, hasPeople: true)
            let slide = contract.paletteCommands.first { $0.id == "layer_to_slide" }
            let ask = contract.paletteCommands.first { $0.id == "ask_screen" }
            let rename = contract.paletteCommands.first { $0.id == "rename_actor" }
            #expect((slide != nil) == hasScreen)
            #expect((ask != nil) == hasScreen)
            #expect((rename != nil) == canRename)
            if let slide { #expect(slide.group == "Share and capture" && slide.title == "Save as slide") }
            if let ask { #expect(ask.group == "Screen and devices" && ask.opensSubView) }
            if let rename { #expect(rename.group == "Screen and devices" && rename.opensSubView) }
        }
    }

    @Test func surfacePaletteSavesTheServiceSlideToTheChosenFile() async throws {
        let layerPath = "/surfaces/present:fixture"
        let service = SurfacePaletteService { method, path, query, body in
            #expect(method == "POST" && path == "api/layers/to-slide")
            #expect(query.isEmpty)
            #expect(body?["layer_path"] as? String == layerPath)
            #expect(body?["title"] as? String == "Fixture window")
            return ["ok": true, "slide": [
                "id": "slide_fixture", "title": "Fixture window", "layer_path": layerPath,
                "items": [["title": "Release checklist"]], "marks": [],
            ]]
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-slide-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await service.saveLayerAsSlide(layerPath: layerPath, title: "Fixture window", to: file))
        let slide = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(slide["id"] as? String == "slide_fixture")
        #expect(slide["layer_path"] as? String == layerPath)
        #expect((slide["items"] as? [[String: String]])?.first?["title"] == "Release checklist")
    }

    @Test func surfacePaletteAsksThisMacThroughDecideAndDoesNotSendOtherScreens() async throws {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.palette-ask")
        var calls = 0
        state.controlSocketSend = { path, payload, timeout in
            calls += 1
            #expect(path == state.controlSocketPath)
            #expect(timeout > 5)
            #expect(payload["op"] as? String == "decide")
            let questions = try #require(payload["questions"] as? [[String: String]])
            #expect(questions.count == 1 && questions.first?["kind"] == "predicate")
            #expect(questions.first?["instructions"]?.hasSuffix("Question: What app is open?") == true)
            let name = try #require(questions.first?["name"])
            return ["value": [["name": name, "kind": "predicate", "value": true, "reason": "  Notes is open.  "]]]
        }
        defer { state.controlSocketSend = { _, _, _ in throw URLError(.cannotConnectToHost) } }
        let service = SurfacePaletteService(appState: state)
        let local = SurfaceTile.fromComputer(ComputerNow(
            entry: OwnComputer(name: "This Mac", screen: true), state: .answers, last: ComputerAnswer()
        ))
        #expect(await service.askScreen("  What app is open? ", on: local) == "Notes is open.")
        let shared = SurfaceTile.fromShared(friend("Sam’s Mac", "Sam"))
        #expect(await service.askScreen("What app is open?", on: shared) == nil)
        #expect(calls == 1)
        state.controlSocketSend = { _, _, _ in ["value": [["name": "different_question", "reason": "Wrong answer."]]] }
        #expect(await service.askScreen("What app is open?", on: local) == nil)
        #expect(service.statusIsError)
    }

    @Test func surfacePaletteRenamesThroughPeerIdentityAndWaitsForSuccess() async throws {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.palette-rename")
        var actor = ai("Kai")
        actor.canonicalKey = "fixture:kai"
        state.actors = [actor]
        var status = 503
        var calls = 0
        state.peerTransport = { request in
            calls += 1
            let url = try #require(request.url)
            #expect(request.httpMethod == "POST" && url.path == "/api/peers/fixture:kai/identity")
            let data = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["call_name"] as? String == "Scout")
            #expect(body["name"] as? String == "Scout")
            #expect(body["name_locked"] as? Bool == true)
            return (Data(), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        let service = SurfacePaletteService(appState: state)
        #expect(!(await service.renameActor(actor, to: "  ")))
        #expect(calls == 0)
        #expect(!(await service.renameActor(actor, to: "Scout")))
        #expect(state.actors.first?.name == "Kai")
        status = 200
        #expect(await service.renameActor(actor, to: " Scout "))
        #expect(state.actors.first?.name == "Scout")
        #expect(calls == 2)
    }

    @Test func surfacePaletteServiceCallsRealServiceHTTPPathsForMemoryLexiconTeamsAndLayers() async {
        final class CallRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(method: String, path: String, query: [String: String])] = []
            func record(_ method: String, _ path: String, _ query: [URLQueryItem]) {
                lock.withLock {
                    let map = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
                    calls.append((method, path, map))
                }
            }
        }
        let recorder = CallRecorder()
        let service = SurfacePaletteService(appState: nil) { method, path, query, body in
            recorder.record(method, path, query)
            switch (method, path) {
            case ("GET", "api/memory/facts"):
                return ["facts": [["id": "m1", "text": "Build passed", "app": "Xcode"]]]
            case ("GET", "api/voice/lexicon"):
                return ["terms": ["ethös", "Crokon"]]
            case ("POST", "api/voice/lexicon"):
                let added = (body?["terms"] as? [String]) ?? []
                return ["ok": true, "terms": ["ethös", "Crokon"] + added]
            case ("GET", "api/teams"):
                return ["teams": [["id": "team-1", "name": "Build & Ship", "members": ["Kai", "Mina"]]]]
            case ("POST", "api/teams/team-1/join"):
                return ["ok": true]
            case ("POST", "api/marks/handwriting-to-text"):
                return ["ok": true, "text": "Ship tonight"]
            case ("POST", "api/layers/export"):
                return ["ok": true]
            case ("POST", "api/layers/silence"):
                return ["ok": true]
            default:
                return ["ok": true]
            }
        }

        await service.searchMemory(query: "Build")
        #expect(service.memoryFacts.count == 1 && service.memoryFacts[0].text == "Build passed")

        await service.loadLexicon()
        #expect(service.lexiconTerms == ["ethös", "Crokon"])
        #expect(await service.addLexiconTerm("xDive"))
        #expect(service.lexiconTerms.contains("xDive"))

        await service.loadTeamsAndPresets()
        #expect(service.teams.count == 1 && service.teams[0].name == "Build & Ship")
        #expect(await service.joinTeam(service.teams[0]))

        #expect(await service.convertHandwritingToText(surfaceKey: "computer:studio"))
        #expect(service.statusMessage?.contains("Ship tonight") == true)
        #expect(await service.exportOverlay(surfaceKey: "computer:studio"))
        #expect(await service.toggleHideFromRoom(surfaceKey: "computer:studio"))
        #expect(service.layerHiddenInRoom)
    }
}
