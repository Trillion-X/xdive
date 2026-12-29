import Foundation
@testable import XdiveClient
@testable import XdiveCore
import Testing
@testable import XdiveApp

private struct MicFailure: Error {}

private final class FakeMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    var startError: Error?
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var restarts = 0

    func start() throws {
        starts += 1
        if let startError { throw startError }
    }

    func stop() { stops += 1 }

    func restartAsync(_ completion: @escaping @Sendable (Error?) -> Void) { restarts += 1 }

    /// Set to open slowly, like voice processing on a real Mac: the test calls `finishOpening`.
    var opensSlowly = false
    private var finish: ((Error?) -> Void)?

    func startAsync(_ completion: @escaping @Sendable (Error?) -> Void) {
        do { try start() } catch { return completion(error) }
        if opensSlowly { finish = completion } else { completion(nil) }
    }

    func finishOpening() { finish?(nil) }

    func emit(_ data: Data = Data([0, 0])) { onChunk?(data) }
}

@MainActor
private func watchState(_ mic: FakeMic) -> AppState {
    KeychainStore.service = "ai.xdive.listening-watch-tests"
    let suite = "ai.xdive.app.listening-watch-tests"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store, mic: mic)
    s.keyIsSaved = { _ in false }
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients))
    s.startAudioWatch = { _ in { } }  // no timer in tests: tests call the check directly
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    s.recordReadiness = { _ in }
    s.session = ClientSession(config: SessionConfig())
    s.status = .connected
    return s
}

// MARK: - Pure watchdog

@Test func watchWarnsOnceAfterNoAudioAndRecoversWhenAudioReturns() {
    var watch = MicrophoneAudioWatch(timeout: 2)
    watch.start(now: 10)
    let beforeTimeout = watch.check(now: 11.9)
    #expect(!beforeTimeout)
    let first = watch.check(now: 12)
    #expect(first)
    let repeatTick = watch.check(now: 15)
    #expect(!repeatTick, "one warning per stall, not one per tick")
    let recovered = watch.pcm(now: 16)
    #expect(recovered, "audio ends the warned stall")
    let again = watch.pcm(now: 16.1)
    #expect(!again, "normal audio after recovery is not another recovery")
    let early = watch.check(now: 17.9)
    #expect(!early)
    let nextStall = watch.check(now: 18.1)
    #expect(nextStall, "a new stall warns again once")
}

@Test func watchIgnoresAudioAfterStopAndTracksQuietPCMAsAudio() {
    var watch = MicrophoneAudioWatch(timeout: 2)
    watch.start(now: 0)
    let quiet = watch.pcm(now: 1)
    #expect(!quiet, "silent PCM still counts: it is a callback")
    let quietTick = watch.check(now: 2.9)
    #expect(!quietTick)
    let stalled = watch.check(now: 3.0)
    #expect(stalled)
    watch.stop()
    let stopped = watch.check(now: 10)
    #expect(!stopped)
    let late = watch.pcm(now: 10.1)
    #expect(!late, "late PCM after stop is ignored")
    watch.start(now: 20)
    let freshTick = watch.check(now: 21.9)
    #expect(!freshTick)
    let stalledAgain = watch.check(now: 22)
    #expect(stalledAgain)
}

// MARK: - Push to talk

@MainActor @Test func pushToTalkWarnsWhenNoPCMArrivesAndClearsOnRecovery() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }

    state.startListening()
    #expect(state.listening && mic.starts == 1)
    #expect(state.overlay.model.state == .listening)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    // Still stalled: no repeated warning.
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    // Silent PCM still counts and clears the warning back to Listening.
    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening)
    now += 1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .listening)

    state.stopListening()
    #expect(!state.listening && mic.stops == 1)
    #expect(state.overlay.model.state == .thinking)
}

@MainActor @Test func shortPressStopsWithoutWarningAndLateCallbackIsIgnored() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 10
    state.audioClock = { now }

    state.startListening()
    let oldChunk = mic.onChunk
    now += 1
    state.stopListening()
    #expect(state.overlay.model.state == .thinking)

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .thinking, "a stopped short press never warns")

    state.startListening()
    now += 0.5
    oldChunk?(Data([0, 0]))  // late callback from the earlier capture run
    now += 1.6  // 2.1 s since the new run started, with no new-run PCM
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    state.stopListening()
}

@MainActor @Test func failedMicStartDoesNotLeaveTheWatchRunning() {
    let mic = FakeMic()
    mic.startError = MicFailure()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }

    state.startListening()
    #expect(!state.listening)
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == "Microphone unavailable")

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == "Microphone unavailable")
}

// MARK: - Live

@MainActor @Test func aSilentMicrophoneIsReopenedOncePerStall() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 1, "one reopen per stall, not one per check")
    #expect(state.live, "Live stays on while the microphone reopens")

    mic.emit()
    now += 2.1
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 2, "a new stall reopens it again")
    state.endLive(notify: false)
}

@MainActor @Test func aMicrophoneThatOpensSlowlyIsNotCutOff() {
    let mic = FakeMic()
    mic.opensSlowly = true
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)

    now += 2.6  // measured: voice processing takes 2.0 to 2.6 s on the built-in microphone
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 0 && state.live, "an opening microphone is not a dead one")
    #expect(state.overlay.model.state == .listening)

    mic.finishOpening()
    now += 1.9
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 0, "the watch counts from when it opened")
    now += 0.2
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 1, "open but silent is a stall")
    state.endLive(notify: false)
}

@MainActor @Test func aMicrophoneThatNeverOpensEndsLive() {
    let mic = FakeMic()
    mic.opensSlowly = true
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)
    now += AppState.micStopAfter
    state.checkMicrophoneAudio()
    #expect(!state.live)
    #expect(state.overlay.model.labelText == AppState.liveMicStopped)
}

@MainActor @Test func aMutedMicrophoneThatStillDeliversAudioIsNotAStall() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)
    state.isMicMuted = true
    now += 1.9
    mic.emit()
    now += 1
    state.checkMicrophoneAudio()
    #expect(mic.restarts == 0)
    state.isMicMuted = false
    state.endLive(notify: false)
}

@MainActor @Test func liveWarnsRecoversAndWarnsAgainOnANewStall() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }

    state.setLive(true)
    #expect(state.live && mic.starts == 1)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening)

    // The stream stalls again after recovering: warn once more.
    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error)

    state.endLive(notify: false)
    #expect(!state.live && mic.stops == 1)
    #expect(state.overlay.model.state == .idle)
    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .idle, "ended Live never warns")
}

@MainActor @Test func modeChangeThatEndsLiveStopsTheWatch() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }
    state.autoStartBrain = true
    state.brainURL = "ws://127.0.0.1:8765/v1/session"
    state.ensureBrain = { _, done in done(.failed("The brain could not start.")) }

    state.setLive(true)
    #expect(state.live && mic.starts == 1)

    state.mode = .guide  // closes the session and reconnects; the brain fails
    #expect(!state.live && mic.stops == 1)

    now += 5
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText != AppState.noAudioWarning)
}

// MARK: - A stall that goes on (review round 2)

/// The overlay's own 4 s error reset, run through its real code path.
@MainActor
private func runOverlayErrorReset(_ state: AppState) {
    state.overlay.model.advance(pointer: .zero, now: BuddyModel.now + 5)
}

@MainActor @Test func liveStaysWarnedThroughTheOverlayResetAndThenStops() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 100
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    runOverlayErrorReset(state)
    #expect(state.overlay.model.state == .idle)  // the reset ran
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .error, "the warning stays while the stall goes on")
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    #expect(state.live && mic.stops == 0)

    now = 100 + AppState.micStopAfter - 0.1
    state.checkMicrophoneAudio()
    #expect(state.live, "not stopped before micStopAfter")

    now = 100 + AppState.micStopAfter
    state.checkMicrophoneAudio()
    #expect(!state.live && mic.stops == 1, "Live ends")
    #expect(state.overlay.model.state == .error)
    #expect(state.overlay.model.labelText == AppState.liveMicStopped)

    now += 30
    state.checkMicrophoneAudio()  // stopped: nothing more
    #expect(mic.stops == 1)
}

@MainActor @Test func pushToTalkStaysWarnedThroughTheOverlayResetAndThenStops() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 10
    state.audioClock = { now }
    state.startListening()

    now += 2.1
    state.checkMicrophoneAudio()
    runOverlayErrorReset(state)
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)

    now = 10 + AppState.micStopAfter
    state.checkMicrophoneAudio()
    #expect(!state.listening && mic.stops == 1, "push to talk stops listening")
    #expect(state.overlay.model.labelText == AppState.talkMicStopped)
}

@MainActor @Test func soundAfterTheOverlayResetShowsListeningAgain() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 50
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    runOverlayErrorReset(state)
    #expect(state.overlay.model.state == .idle)

    mic.emit(Data(repeating: 0, count: 1920))
    #expect(state.overlay.model.state == .listening, "the mic is hearing again")
    now = 50 + AppState.micStopAfter + 1
    state.checkMicrophoneAudio()
    #expect(state.live, "sound came back: no stop")
    state.endLive(notify: false)
}

@MainActor @Test func theFirstWarningNeverAnswersAPendingConfirmation() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }
    state.setLive(true)
    var answers: [(String, Bool?)] = []
    state.overlay.model.onConfirm = { answers.append(($0, $1)) }

    // The question is already up when the stall is first noticed.
    state.overlay.model.requestConfirm(id: "c1", summary: "Send the email", countdown: 30)
    now += 2.1
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    #expect(answers.isEmpty, "the warning did not answer it")

    // Once the user answers (here: no) and the pill is free, the warning shows.
    state.overlay.model.answerConfirm(false)
    #expect(state.overlay.model.confirm == nil)
    state.overlay.model.set(state: .idle)
    now += 0.25
    state.checkMicrophoneAudio()
    #expect(state.overlay.model.labelText == AppState.noAudioWarning)
    state.endLive(notify: false)
}

@MainActor @Test func aPendingConfirmationIsNeverOverriddenByTheMicState() {
    let mic = FakeMic()
    let state = watchState(mic)
    var now: TimeInterval = 0
    state.audioClock = { now }
    state.setLive(true)

    now += 2.1
    state.checkMicrophoneAudio()
    state.overlay.model.requestConfirm(id: "c1", summary: "Send the email", countdown: 30)
    #expect(state.overlay.model.state == .waiting)

    now += 0.25
    state.checkMicrophoneAudio()  // the warning does not cover the question
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    mic.emit(Data(repeating: 0, count: 1920))  // nor does the recovery
    #expect(state.overlay.model.state == .waiting && state.overlay.model.confirm != nil)
    state.endLive(notify: false)
}

@MainActor @Test func micLevelsFeedOverlayInPushToTalkAndLiveAndResetOnStop() {
    let mic = FakeMic()
    let state = watchState(mic)

    // Push-to-talk forwards real-time mic levels and resets cleanly when stopped.
    state.startListening()
    #expect(state.listening)
    mic.onLevel?(0.78)
    for step in 1...15 {
        state.overlay.model.advance(pointer: .zero, now: 200.0 + Double(step) / 60.0)
    }
    #expect(state.overlay.model.micLevel > 0.55)
    state.stopListening()
    for step in 16...70 {
        state.overlay.model.advance(pointer: .zero, now: 200.0 + Double(step) / 60.0)
    }
    #expect(state.overlay.model.micLevel < 0.02, "push-to-talk stop must decay micLevel back to silence, got \(state.overlay.model.micLevel)")

    // Live mode forwards real-time mic levels continuously and resets cleanly when ended.
    state.setLive(true)
    #expect(state.live)
    mic.onLevel?(0.84)
    for step in 71...88 {
        state.overlay.model.advance(pointer: .zero, now: 200.0 + Double(step) / 60.0)
    }
    #expect(state.overlay.model.micLevel > 0.60)
    state.endLive(notify: false)
    for step in 89...145 {
        state.overlay.model.advance(pointer: .zero, now: 200.0 + Double(step) / 60.0)
    }
    #expect(state.overlay.model.micLevel < 0.02, "endLive must decay micLevel back to silence, got \(state.overlay.model.micLevel)")
}

// MARK: - Dictation without a brain

/// Words dictated while the brain is not connected reach the next one whole, as dictation, and words from an earlier
/// dictation are never sent in their place.
@MainActor
@Test func dictationSpokenBeforeTheBrainConnectsIsDeliveredOnce() throws {
    let mic = FakeMic()
    let state = watchState(mic)
    state.autoStartBrain = true
    state.ensureBrain = { _, _ in }  // still starting
    state.session = nil
    state.status = .off
    state.dictationDraftText = "yesterday's message"

    state.startTurnDictation()
    mic.emit(Data([1, 0, 2, 0]))
    state.finishTurnDictation(autoSend: true)
    #expect(state.dictationFinalEvent == nil)

    let brain = ClientSession(config: SessionConfig())
    var sent: [Envelope] = []
    brain.connection.sentTap = { sent.append($0) }
    state.session = brain
    state.wire(brain)
    brain.events.connected(SessionCreated(session: "s1"))

    let types = sent.map(\.type)
    let mode = try #require(types.firstIndex(of: "audio.mode.set"))
    let end = try #require(types.firstIndex(of: EventType.inputAudioEnd))
    #expect(mode < end && types.filter { $0 == EventType.inputAudioEnd }.count == 1)
    #expect(brain.connection.sentFrames == 1)
    guard case .object(let data)? = sent[end].data as JSONValue? else { Issue.record("no data"); return }
    #expect(data["mode"]?.string == "turn_dictate" && data["auto_send"]?.bool == true)
}

// MARK: - Live, and somebody else hears them from now on

/// Live is on, and the service says that this engine hears them live from now on. `change`: what an AI changed and they haven't answered.
@MainActor private func liveMovesTo(_ engine: String, goesTo: String = "{}", change: String = "null") throws -> AppState {
    let state = watchState(FakeMic()), before = state.session
    state.ensureBrain = { _, _ in }
    state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 1, live: "here")))
    state.consent = Disclosure.Consent(accepted: Set(state.recipients).union(["Google"]))
    state.setLive(true)
    state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 2, live: engine, goesTo: goesTo, changedByOther: change)))
    #expect(state.session !== before, "nothing goes on to the one who heard them before")
    return state
}

private func byEmma(_ part: String, _ place: String) -> String { #"{"by":"Emma","parts":["\#(part)"],"places":{"\#(part)":"\#(place)"},"text":"Emma changed it."}"# }

@MainActor @Test func liveGoesOnAfterAnotherEngineWasPicked() throws {
    #expect(try liveMovesTo("other-local").live, "they picked it themselves")
    #expect(try liveMovesTo("other-local", change: byEmma("speaks", "OpenAI")).live, "a question about something else doesn't close it")
    #expect(try liveMovesTo("other-local", change: byEmma("live", "on this Mac")).live, "what they say stays on this Mac")
}

@MainActor @Test func whenAnAIMovesLiveToACompanyItWaitsForTheirAnswerAndGoesOnThen() throws {
    let google = #"{"voice": "Google"}"#
    for (seconds, goesOn) in [(20.0, true), (600.0, false)] {
        let state = try liveMovesTo("gemini", goesTo: google, change: byEmma("live", "Google"))
        #expect(!state.live && state.disclosureAccepted, "an AI picked who hears them, and they haven't said yes to that yet")
        let now = state.audioClock()
        state.audioClock = { now + seconds }
        state.voiceStack.apply(try VoiceStackTests.snapshot(VoiceStackTests.answer(generation: 3, live: "gemini", goesTo: google)))
        #expect(state.live == goesOn, "after \(seconds) s")
    }
}
