import Foundation
import XdiveClient
import XdiveCore
import Testing
@testable import XdiveApp

/// Decoupled voice transport: local STT (`speechModel` or `voiceLocal`) runs Live
/// hands-free in local `Cascaded Duplex` mode without sending voice audio to the cloud
/// or requiring cloud Live disclosure, while cloud Live still gates on disclosure.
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

    private func makeState(model: String = "", voiceLocal: Bool = false, brain: Bool? = nil) throws -> (AppState, FakeLiveMic, UserDefaults, String) {
        let suite = "ai.xdive.live-transport-tests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let mic = FakeLiveMic()
        let state = AppState(store: store, mic: mic)
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.startAudioWatch = { _ in {} }
        state.recordReadiness = { _ in }
        state.speechModel = model
        state.voiceLocal = voiceLocal
        state.brainReportsVoiceLocal = brain
        state.session = ClientSession(config: SessionConfig())
        state.status = .connected
        return (state, mic, store, suite)
    }

    @Test func aSpeechModelRunsLocalCascadedDuplexWithoutCloudDisclosure() throws {
        for brain in [nil, false, true] as [Bool?] {
            let (state, mic, store, suite) = try makeState(model: "whisper:small", brain: brain)
            defer { store.removePersistentDomain(forName: suite) }
            state.consent = Disclosure.Consent(accepted: [])
            state.setLive(true)
            #expect(state.live == true)
            #expect(state.liveDetail == "Cascaded Duplex")
            #expect(!state.needsDisclosure)
            #expect(state.overlay.model.state == .listening)
            #expect(mic.starts == 1)
            state.setLive(false)
            #expect(!state.live && mic.stops == 1)
        }
    }

    @Test func localVoiceSwitchRunsLocalCascadedDuplexWithoutError() throws {
        let (state, mic, store, suite) = try makeState(voiceLocal: true, brain: true)
        defer { store.removePersistentDomain(forName: suite) }
        state.consent = Disclosure.Consent(accepted: [])
        state.setLive(true)
        #expect(state.live == true)
        #expect(state.liveDetail == "Cascaded Duplex")
        #expect(!state.needsDisclosure && !state.answerIsProblem)
        #expect(mic.starts == 1)
        state.setLive(false)
    }

    @Test func bothLocalModelAndSwitchRunLocalCascadedDuplex() throws {
        let (state, mic, store, suite) = try makeState(model: "parakeet:v3", voiceLocal: true)
        defer { store.removePersistentDomain(forName: suite) }
        state.setLive(true)
        #expect(state.live == true)
        #expect(state.liveDetail == "Cascaded Duplex")
        #expect(state.overlay.model.state == .listening)
        #expect(mic.starts == 1)
        state.setLive(false)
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
        #expect(localMic.starts == 1)
        localState.setLive(false)

        // Cloud Live (local STT off) without consent -> still gated behind disclosure before opening mic.
        let (cloudState, cloudMic, cloudStore, cloudSuite) = try makeState(model: "", voiceLocal: false, brain: false)
        defer { cloudStore.removePersistentDomain(forName: cloudSuite) }
        cloudState.consent = Disclosure.Consent(accepted: [])
        cloudState.setLive(true)
        #expect(cloudState.live == false)
        #expect(cloudState.wantsLive == true)
        #expect(cloudState.needsDisclosure == true)
        #expect(cloudMic.starts == 0)
    }

    @Test func onboardingSaysASpeechModelKeepsLiveOff() {
        let state = onboardingState()
        #expect(!OnboardingView(state: state, flow: .walked(to: .voice)).speechNote.contains("Live"))
        state.speechModel = "whisper:small"
        #expect(OnboardingView(state: state, flow: .walked(to: .voice)).speechNote.contains("Live mode stays off"))
    }
}
