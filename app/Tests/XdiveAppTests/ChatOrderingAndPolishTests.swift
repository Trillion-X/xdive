import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@Suite("Chat ordering, markdown, internal transport IDs, and camera/resize polish", .serialized)
struct ChatOrderingAndPolishTests {

    @MainActor private func makeIsolatedState() -> AppState {
        let suiteName = "ai.xdive.test.chat-ordering.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AppState(store: defaults, memory: MemoryStore(directory: dir))
    }

    @MainActor
    @Test("Chronological ordering stays [user, assistant] across partial -> final -> say -> final")
    func chronologicalVoiceOrderingNeverReverses() {
        let state = makeIsolatedState()
        state.coordinatorMessages = []

        // Turn 1: earlier user + assistant reply
        let t0 = Date(timeIntervalSince1970: 1_000)
        state.recordCoordinatorMessage(
            id: "desk:app:user:1",
            role: "user",
            text: "Earlier question",
            partial: false,
            modality: "voice",
            timestamp: t0
        )
        state.recordCoordinatorMessage(
            id: "desk:app:assistant:1",
            role: "assistant",
            text: "Earlier answer",
            partial: false,
            modality: "voice",
            timestamp: t0.addingTimeInterval(0.5)
        )

        // Turn 2: user partial voice -> user final -> assistant say (even with identical/reused text or ID!) -> assistant final
        let t1 = t0.addingTimeInterval(1.0)
        state.recordCoordinatorMessage(
            id: "desk:app:user:2",
            role: "user",
            text: "Hey can you",
            partial: true,
            modality: "voice",
            timestamp: t1
        )
        #expect(state.coordinatorMessages.count == 3)
        #expect(state.coordinatorMessages.last?.isUser == true)
        #expect(state.coordinatorMessages.last?.partial == true)

        // Next partial updates the ONE live user bubble in-place (even if event ID ticks to a new ms!).
        state.recordCoordinatorMessage(
            id: "desk:app:user:2b",
            role: "user",
            text: "Hey can you check status",
            partial: true,
            modality: "voice",
            timestamp: t1.addingTimeInterval(0.2)
        )
        #expect(state.coordinatorMessages.count == 3)
        #expect(state.coordinatorMessages.last?.text == "Hey can you check status")
        #expect(state.coordinatorMessages.last?.partial == true)

        // Final locks that same bubble in place.
        state.recordCoordinatorMessage(
            id: "desk:app:user:2b",
            role: "user",
            text: "Hey can you check status?",
            partial: false,
            modality: "voice",
            timestamp: t1.addingTimeInterval(0.4)
        )
        #expect(state.coordinatorMessages.count == 3)
        #expect(state.coordinatorMessages.last?.isUser == true)
        #expect(state.coordinatorMessages.last?.partial == false)
        #expect(state.coordinatorMessages.last?.text == "Hey can you check status?")

        // Assistant reply reusing an earlier ID or repeating earlier text MUST append AFTER the latest user message.
        state.recordCoordinatorMessage(
            id: "desk:app:assistant:1",
            role: "assistant",
            text: "Earlier answer",
            partial: false,
            modality: "voice",
            timestamp: t1.addingTimeInterval(0.8)
        )
        #expect(state.coordinatorMessages.count == 4)
        #expect(state.coordinatorMessages[2].isUser == true)
        #expect(state.coordinatorMessages[3].isUser == false)
        #expect(state.coordinatorMessages[3].text == "Earlier answer")

        // Stale assistant event ID check reports false once a newer user turn sits after it.
        #expect(CoordinatorMessageDeduplicator.canContinueAssistantBubble(
            eventID: "desk:app:assistant:1",
            in: state.coordinatorMessages
        ) == true)

        // Add another user prompt; now the old assistant bubble MUST NOT be continued.
        state.recordCoordinatorMessage(
            id: "desk:app:user:3",
            role: "user",
            text: "One more thing",
            partial: false,
            modality: "voice",
            timestamp: t1.addingTimeInterval(1.2)
        )
        #expect(CoordinatorMessageDeduplicator.canContinueAssistantBubble(
            eventID: "desk:app:assistant:1",
            in: state.coordinatorMessages
        ) == false)

        state.recordCoordinatorMessage(
            id: "desk:app:assistant:3",
            role: "assistant",
            text: "On it!",
            partial: true,
            modality: "voice",
            timestamp: t1.addingTimeInterval(1.5)
        )
        state.recordCoordinatorMessage(
            id: "desk:app:assistant:3",
            role: "assistant",
            text: "On it! Everything looks green.",
            partial: false,
            modality: "voice",
            timestamp: t1.addingTimeInterval(1.8)
        )

        let roles = state.coordinatorMessages.map(\.isUser)
        #expect(roles == [true, false, true, false, true, false])
        #expect(state.coordinatorMessages.last?.text == "On it! Everything looks green.")
        #expect(state.coordinatorMessages.last?.partial == false)
    }

    @MainActor
    @Test("Raw mcp_rust_* internal transport IDs are hidden or formatted cleanly")
    func internalMCPTransportIDsAreFiltered() {
        #expect(ActiveActors.isInternalTransportID("mcp_rust_1a297f8c3d"))
        #expect(ActiveActors.isInternalTransportID("MCP_RUST_999"))
        #expect(!ActiveActors.isInternalTransportID("Claude Code"))
        #expect(!ActiveActors.isInternalTransportID("Ada"))

        let rawTransportActor = ActorSeen(
            id: "mcp_rust_1a297f8c3d",
            name: "mcp_rust_1a297f8c3d",
            voice: nil,
            working_on: nil,
            speaking: false,
            on_call: true
        )
        let namedActor = ActorSeen(
            id: "present:ada",
            name: "Ada",
            voice: nil,
            working_on: nil,
            speaking: false,
            provider: "claude",
            on_call: true
        )
        let strip = ActiveActors.strip(from: [rawTransportActor, namedActor])
        #expect(strip.visible.map(\.id) == ["present:ada"])
        #expect(ActiveActors.chipLabel(for: rawTransportActor) == nil)
        #expect(ActiveActors.shortName(for: "mcp_rust_1a297f8c3d") == "Agent")
        #expect(ActiveActors.shortName(for: "actor:mcp_rust_1a297f8c3d") == "Agent")
        #expect(ActiveActors.shortName(for: "Ada") == "Ada")
        #expect(ActiveActors.isInternalTransportID("actor:mcp_rust_1a297f8c3d"))
        #expect(ActiveActors.isInternalTransportID("layer:mcp_rust_1a297f8c3d"))
        #expect(ActiveActors.sanitizeLayerTitle("mcp_rust_1a297f8c3d's layer", fallbackActorName: "Agent") == "Agent's layer")

        // SpaceLayersView hides empty raw mcp_rust_* transport layers and sanitizes non-empty ones.
        let seeded = SpaceLayersController.seedFromConnectedActors(
            localActorID: "actor:me",
            localDisplayName: "Me",
            liveActors: [rawTransportActor, namedActor]
        )
        #expect(!seeded.contains(where: { $0.actorName.lowercased().contains("mcp_rust") || $0.title.lowercased().contains("mcp_rust") }))
        #expect(seeded.contains(where: { $0.actorID == "present:ada" }))

        let built = SpaceLayersController.buildLayers(
            from: [[
                "layer_id": "layer:mcp_rust_abc",
                "actor_id": "mcp_rust_abc",
                "actor_kind": "actor",
                "kind": "stroke",
                "hidden": false,
                "deleted": false,
                "payload": ["title": "mcp_rust_abc's layer"],
            ]],
            localActorID: "actor:me",
            localDisplayName: "Me",
            liveActors: []
        )
        #expect(built.count == 1)
        #expect(built[0].actorName == "Agent")
        #expect(built[0].title == "Agent's layer")
    }

    @Test("Markdown helper parses bold cleanly and safely handles malformed unclosed asterisks")
    func markdownParsingHandlesBoldAndMalformedInput() {
        let parsed = CoordinatorMarkdownText.attributed(from: "1. **Text not streaming in real-time**")
        let plain = String(parsed.characters)
        #expect(!plain.contains("**"))
        #expect(plain.contains("Text not streaming in real-time"))

        var sawBoldRun = false
        for run in parsed.runs {
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                let text = String(parsed[run.range].characters)
                if text.contains("Text not streaming in real-time") {
                    sawBoldRun = true
                }
            }
        }
        #expect(sawBoldRun)

        // Malformed/unclosed streaming markdown must never throw or leak dangling `**`.
        let partial = CoordinatorMarkdownText.attributed(from: "1. **Streaming right now")
        let partialPlain = String(partial.characters)
        #expect(!partialPlain.contains("**"))
        #expect(partialPlain.contains("Streaming right now"))

        let tokens = CoordinatorMarkdownText.streamingTokens(from: "Hello **world** now")
        #expect(tokens.map(\.text) == ["Hello", "world", "now"])
        #expect(tokens[1].isBold == true)
        #expect(tokens[0].isBold == false)
    }

    @MainActor
    @Test("Camera privacy deep-link uses x-apple.systempreferences Privacy_Camera")
    func cameraPrivacyDeepLinkIsAvailable() {
        let pane = PopoverView.permissionPrompt(for: "Camera is off for xdive.")?.pane
        #expect(pane == "Privacy_Camera")
        // The whole address: macOS 15 finds no `query` in it, macOS 27 does.
        #expect(PermissionsModel.link(to: "Privacy_Camera")?.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }
}
