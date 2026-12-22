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

        let signalScript = CoordinatorDeskWindowController.scriptForSetVoiceSignal(
            level: 0.64,
            bands: [0.2, 0.5, 0.8, 0.6]
        )
        #expect(signalScript?.contains("window.xdiveDeskBridge?.setVoiceSignal?.(") == true)
        #expect(signalScript?.contains("\"level\":0.64") == true)

        let ctxScript = CoordinatorDeskWindowController.scriptForSetContextSummary(
            mountsCount: 4,
            mcpConnected: 2
        )
        #expect(ctxScript?.contains("window.xdiveDeskBridge?.setContextSummary?.(") == true)
        #expect(ctxScript?.contains("\"mounts_count\":4") == true)
        #expect(ctxScript?.contains("\"mcp_connected\":2") == true)
    }

    @Test func routesAtMentionInDeskSendDirectlyToExternalHarness() {
        let state = onboardingState()
        state.actors = makeActors()
        var sentMessages: [(String, [String])] = []

        let controller = CoordinatorDeskWindowController(
            state: state,
            onOpenSurfaceViewer: { _ in }
        )
        controller.onDeskSendOverride = { text, targets in
            sentMessages.append((text, targets))
        }

        // Typed @Beta without explicit target chips resolves directly to worker-beta
        controller.handleScriptMessage(body: [
            "type": "desk:send",
            "payload": ["text": "@Beta check the UI bundle"],
        ])
        #expect(sentMessages.count == 1)
        #expect(sentMessages[0].1 == ["worker-beta"])

        // Email address containing @alpha does NOT falsely match actor Alpha
        #expect(CoordinatorDeskWindowController.resolveMentionedActorIDs(
            in: "email test@alpha.com",
            actors: makeActors()
        ).isEmpty)
    }

    @Test func handsFreeEndpointTrackerAutoSendsAfterPauseAndNeverDoubleFires() {
        var tracker = HandsFreeEndpointTracker(
            speechThreshold: 0.055,
            silenceThreshold: 0.025,
            minSpeechDuration: 0.12,
            pauseBudget: 1.0
        )

        // Room silence never triggers endpointing
        #expect(tracker.sample(level: 0.01, now: 10.0) == false)
        #expect(tracker.sample(level: 0.015, now: 12.0) == false)
        #expect(tracker.hasPendingSpeech == false)

        // Speech onset arms after minSpeechDuration (0.12 s)
        #expect(tracker.sample(level: 0.42, now: 20.0) == false)
        #expect(tracker.sample(level: 0.55, now: 20.15) == false)
        #expect(tracker.hasPendingSpeech == true)

        // Short mid-sentence breath (0.4 s) does NOT endpoint yet
        #expect(tracker.sample(level: 0.005, now: 20.20) == false)
        #expect(tracker.sample(level: 0.005, now: 20.60) == false)

        // Sustained pause >= pauseBudget (1.0 s) triggers automatic send ONCE
        #expect(tracker.sample(level: 0.004, now: 21.25) == true)
        #expect(tracker.hasPendingSpeech == false)
        #expect(tracker.sample(level: 0.004, now: 23.00) == false)

        // When daemon already endpointed via input.audio.ended, client tracker disarms cleanly
        #expect(tracker.sample(level: 0.48, now: 30.0) == false)
        #expect(tracker.sample(level: 0.51, now: 30.2) == false)
        #expect(tracker.hasPendingSpeech == true)
        tracker.noteDaemonEndpointed()
        #expect(tracker.hasPendingSpeech == false)
        #expect(tracker.sample(level: 0.0, now: 30.3) == false)
        #expect(tracker.sample(level: 0.0, now: 32.5) == false)
    }

    @Test func deskHandsFreeVoiceStartsLiveStopsCleanlyAndAutoEndpointsOnPause() throws {
        final class TestMic: MicrophoneStreaming {
            var onChunk: ((Data) -> Void)?
            var onLevel: ((Double) -> Void)?
            var onBands: (([Double]) -> Void)?
            var deviceID: UInt32?
            private(set) var starts = 0
            private(set) var stops = 0
            func start() throws { starts += 1 }
            func stop() { stops += 1 }
        }

        let suite = "ai.xdive.desk-handsfree-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let mic = TestMic()
        let state = AppState(store: store, mic: mic)
        var now: TimeInterval = 50.0
        state.audioClock = { now }
        state.startAudioWatch = { _ in {} }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.voiceLocal = true
        state.speechModel = "parakeet:v3"
        state.session = ClientSession(config: SessionConfig())
        state.status = .connected

        var autoEndpoints = 0
        state.onHandsFreeAutoEndpoint = { autoEndpoints += 1 }

        let controller = CoordinatorDeskWindowController(
            state: state,
            onOpenSurfaceViewer: { _ in }
        )

        // 1. Clicking Talk/Mic in Coordinator Desk starts local cascaded Live hands-free voice
        controller.handleScriptMessage(body: [
            "type": "desk:mic",
            "payload": ["active": true],
        ])
        #expect(state.live == true)
        #expect(mic.starts == 1)

        // 2. Speaking and then pausing past pauseBudget auto-endpoints WITHOUT closing the mic
        mic.onLevel?(0.45)
        now += 0.20
        mic.onLevel?(0.52)
        now += 0.10
        mic.onLevel?(0.005)
        now += 1.20
        mic.onLevel?(0.004)
        #expect(autoEndpoints == 1, "hands-free live mode must auto-endpoint after pause without manual send")
        #expect(state.live == true, "microphone must stay open in hands-free mode after auto-endpoint")

        // 3. Clicking Stop in Coordinator Desk cleanly stops Live mode (previously ignored by stopListening guard)
        controller.handleScriptMessage(body: [
            "type": "desk:mic",
            "payload": ["active": false],
        ])
        #expect(state.live == false)
        #expect(state.listening == false)
        #expect(mic.stops == 1)
    }

    @Test func recordCoordinatorMessageDeduplicatesByIDAndReplacesPartialVoice() {
        let state = onboardingState()
        state.daemonCoordinatorName = "Coordinator"
        state.recordCoordinatorMessage(id: "turn-u1", role: "user", text: "Check", partial: true, modality: "voice")
        state.recordCoordinatorMessage(id: "turn-u2", role: "user", text: "Check the build", partial: false, modality: "voice")
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].text == "Check the build")

        state.recordCoordinatorMessage(id: "turn-a1", role: "assistant", text: "Running tests.", partial: false, modality: "voice")
        state.recordCoordinatorMessage(id: "turn-a1", role: "assistant", text: "Running tests. All green.", partial: false, modality: "voice")
        #expect(state.coordinatorMessages.count == 2)
        #expect(state.coordinatorMessages[1].text == "Running tests. All green.")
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
