import Foundation
import XdiveClient
import XdiveCore
import Testing
@testable import XdiveApp

/// Live runs on this Mac when the service says so, and nothing is heard before the yes.
@MainActor
@Suite struct LiveRefusedTests {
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
