import AppKit
import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Someone who switched listening off is not heard again until they switch it on: not after xdive reopens or
/// reconnects, the Mac wakes, or the menu bar window opens.
@MainActor @Suite struct ListeningStaysOffTests {
    private final class CountingMic: MicrophoneStreaming {
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var deviceID: UInt32?
        private(set) var starts = 0
        func start() throws { starts += 1 }
        func stop() {}
    }

    /// xdive opened with these saved settings, in the shipped talk mode that always listens.
    private func open(_ store: UserDefaults) -> (AppState, CountingMic) {
        _ = NSApplication.shared
        let mic = CountingMic()
        let state = AppState(store: store, mic: mic)
        state.keyIsSaved = { _ in true }
        state.consent = Disclosure.Consent(accepted: Set(state.recipients))
        state.startAudioWatch = { _ in {} }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.talkModes = [
            TalkMode(id: "always-listening", name: "Always listening", starts: [.connected, .keyDown, .woke],
                     stops: [.keyDown], end_on_silence_ms: 800, keeps_listening: true, default: true),
            TalkMode(id: "press-once", name: "Press once to talk", starts: [.keyDown], stops: [.keyDown]),
        ]
        connect(state)
        return (state, mic)
    }

    /// The service answers, and says the microphone is open as it does for every new session.
    private func connect(_ state: AppState) {
        let s = ClientSession(config: SessionConfig())
        state.session = s
        state.wire(s)
        s.events.connected(SessionCreated(session: UUID().uuidString))
        s.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
    }

    private func with(_ name: String, _ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "ai.xdive.test.listening-stays-off.\(name)"
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        try body(store)
    }

    private func expectStaysOff(_ store: UserDefaults, _ how: Comment) {
        let (state, mic) = open(store)
        #expect(!state.listening && !state.live && mic.starts == 0, how)
        state.microphoneMayWorkAgain()
        state.ensureHandsFreeMicActive()
        connect(state)
        #expect(!state.listening && mic.starts == 0, how)
        state.startListening()
        #expect(state.listening && mic.starts == 1, "Switching it on works")
        #expect(open(store).0.listening, "and is kept too")
    }

    @Test func pausedFromTheMenuOrByVoice() {
        with("pause") { store in
            let (state, _) = open(store)
            #expect(state.listening, "The shipped talk mode listens when it opens")
            state.session?.setMicPaused(true)
            expectStaysOff(store, "Paused")
        }
    }

    @Test func mutedInTheWindow() {
        with("mute") { store in
            open(store).0.setMicMuted(true)
            expectStaysOff(store, "Muted")
        }
    }

    @Test func stoppedWithTheTalkShortcut() {
        with("key") { store in
            let (state, _) = open(store)
            state.talk(.keyDown)
            state.talk(.keyUp)
            expectStaysOff(store, "Stopped with the shortcut")
        }
    }

    @Test func stoppedFromTheCoordinatorDesk() {
        with("desk") { store in
            open(store).0.stopDeskVoice()
            expectStaysOff(store, "Stopped at the desk")
        }
    }

    @Test func liveTurnedOffInTheWindow() {
        with("live") { store in
            open(store).0.setLive(false)
            expectStaysOff(store, "Live turned off")
        }
    }

    @Test func stoppedInTheMiddleOfATalk() {
        for stops in [{ $0.setLive(false) }, { $0.stopDeskVoice() }] as [(AppState) -> Void] {
            with("talk") { store in
                let (state, _) = open(store)
                state.setLive(true)
                #expect(state.live)
                stops(state)
                expectStaysOff(store, "A talk stopped")
            }
        }
    }

    @Test func everyCompanionSettingIsSaved() throws {
        try with("companion") { store in
            var saved = CompanionSettings()
            saved.stop = Shortcut.defaultOpen
            saved.open = nil
            saved.microphoneUID = "mic"
            saved.memoryEnabled = false
            saved.talkMode = "hold"
            saved.agentVoices = ["Codex": "af_heart"]
            for field in Mirror(reflecting: saved).children where field.label != "talk" && field.label != "open" {
                #expect("\(field.value)" != "nil", "Give \(field.label ?? "") a value here, so this test sees it saved")
            }
            saved.save(to: store)
            #expect(CompanionSettings.load(from: store) == saved)
        }
    }

    /// The microphone stays open while paused, to hear "wake up". Talking nearby must not switch it on, or be kept.
    @Test func talkingWhilePausedDoesNotResume() {
        with("talking") { store in
            let (state, mic) = open(store)
            state.session?.setMicPaused(true)
            let kept = state.recovery.snapshot().count
            for i in 0..<20 { state.evaluateHandsFreeEndpoint(level: 0.8, at: 100 + Double(i) * 0.1) }
            for i in 0..<60 {
                state.evaluateHandsFreeEndpoint(level: 0, at: 102 + Double(i) * 0.1)
                state.evaluateHandsFreeEndpointTick(at: 102.05 + Double(i) * 0.1)
            }
            mic.onChunk?(Data(repeating: 1, count: 4800))
            #expect(state.session?.micPaused == true && state.listeningOff)
            #expect(state.recovery.snapshot().count == kept, "Nothing said while paused is kept for a reconnect")
        }
    }

    @Test func resumingAfterReopeningListensAgain() {
        with("resume") { store in
            let (before, _) = open(store)
            before.session?.setMicPaused(true)
            let (state, mic) = open(store)
            #expect(state.session?.micPaused == true, "The menu says Resume")
            state.session?.setMicPaused(false)
            #expect(state.listening && mic.starts == 1)
        }
    }

    @Test func dictatingOneMessageDoesNotSwitchListeningBackOn() {
        with("dictate") { store in
            let (state, _) = open(store)
            state.session?.setMicPaused(true)
            state.startTurnDictation()
            state.cancelTurnDictation()
            state.ensureHandsFreeMicActive()
            #expect(!state.listening)
            expectStaysOff(store, "Dictated once")
        }
    }
}
