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
        state.provider = "OpenAI"
        state.model = "gpt-6-luna"
        state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: true)))
        state.startAudioWatch = { _ in {} }
        state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
        state.recordReadiness = { _ in }
        state.talkModes = [
            TalkMode(id: "always-listening", name: "Always listening", starts: [.connected, .keyDown, .woke],
                     stops: [.keyDown], end_on_silence_ms: 800, keeps_listening: true, default: true),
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
            open(store).0.talk(.keyDown)
            expectStaysOff(store, "Stopped with the shortcut")
        }
    }

    @Test func stoppedFromTheCoordinatorDesk() {
        with("desk") { store in
            open(store).0.stopDeskVoice()
            expectStaysOff(store, "Stopped at the desk")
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
