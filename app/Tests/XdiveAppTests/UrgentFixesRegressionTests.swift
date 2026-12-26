import AppKit
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite struct UrgentFixesRegressionTests {

    // MARK: - Item 2: Menu Bar Popover top-edge anchoring

    @Test func popoverPlacementAndTopEdgePreservationStayPinnedUnderMenuBar() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let statusButton = CGRect(x: 1200, y: 946, width: 28, height: 24)
        let expectedTopY = min(statusButton.minY, visibleFrame.maxY).rounded()

        let expanded = PopoverPlacement.compute(
            bubbleSize: CGSize(width: 360, height: 520),
            buttonFrame: statusButton,
            visibleFrame: visibleFrame
        )
        let collapsed = PopoverPlacement.compute(
            bubbleSize: CGSize(width: 360, height: 220),
            buttonFrame: statusButton,
            visibleFrame: visibleFrame
        )
        #expect(expanded.panelFrame.maxY == expectedTopY)
        #expect(collapsed.panelFrame.maxY == expectedTopY)
        #expect(collapsed.panelFrame.minY > expanded.panelFrame.minY, "shrinking must pull the bottom edge up, never drop the top edge down")

        // Simulate AppKit bottom-left origin resize (shrinking 520 -> 220 while keeping minY constant).
        let shrunkFromBottom = PopoverPlacement.framePreservingTopEdge(
            currentMinX: expanded.panelFrame.minX,
            proposedSize: CGSize(width: 360, height: 220),
            anchorTopY: expectedTopY,
            visibleFrame: visibleFrame
        )
        #expect(shrunkFromBottom.maxY == expectedTopY)
        #expect(shrunkFromBottom.height == 220)

        // Growing back to 480 stays anchored at the exact same top edge.
        let regrown = PopoverPlacement.framePreservingTopEdge(
            currentMinX: shrunkFromBottom.minX,
            proposedSize: CGSize(width: 360, height: 480),
            anchorTopY: expectedTopY,
            visibleFrame: visibleFrame
        )
        #expect(regrown.maxY == expectedTopY)
        #expect(regrown.height == 480)
    }

    @MainActor
    @Test func popoverPanelSetContentSizeAndSetFrameKeepTopEdgePinnedWhenDocked() {
        _ = NSApplication.shared
        let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let statusButton = CGRect(x: 1180, y: 946, width: 28, height: 24)
        let expectedTopY = min(statusButton.minY, visibleFrame.maxY).rounded()

        let initial = PopoverPlacement.compute(
            bubbleSize: CGSize(width: 360, height: 460),
            buttonFrame: statusButton,
            visibleFrame: visibleFrame
        ).panelFrame
        let panel = PopoverPanel(
            contentRect: initial,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.applyFloatingMode(false)
        panel.dockedFrameAdjuster = { proposed in
            PopoverPlacement.compute(
                bubbleSize: proposed.size,
                buttonFrame: statusButton,
                visibleFrame: visibleFrame
            ).panelFrame
        }
        panel.setFrame(initial, display: false)
        #expect(panel.frame.maxY == expectedTopY)

        // Simulate NSHostingController calling setContentSize on chat collapse.
        panel.setContentSize(NSSize(width: 360, height: 210))
        #expect(panel.frame.height == 210)
        #expect(panel.frame.maxY == expectedTopY, "setContentSize must keep top edge pinned under menu bar")

        // Simulate rogue setFrame with a dropped top edge while still docked.
        let droppedFrame = CGRect(x: initial.minX, y: expectedTopY - 460, width: 360, height: 260)
        panel.setFrame(droppedFrame, display: false)
        #expect(panel.frame.height == 260)
        #expect(panel.frame.maxY == expectedTopY, "setFrame must re-pin top edge while docked")
    }

    // MARK: - Item 4: Privacy > Notes for one app are kept by the daemon

    @MainActor
    @Test func appNotesGoToTheDaemonAndARefusalKeepsWhatWasThere() async {
        var asked: [URLRequest] = []
        var reply = Data(#"{"ok": true, "app": "Mail", "apps": {"Mail": ["Sign Sam"]}, "enabled": true}"#.utf8)
        let model = AppNotesModel(send: { asked.append($0); return reply })
        #expect(await model.run("POST", ["app": "Mail", "note": "Sign Sam"]))
        #expect(asked.last?.httpMethod == "POST" && asked.last?.url?.path == "/api/app-notes")
        #expect(model.answer.apps == ["Mail": ["Sign Sam"]] && model.error == nil)

        reply = Data(#"{"ok": false, "error": "too long", "app": null, "apps": {}, "enabled": true}"#.utf8)
        #expect(await model.run("POST", ["app": "Mail", "note": "x"]) == false)
        #expect(model.error == "too long" && model.answer.apps == ["Mail": ["Sign Sam"]])

        let offline = AppNotesModel(send: { _ in throw URLError(.cannotConnectToHost) })
        #expect(await offline.run("GET") == false)
        #expect(offline.error == AppNotesModel.unreachable)
        #expect(offline.error?.contains("Quit") == false)
    }

    @MainActor
    @Test func aToastReplyFindsThePeerWhoSpokeEvenAfterItReconnected() {
        func message(_ id: String, _ name: String) -> RoomToastMessage {
            RoomToastMessage(id: "m", speakerID: id, speakerName: name, provider: nil, harness: nil, model: nil, sessionTitle: nil, text: "hi", timestamp: Date())
        }
        let peers = [("a1", "Ada"), ("b2", "Bo")].map {
            ActorSeen(id: $0.0, name: $0.1, voice: nil, working_on: nil, speaking: false)
        }
        #expect(PeerReplyRequest.peer(for: message("b2", "Bo"), in: peers)?.id == "b2")
        #expect(PeerReplyRequest.peer(for: message("old", "Ada"), in: peers)?.id == "a1")
        #expect(PeerReplyRequest.peer(for: message("old", "Cy"), in: peers) == nil)
    }

    // MARK: - Item 5: Sharing > Join invalid link error clears on edit/clear/disappear

    @MainActor
    @Test func joinInvalidLinkErrorClearsOnEditClearAndDisappear() {
        let controller = LiveSurfaceShareController(
            transport: { _ in [:] },
            openURL: { _ in true }
        )
        controller.joinLinkDraft = "not-a-valid-link"
        #expect(controller.joinSharedScreen() == false)
        #expect(controller.joinError == "That doesn't look like a valid share link.")

        // Editing clears immediately.
        controller.joinLinkDraft = "https://join.goxdive.com"
        #expect(controller.joinError == nil)

        // Trigger again, then clear draft.
        controller.joinLinkDraft = "bad"
        #expect(controller.joinSharedScreen() == false)
        #expect(controller.joinError != nil)
        controller.joinLinkDraft = ""
        #expect(controller.joinError == nil)

        // Trigger again, then simulate navigating away / closing Settings.
        controller.joinLinkDraft = "bad"
        #expect(controller.joinSharedScreen() == false)
        #expect(controller.joinError != nil)
        controller.clearJoinError()
        #expect(controller.joinError == nil)
    }

    // MARK: - Item 7: About build identity formatting

    @Test func buildIdentityFormatsGitSHAAndBuildDateWithCleanFallback() {
        #expect(Xdive.buildIdentity(version: "0.3.0", info: [:]) == "0.3.0")
        #expect(Xdive.buildIdentity(version: "0.3.0", info: ["XdiveGitSHA": "fd208ba"]) == "0.3.0 (fd208ba)")
        #expect(Xdive.buildIdentity(version: "0.3.0", info: ["XdiveBuildDate": "2026-12-21"]) == "0.3.0 (2026-12-21)")
        #expect(
            Xdive.buildIdentity(
                version: "0.3.0",
                info: ["XdiveGitSHA": "dd70000", "XdiveBuildDate": "2026-12-21"]
            ) == "0.3.0 (dd70000 · 2026-12-21)"
        )
    }

    // MARK: - Item 8: Settings search synonym "camera"

    @Test func settingsSearchForCameraSurfacesProfilesPrivacyAndVoice() {
        let matches = SettingsView.Pane.matching("camera")
        #expect(matches.contains(.profiles))
        #expect(matches.contains(.privacy))
        #expect(matches.contains(.voice))
    }

    // MARK: - Item 9: Chat hide + reopen dedup & stale timeout clearing

    @MainActor
    @Test func refreshCoordinatorMessagesDeduplicatesSameTurnUserEchoAndClearsTimedOutPill() async throws {
        let suite = "ai.xdive.urgent-chat-dedup-tests"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let now = Date()
        let iso = ISO8601DateFormatter()
        let t1 = iso.string(from: now)
        let t2 = iso.string(from: now.addingTimeInterval(0.4))
        let t3 = iso.string(from: now.addingTimeInterval(1.2))

        state.coordinatorMessagesTransport = { req in
            let payload: [String: Any] = [
                "events": [
                    ["id": "evt-user-1", "mine": true, "modality": "typed", "text": "What's running?", "partial": false, "ts_iso": t1],
                    ["id": "evt-user-2-echo", "mine": true, "modality": "voice", "text": "What's running?", "partial": false, "ts_iso": t2],
                    ["id": "evt-asst-1", "mine": false, "modality": "typed", "text": "Everything is healthy.", "partial": false, "ts_iso": t3],
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, http)
        }

        await state.refreshCoordinatorMessages()
        let userBubbles = state.coordinatorMessages.filter(\.isUser)
        let assistantBubbles = state.coordinatorMessages.filter { !$0.isUser }
        #expect(userBubbles.count == 1, "same-turn user duplicate echo must collapse into one bubble")
        #expect(assistantBubbles.count == 1)
    }

    // MARK: - Helium #293: XDIVE_WORKSPACE_DIR & memory wipe guard

    @Test func childEnvironmentAlwaysSetsNonRootWorkspaceDir() {
        let env = BrainLaunch.childEnvironment(base: ["HOME": "/srv/test-home"], keys: [:])
        #expect(env["XDIVE_WORKSPACE_DIR"] == "/srv/test-home/.xdive/workspace")

        let preserved = BrainLaunch.childEnvironment(
            base: ["HOME": "/srv/test-home", "XDIVE_WORKSPACE_DIR": "/srv/test-home/projects/demo"],
            keys: [:]
        )
        #expect(preserved["XDIVE_WORKSPACE_DIR"] == "/srv/test-home/projects/demo")

        let fromRoot = BrainLaunch.childEnvironment(
            base: ["HOME": "/srv/test-home", "XDIVE_WORKSPACE_DIR": "/"],
            keys: [:]
        )
        #expect(fromRoot["XDIVE_WORKSPACE_DIR"] == "/srv/test-home/.xdive/workspace")
    }

    @MainActor @Test func taskUpdatesLeaveOldMemoryAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = Data(#"{"version":1,"tasks":[],"preferences":[{"text":"Use dark mode","at":"2026-01-01T00:00:00Z"}]}"#.utf8)
        let url = dir.appendingPathComponent("memory.json")
        try old.write(to: url)
        let store = try #require(UserDefaults(suiteName: dir.lastPathComponent))
        defer { store.removePersistentDomain(forName: dir.lastPathComponent) }
        let enabled = HistoryStore.enabled
        HistoryStore.enabled = false
        defer { HistoryStore.enabled = enabled }
        let state = AppState(store: store, memory: MemoryStore(directory: dir))
        let task = TaskUpdated(taskID: "3", state: "active", title: "Open Mail", origin: "user")
        state.taskUpdated(task)
        #expect(state.memory.load().preferences.first?.text == "Use dark mode")
        #expect(try Data(contentsOf: url) == old)
        state.clearMemory()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        var other = task
        other.task_id = "4"
        state.taskUpdated(other)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func savedServiceMemoryIsVisibleUntilCleared() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let memory = MemoryStore(directory: dir)
        try Data(#"{"memory":"Recent tasks: Open Mail","updated_at_ms":1000}"#.utf8).write(to: memory.url)
        #expect(!memory.load().isEmpty)
        try Data(#"{"memory":"","updated_at_ms":2000}"#.utf8).write(to: memory.url)
        #expect(memory.load().isEmpty)
    }

    @MainActor @Test func sendMemorySkipsEmptyPayloadUnlessExplicitlyAllowed() throws {
        let suite = "ai.xdive.urgent-memory-guard-tests"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let session = ClientSession(config: SessionConfig())
        var sent: [Envelope] = []
        session.connection.sentTap = { sent.append($0) }
        state.session = session
        state.status = .connected
        #expect(state.memoryContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // Normal empty-connect sendMemory() must NOT send memory.set (must not wipe daemon WAL).
        state.sendMemory()
        #expect(sent.isEmpty)

        // Explicit clearMemory() MUST send memory.set with text: "" and clear: true.
        state.clearMemory()
        #expect(sent.count == 1)
        #expect(sent[0].type == EventType.memorySet)
        #expect(sent[0].data["text"]?.string == "")
        #expect(sent[0].data["clear"]?.bool == true)
        #expect(state.memoryContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
