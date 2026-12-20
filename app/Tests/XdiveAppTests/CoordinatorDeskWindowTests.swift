import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@MainActor
struct CoordinatorDeskWindowTests {
    private func makeActors() -> [ActorSeen] {
        [
            ActorSeen(
                id: "worker-alpha",
                name: "Alpha",
                voice: nil,
                working_on: "Compiling Rust daemon",
                speaking: false,
                provider: "claude",
                on_call: true
            ),
            ActorSeen(
                id: "worker-beta",
                name: "Beta",
                voice: nil,
                working_on: "Auditing UI bundle",
                speaking: true,
                provider: "codex",
                on_call: true
            ),
        ]
    }

    @Test func resolvesDefaultDeskURLToPort8765Desk() {
        let emptyHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-desk-url-\(UUID().uuidString)", isDirectory: true)
        let url = CoordinatorDeskWindowController.resolveDeskURL(home: emptyHome, environment: [:])
        #expect(url.absoluteString == "http://127.0.0.1:8765/desk")
    }

    @Test func resolvesCustomDaemonEnvURLToDeskPath() {
        let emptyHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-desk-env-\(UUID().uuidString)", isDirectory: true)
        let url = CoordinatorDeskWindowController.resolveDeskURL(
            home: emptyHome,
            environment: ["XDIVE_SCREEN_LAYER_URL": "http://127.0.0.1:9123/"]
        )
        #expect(url.absoluteString == "http://127.0.0.1:9123/desk")
    }

    @Test func routesDeskSendWorkerFocusDecisionJumpMicAndSourceOpen() {
        let state = onboardingState()
        state.actors = makeActors()

        var openedActors: [[ActorSeen]] = []
        var openedURLs: [URL] = []
        var sentMessages: [(String, [String])] = []
        var micStates: [Bool] = []

        let controller = CoordinatorDeskWindowController(
            state: state,
            onOpenSurfaceViewer: { openedActors.append($0) },
            onOpenSourceURL: { openedURLs.append($0) }
        )
        controller.onDeskSendOverride = { text, targets in
            sentMessages.append((text, targets))
        }
        controller.onDeskMicOverride = { active in
            micStates.append(active)
        }

        // 1. desk:send with targeted worker
        controller.handleScriptMessage(body: [
            "type": "desk:send",
            "payload": [
                "text": "Run cargo test now",
                "target_actor_ids": ["worker-alpha"],
            ],
        ])
        #expect(sentMessages.count == 1)
        #expect(sentMessages[0].0 == "Run cargo test now")
        #expect(sentMessages[0].1 == ["worker-alpha"])

        // 2. worker:focus opens exact worker surface
        controller.handleScriptMessage(body: [
            "type": "worker:focus",
            "payload": ["actor_id": "worker-beta", "open_surface": true],
        ])
        #expect(openedActors.count == 1)
        #expect(openedActors[0].map(\.id) == ["worker-beta"])

        // 3. decision:respond with jump_to_worker opens worker surface
        controller.handleScriptMessage(body: [
            "type": "decision:respond",
            "payload": [
                "decision_id": "dec-1",
                "choice_id": "jump",
                "choice_kind": "jump_to_worker",
                "worker_id": "worker-alpha",
            ],
        ])
        #expect(openedActors.count == 2)
        #expect(openedActors[1].map(\.id) == ["worker-alpha"])

        // 4. desk:mic activates and deactivates native mic
        controller.handleScriptMessage(body: [
            "type": "desk:mic",
            "payload": ["active": true],
        ])
        controller.handleScriptMessage(body: [
            "type": "desk:mic",
            "payload": ["active": false],
        ])
        #expect(micStates == [true, false])

        // 5. source:open allows https URLs and blocks unsafe schemes
        controller.handleScriptMessage(body: [
            "type": "source:open",
            "payload": ["url": "https://example.com/report"],
        ])
        controller.handleScriptMessage(body: [
            "type": "source:open",
            "payload": ["url": "javascript:alert(1)"],
        ])
        #expect(openedURLs.map(\.absoluteString) == ["https://example.com/report"])
    }

    @Test func encodesDeskBridgePayloadsCleanly() {
        let actorsScript = CoordinatorDeskWindowController.scriptForSetActors(makeActors())
        #expect(actorsScript?.contains("window.xdiveDeskBridge?.setActors(") == true)
        #expect(actorsScript?.contains("worker-alpha") == true)

        let voiceScript = CoordinatorDeskWindowController.scriptForSetVoiceState(
            listening: true,
            live: false,
            label: "Listening"
        )
        #expect(voiceScript?.contains("\"listening\":true") == true)

        let themeScript = CoordinatorDeskWindowController.scriptForSetTheme(isDark: true)
        #expect(themeScript == "window.xdiveDeskBridge?.setTheme(\"dark\");")
    }

    @Test func usesCompactDrawerSizeAndAnchorsBelowMenuBar() {
        #expect(CoordinatorDeskWindowController.compactSize == NSSize(width: 380, height: 420))
        #expect(CoordinatorDeskWindowController.expandedSize == NSSize(width: 480, height: 600))

        let visible = NSRect(x: 0, y: 40, width: 1440, height: 835)
        let compact = CoordinatorDeskWindowController.anchoredFrame(
            size: CoordinatorDeskWindowController.compactSize,
            visibleFrame: visible
        )
        #expect(compact.width == 380)
        #expect(compact.height == 420)
        #expect(compact.midX == visible.midX)
        #expect(compact.maxY == visible.maxY - CoordinatorDeskWindowController.menuBarAnchorGap)

        let state = onboardingState()
        let controller = CoordinatorDeskWindowController(
            state: state,
            onOpenSurfaceViewer: { _ in }
        )
        #expect(controller.isExpanded == false)
        controller.toggleExpanded()
        #expect(controller.isExpanded == true)
        controller.toggleExpanded()
        #expect(controller.isExpanded == false)
    }
}
