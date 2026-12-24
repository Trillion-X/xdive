import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

@MainActor
@Suite struct StepInTests {
    private let nova = ActorSeen(id: "present:n", name: "Nova", voice: "af_heart", working_on: "Mail", speaking: false, provider: "claude", on_call: true)

    private final class Told: @unchecked Sendable { var said: [String] = [] }

    @Test func keysGoAsTheKeyTheLettersOrTheShortcutTheyAre() {
        typealias More = StepInNSView.More
        func typed(_ code: UInt16, _ characters: String, _ plain: String, _ modifiers: [String] = []) -> More? {
            StepInNSView.typed(code: code, characters: characters, plain: plain, modifiers: modifiers)?.1
        }
        #expect(typed(4, "h", "h") == More(text: "h"))
        #expect(typed(4, "H", "H", ["shift"]) == More(text: "H"))
        #expect(typed(14, "é", "e", ["option"]) == More(text: "é"))
        #expect(typed(9, "v", "v", ["cmd"]) == More(key: "v", modifiers: ["cmd"]))
        #expect(typed(36, "\r", "\r") == More(key: "return"))
        #expect(typed(123, "\u{F702}", "\u{F702}", ["shift", "option"]) == More(key: "left", modifiers: ["shift", "option"]))
        #expect(typed(50, "", "") == nil, "a dead key makes nothing yet")
    }

    @Test func whatThePersonDoesGoesToTheAppThereInOrderAndNeverToTheirOwnPointer() async throws {
        let suite = "ai.xdive.stepin.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store)
        let told = Told(), keys = Told()
        state.controlSocketSend = { _, payload, _ in
            if payload["op"] as? String == "actor_steer" { told.said.append(payload["text"] as? String ?? "") }
            return ["ok": true]
        }
        state.actors = [nova]
        let mac = PretendMac()
        mac.standing = [
            PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "", frame: CGRect(x: -1280, y: 32, width: 640, height: 768)),
            PlacedWindow(windowID: 3, pid: 300, appName: "Notes", title: "", frame: CGRect(x: -640, y: 32, width: 640, height: 768)),
        ]
        let poster = RecordingPoster()
        let desktops = AIDesktops(backend: mac, places: mac, mover: mac)
        let viewer = SurfaceViewerController(
            appState: state, surfaceHub: ActorSurfaceStreamHub(desktops: desktops, captureBackend: mac),
            inputRouter: SurfaceInputRouter(poster: poster, places: mac) { window in
                keys.said.append("take \(window.appName)")
                return { keys.said.append("back \(window.appName)") }
            }
        )
        defer { withExtendedLifetime(state) { viewer.stop() } }
        viewer.open(actors: [])
        let id = viewer.newDesktop(name: "Inbox", owner: nova)
        _ = await desktops.ready(id)
        for _ in 0..<400 where viewer.desktops.first?.state != .live { try await Task.sleep(for: .milliseconds(5)) }
        viewer.focusActor(nova)
        viewer.stepIn()
        #expect(desktops[id]?.personIsIn == true)
        let tile = try #require(viewer.openTile())

        viewer.input(.mouseDown, at: CGPoint(x: 0.75, y: 0.5), on: tile)
        viewer.input(.mouseDrag, at: CGPoint(x: 0.25, y: 0.5), on: tile)
        viewer.input(.mouseUp, at: CGPoint(x: 0.25, y: 0.5), .init(clicks: 2), on: tile)
        viewer.input(.text, at: nil, .init(text: "hello"), on: tile)
        viewer.input(.keyTap, at: nil, .init(key: "v", modifiers: ["cmd"]), on: tile)
        for _ in 0..<400 where poster.log.count < 6 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(poster.log.map(\.0.kind) == [.mouseDown, .mouseDrag, .mouseUp, .unicode, .keyDown, .keyUp])
        #expect(poster.log.allSatisfy { $0.1 == .process(300) }, "a drag that leaves Notes still ends in Notes, and the keys follow it")
        #expect(poster.log[2].0.clickState == 2)
        #expect(keys.said == ["take Notes"], "Notes listens to its window here, once for the whole visit")

        // The AI is held up only while the person is in, and hears about it only if it tried.
        #expect(!desktops.mayAct(on: id))
        viewer.handBack()
        #expect(desktops.mayAct(on: id))
        for _ in 0..<400 where told.said.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(told.said.count == 1)
        #expect(keys.said == ["take Notes", "back Notes"], "and to the person's own window again after it")
        viewer.stepIn()
        viewer.showWall()
        #expect(desktops[id]?.personIsIn == false, "leaving the picture hands it back")
        try await Task.sleep(for: .milliseconds(60))
        #expect(told.said.count == 1)
    }
}
