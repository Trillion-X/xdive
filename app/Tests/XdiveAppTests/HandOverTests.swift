import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

@MainActor
@Suite struct HandOverTests {
    private let mail = PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "Inbox", frame: CGRect(x: 100, y: 300, width: 900, height: 600))
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func ai(_ id: String, _ name: String) -> ActorSeen {
        ActorSeen(id: "present:\(id)", name: name, voice: "af_heart", working_on: "Working", speaking: false, provider: "claude", on_call: true)
    }

    private final class Told: @unchecked Sendable { var said: [(String, String)] = [] }

    private func make(_ actors: [ActorSeen]) -> (HandOver, SurfaceViewerController, AIDesktops, PretendMac, Told, () -> Void) {
        let suite = "ai.xdive.handover.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        let state = AppState(store: store)
        let told = Told()
        state.controlSocketSend = { _, payload, _ in
            if payload["op"] as? String == "actor_steer" { told.said.append((payload["actor_id"] as? String ?? "", payload["text"] as? String ?? "")) }
            return ["ok": true]
        }
        state.actors = actors
        let mac = PretendMac()
        mac.standing = [mail]
        let desktops = AIDesktops(backend: mac, places: mac, mover: mac)
        let viewer = SurfaceViewerController(appState: state, surfaceHub: ActorSurfaceStreamHub(desktops: desktops, captureBackend: mac))
        return (HandOver(viewer: viewer, places: mac, shelf: false), viewer, desktops, mac, told, { withExtendedLifetime(state) { viewer.stop() }; store.removePersistentDomain(forName: suite) })
    }

    private func middle(_ n: Int, _ over: HandOver) throws -> CGPoint {
        let open = try #require(over.open)
        let tile = open.layout.tiles[n]
        return CGPoint(x: open.layout.x(on: open.screen) + tile.midX, y: open.screen.minY + open.layout.top + tile.midY)
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }

    @Test func anAppLetGoOnADesktopGoesThereTheAIIsToldAndItComesBackToWhereItStood() async throws {
        let nova = ai("n", "Nova")
        let (over, viewer, desktops, mac, told, done) = make([nova])
        defer { done() }
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        _ = await desktops.ready(id)
        try await until { viewer.desktops.first?.state == .live }

        over.pressed(at: CGPoint(x: 400, y: 310))
        mac.standing = [mail.at(mail.frame.offsetBy(dx: 200, dy: -290))]
        over.dragged(to: CGPoint(x: 600, y: 60))
        over.openShelf(on: screen)
        over.dragged(to: try middle(0, over))
        #expect(viewer.landing == .desktop(id), "the one it lands on is lit")
        over.released(at: try middle(0, over))
        try await until { !told.said.isEmpty }
        #expect(mac.moved.first?.0 == 2 && viewer.landing == nil)
        #expect(desktops[id]?.homes[2] == mail.frame)
        #expect(told.said.first?.0 == nova.id && told.said.first?.1.contains("Mail") == true)

        let there = try #require(viewer.windows(on: id).first)
        await viewer.takeBack(there, from: id)
        #expect(mac.standing.first?.frame == mail.frame)
        #expect(told.said.count == 2)
    }

    @Test func anAIWithoutADesktopGetsOneAndAnEmptyOneIsNotLeftWhenTheWindowWouldNotMove() async throws {
        let (_, viewer, desktops, mac, told, done) = make([ai("k", "Kai")])
        defer { done() }
        mac.movesWindows = false
        #expect(await viewer.give(mail, home: mail.frame, to: .actor("present:k")) == false)
        #expect(desktops.all.isEmpty && told.said.isEmpty)
        mac.movesWindows = true
        #expect(await viewer.give(mail, home: mail.frame, to: .actor("present:k")))
        #expect(desktops.all.first?.name == "Kai" && desktops.all.first?.ownerID == "present:k")
    }

    @Test func lettingGoAnywhereElseMovesNothing() async throws {
        let (over, viewer, desktops, mac, told, done) = make([ai("n", "Nova")])
        defer { done() }
        over.pressed(at: CGPoint(x: 400, y: 310))
        mac.standing = [mail.at(mail.frame.offsetBy(dx: 0, dy: -290))]
        over.dragged(to: CGPoint(x: 400, y: 100))
        over.openShelf(on: screen)
        over.released(at: CGPoint(x: 400, y: 20))
        #expect(over.open == nil && viewer.landing == nil, "in the menu bar, above the pictures")

        over.pressed(at: CGPoint(x: 400, y: 200))
        over.openShelf(on: screen)
        over.released(at: try middle(0, over))
        #expect(over.open == nil, "a click that carried nothing hands nothing over")
        #expect(mac.moved.isEmpty && desktops.all.isEmpty && told.said.isEmpty)
    }

    @Test func theShelfHoldsAsManyAsFitAndHitsWhatItDraws() {
        for count in 1...30 {
            let shelf = ShelfLayout(count: count, screenWidth: 1728)
            #expect(shelf.size.width <= 1728 && shelf.tiles.count == min(count, 10))
            #expect(shelf.tiles.allSatisfy { $0.width >= 150 && $0.maxX < shelf.size.width && $0.maxY < shelf.size.height })
        }
        #expect(ShelfLayout(count: 0, screenWidth: 1728).tiles.isEmpty)
    }

    @Test func theShelfDrawsInBothLooks() async throws {
        let people = [ai("n", "Nova"), ai("k", "Kai"), ai("j", "Juno"), ai("r", "Rex")]
        let (_, viewer, desktops, _, _, done) = make(people)
        defer { done() }
        let first = viewer.newDesktop(name: "Inbox", owner: people[0])
        viewer.newDesktop(name: "Build runner", owner: people[1])
        for desktop in desktops.all { _ = await desktops.ready(desktop.id) }
        try await until { viewer.desktops.count == 2 && viewer.desktops.allSatisfy { $0.state == .live } }
        viewer.setShelfOpen(true)
        try await until { viewer.frames.count == 2 }
        viewer.landing = .desktop(first)
        let layout = ShelfLayout(count: viewer.takers().count, screenWidth: 1728)
        for dark in [true, false] {
            let host = NSHostingView(rootView: HandOverShelfView(controller: viewer, layout: layout).environment(\.livingAvatarStatic, true).padding(24))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: layout.size.width + 48, height: layout.size.height + 48), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            #expect(png.count > 4000)
            if let folder = ProcessInfo.processInfo.environment["XDIVE_DESKTOPS_PICTURES"] {
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("shelf-\(dark ? "dark" : "light").png"))
            }
        }
        viewer.setShelfOpen(false)
    }
}
