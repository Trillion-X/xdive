import Foundation
@testable import XdiveClient
import XdiveCore
import Testing
@testable import XdiveApp

/// Live runs on this Mac when the service says so, and nothing is heard before the yes.
@MainActor
@Suite struct LiveRefusedTests {
    @Test func pairedCaptureWaitsForApprovalAndActualConnectionAndHonorsStop() throws {
        let (state, mic, store, suite) = try makeState(brain: true)
        defer { store.removePersistentDomain(forName: suite) }
        state.consent = Disclosure.Consent(accepted: [])
        var cfg = SessionConfig()
        let token = UUID().uuidString
        cfg.ownerToken = token
        cfg.captureEnabled = false
        cfg.inputTap = false
        cfg.mode = .dryRun
        let s = ClientSession(config: cfg)
        defer { s.close() }
        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }
        s.opened()
        let nonce = try #require(sent.first?.data["owner_nonce"]?.string)
        let proof = BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)
        s.handle(Envelope(type: EventType.sessionCreated, ts: 0,
                          data: ["session": "test", "brain": "freefall/0.2", "provider": "fake:demo", "owner_proof": .string(proof)]))
        state.session = s
        state.wire(s)
        let model = state.overlay.model
        var time: Double = 1
        model.clock = { time }
        model.injectedReason = { nil }
        func ask(_ id: String, dictate: Bool = false) {
            s.handle(Envelope(type: "live.request", ts: 0,
                              data: ["request_id": .string(id), "who": "Ada", "targeted": false, "dictate": .bool(dictate)]))
        }
        func confirm(_ id: String) {
            time += 1
            model.answerConfirm(true, source: .click, to: id)
        }
        s.applyMicPaused(true)
        ask("muted")
        #expect(s.micPaused && model.confirm == nil && mic.starts == 0)
        s.applyMicPaused(false)
        ask("no")
        #expect(model.confirm?.id == "no")
        model.answerConfirm(false, to: "no")
        #expect(!sent.contains { $0.type == EventType.liveStart })
        ask("live")
        model.injectedReason = { "injected" }
        confirm("live")
        #expect(model.confirm?.id == "live" && mic.starts == 0)
        model.injectedReason = { nil }
        confirm("live")
        let start = try #require(sent.last { $0.type == EventType.liveStart })
        #expect(start.data["request_id"]?.string == "live" && start.data["speak"] == nil)
        #expect(!state.live && mic.starts == 0)
        s.handle(Envelope(type: EventType.liveState, ts: 0, data: ["on": true, "request_id": "live", "stream_generation": 1]))
        #expect(state.live && mic.starts == 1)
        state.setLive(false)
        #expect(!state.live && mic.stops == 1)
        ask("draft", dictate: true)
        confirm("draft")
        #expect(mic.starts == 1)
        s.handle(Envelope(type: "dictation.state", ts: 0, data: ["request_id": "draft", "approved": true]))
        #expect(state.voiceCaptureMode == .turnDictate && mic.starts == 2)
        s.userStop()
        #expect(!state.listening && state.voiceCaptureMode == .idle && s.stopped)
        ask("later")
        #expect(model.confirm == nil && mic.starts == 2)
    }

    final class FakeLiveMic: MicrophoneStreaming {
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var onBands: (([Double]) -> Void)?
        var deviceID: UInt32?
        private(set) var starts = 0
        private(set) var stops = 0
        func start() throws { starts += 1 }
        func stop() { stops += 1 }
    }

    private func makeState(brain: Bool?) throws -> (AppState, FakeLiveMic, UserDefaults, String) {
        let suite = "ai.xdive.live-transport-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let mic = FakeLiveMic()
        let state = AppState(store: store, mic: mic)
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.startAudioWatch = { _ in {} }
        state.recordReadiness = { _ in }
        state.brainReportsVoiceLocal = brain
        state.session = ClientSession(config: SessionConfig())
        state.status = .connected
        return (state, mic, store, suite)
    }

    /// Also when everything stays on this Mac. Nobody is heard before they said yes, whichever way they begin.
    @Test func noMicrophoneOpensBeforeTheYes() throws {
        for begin in [{ $0.setLive(true) }, { $0.startTurnDictation() }] as [(AppState) -> Void] {
            let (state, mic, store, suite) = try makeState(brain: true)
            defer { store.removePersistentDomain(forName: suite) }
            var asked = 0
            state.showDisclosure = { asked += 1 }
            state.consent = Disclosure.Consent()
            begin(state)
            #expect(mic.starts == 0 && asked == 1 && !state.live && !state.listening && state.needsDisclosure)
        }
    }

    @Test func brainReportedLocalVoiceRunsCascadedDuplexWhileCloudLiveRequiresConsent() throws {
        // Brain reports local voice -> stays local cascaded duplex without cloud disclosure.
        let (localState, localMic, localStore, localSuite) = try makeState(brain: true)
        defer { localStore.removePersistentDomain(forName: localSuite) }
        localState.consent = Disclosure.Consent(accepted: [])
        localState.setLive(true)
        #expect(localState.live == true)
        #expect(localState.liveDetail == "Cascaded Duplex")
        #expect(!localState.needsDisclosure)
        #expect(localState.overlay.model.state == .listening && !localState.answerIsProblem)
        #expect(localMic.starts == 1)
        localState.setLive(false)
        #expect(!localState.live && localMic.stops == 1)

        // A company's live voice without consent -> still gated behind disclosure before opening mic.
        let (cloudState, cloudMic, cloudStore, cloudSuite) = try makeState(brain: false)
        defer { cloudStore.removePersistentDomain(forName: cloudSuite) }
        cloudState.brainGoesTo = ["voice": "Google"]
        cloudState.consent = Disclosure.Consent(accepted: [])
        cloudState.setLive(true)
        #expect(cloudState.live == false)
        #expect(cloudState.wantsLive == true)
        #expect(cloudState.needsDisclosure == true)
        #expect(cloudMic.starts == 0)
    }
}
