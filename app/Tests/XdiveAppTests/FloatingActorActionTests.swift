import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

private final class RecordedControlCall: @unchecked Sendable {
    struct Entry {
        let socketPath: String
        let op: String
        let actorID: String?
        let actorName: String?
        let harnessID: String?
        let provider: String?
        let text: String?
        let modality: String?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(socketPath: String, payload: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(
            socketPath: socketPath,
            op: (payload["op"] as? String) ?? "",
            actorID: payload["actor_id"] as? String,
            actorName: payload["actor_name"] as? String,
            harnessID: payload["harness_id"] as? String,
            provider: payload["provider"] as? String,
            text: payload["text"] as? String,
            modality: payload["modality"] as? String
        ))
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

@Suite struct FloatingActorActionTests {
    @MainActor
    @Test func inlineMessageRoutesThroughActorSteerAndHarnessSelectionRoutesThroughActorOpenIn() async throws {
        let suite = "ai.xdive.floating-actor-routing-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let recorder = RecordedControlCall()

        state.controlSocketSend = { socketPath, payload, _ in
            recorder.record(socketPath: socketPath, payload: payload)
            return ["ok": true]
        }

        let ada = ActorSeen(
            id: "present:mcp_ada",
            name: "Ada",
            voice: "af_heart",
            working_on: "Reviewing overlay PR",
            speaking: false,
            provider: "claude",
            on_call: true
        )
        state.actors = [ada]

        // A click on its cursor opens its card, ready to type.
        state.overlay.presentActorHoverGlance(for: ada, anchorRect: CGRect(x: 300, y: 200, width: 108, height: 30), expandMessage: true, openPanelWindow: false)
        let card = state.overlay.actorHoverGlance
        #expect(card.isPresented && card.state.actor?.id == ada.id && card.state.messageExpanded)
        let send = try #require(card.onSendMessage)
        #expect(await send(ada, "Please check dark mode contrast too"))

        let steerCalls = recorder.snapshot().filter { $0.op == "actor_steer" }
        #expect(steerCalls.count == 1)
        #expect(steerCalls.first?.actorID == "present:mcp_ada")
        #expect(steerCalls.first?.text == "Please check dark mode contrast too")
        #expect(steerCalls.first?.modality == "text")

        // Picking a program opens the chat there.
        let chosen = InstalledHarnessItem(
            id: "t3-code",
            name: "T3 Code",
            provider: "t3-code",
            category: "ide",
            app_path: "/Applications/T3 Code (Nightly).app",
            launch_kind: "app",
            is_host: true
        )
        let openIn = try #require(card.onOpenIn)
        openIn(ada, chosen)

        // Wait briefly for the non-blocking fire-and-forget `actor_open_in` task.
        for _ in 0..<25 where !recorder.snapshot().contains(where: { $0.op == "actor_open_in" }) {
            try? await Task.sleep(for: .milliseconds(20))
        }

        let openCalls = recorder.snapshot().filter { $0.op == "actor_open_in" }
        #expect(openCalls.count == 1)
        #expect(openCalls.first?.actorID == "present:mcp_ada")
        #expect(openCalls.first?.actorName == "Ada")
        #expect(openCalls.first?.harnessID == "t3-code")
        #expect(openCalls.first?.provider == "claude")
    }

    /// The orb and the cursors are switched apart: a hidden orb leaves the cursor its clicks, and everywhere else a click goes through.
    @Test func onlyTheCursorYouRestOnTakesClicksEvenWithTheOrbHidden() {
        let cursor = CGRect(x: 420, y: 260, width: 112, height: 47)
        func takes(_ x: CGFloat, _ y: CGFloat, visible: Bool = false, cursor: CGRect? = cursor) -> Bool {
            OverlayController.shouldCaptureMouseEvents(pointer: CGPoint(x: x, y: y), visible: visible, pillRect: CGRect(x: 700, y: 850, width: 120, height: 30), cursor: cursor, isDraggingPill: false)
        }
        #expect(takes(470, 275))
        #expect(!takes(470, 275, cursor: nil))
        #expect(!takes(760, 865) && takes(760, 865, visible: true))
        for (x, y) in [(50, 50), (420, 320), (700, 400), (1380, 820)] as [(CGFloat, CGFloat)] {
            #expect(!takes(x, y, visible: true), "\(x), \(y) must go to the window underneath")
        }
    }

    @MainActor @Test func floatingVoiceOrbDefaultsHiddenPersistsToggleAndControlsOverlay() throws {
        let suite = "ai.xdive.floating-orb-setting-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        #expect(state.showFloatingVoiceOrb == false)
        #expect(state.overlay.model.visible == false)

        // Toggling ON persists and immediately makes the intact overlay visible.
        state.showFloatingVoiceOrb = true
        #expect(state.overlay.model.visible == true)
        #expect(store.object(forKey: "showFloatingVoiceOrb") as? Bool == true)

        // Fresh launch restores the persisted ON state.
        let relaunched = AppState(store: store)
        #expect(relaunched.showFloatingVoiceOrb == true)
        #expect(relaunched.overlay.model.visible == true)

        // Toggling OFF hides it again.
        relaunched.showFloatingVoiceOrb = false
        #expect(relaunched.overlay.model.visible == false)
        #expect(store.object(forKey: "showFloatingVoiceOrb") as? Bool == false)

        // Settings sidebar search finds the General pane for "floating voice orb".
        #expect(SettingsView.Pane.matching("floating voice orb").contains(.general))
    }

    @MainActor @Test func fetchInstalledHarnessesDecodesLiveNineItemEnvelope() async throws {
        let suite = "ai.xdive.live-harnesses-envelope.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let liveReplyJSON = #"""
        {"value":{"count":9,"harnesses":[{"accepts_workspace_arg":false,"app_path":"/Applications/Antigravity.app","binary_path":"/usr/local/bin/agy","category":"ide","cli_resume_flag":["--conversation"],"id":"antigravity","is_host":false,"launch_kind":"app","name":"Antigravity","provider":"antigravity","terminal":null},{"accepts_workspace_arg":false,"app_path":"/Applications/Claude.app","binary_path":"/usr/local/bin/claude","category":"cli","cli_resume_flag":["--resume"],"id":"claude-code","is_host":false,"launch_kind":"terminal","name":"Claude Code","provider":"claude","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":"/Applications/ChatGPT.app","binary_path":"/usr/local/bin/codex","category":"cli","cli_resume_flag":["resume"],"id":"codex","is_host":false,"launch_kind":"terminal","name":"Codex","provider":"openai","terminal":"terminal"},{"accepts_workspace_arg":true,"app_path":"/Applications/Cursor.app","binary_path":"/usr/local/bin/cursor","category":"ide","cli_resume_flag":["--resume"],"id":"cursor","is_host":false,"launch_kind":"app","name":"Cursor","provider":"cursor","terminal":null},{"accepts_workspace_arg":false,"app_path":"/Applications/T3 Code (Nightly).app","binary_path":"/usr/local/bin/t3","category":"ide","cli_resume_flag":["--thread"],"id":"t3-code","is_host":false,"launch_kind":"app","name":"T3 Code","provider":"t3-code","terminal":null},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/gemini","category":"cli","cli_resume_flag":["--resume"],"id":"gemini-cli","is_host":false,"launch_kind":"terminal","name":"Gemini CLI","provider":"gemini","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/hermes","category":"orchestrator","cli_resume_flag":["--session"],"id":"hermes","is_host":false,"launch_kind":"terminal","name":"Hermes","provider":"hermes","terminal":"terminal"},{"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/opencode","category":"cli","cli_resume_flag":["--session"],"id":"opencode","is_host":false,"launch_kind":"terminal","name":"OpenCode","provider":"opencode","terminal":"terminal"},{"app_path":"/System/Applications/Utilities/Terminal.app","binary_path":null,"category":"terminal","id":"terminal","is_host":false,"launch_kind":"terminal","name":"Terminal","provider":"local","terminal":"terminal"}],"ok":true,"terminal":"terminal"}}
        """#
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(liveReplyJSON.utf8)) as? [String: Any])

        let state = AppState(store: store)
        state.controlSocketSend = { _, _, _ in parsed }

        let actor = ActorSeen(id: "present:agy", name: "Antigravity", voice: nil, working_on: nil, speaking: false, provider: "antigravity", on_call: true)
        let harnesses = await state.fetchInstalledHarnesses(for: actor)
        #expect(harnesses.count == 9)
        #expect(harnesses.first?.id == "antigravity")
        #expect(harnesses.last?.id == "terminal")
    }
}
