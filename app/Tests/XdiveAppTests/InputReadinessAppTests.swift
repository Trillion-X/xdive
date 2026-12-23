import Foundation
import XdiveClient
import XdiveCore
import Testing
@testable import XdiveApp

/// A request made while xdive.app lacks a grant is not queued or sent: the
/// answer card names the missing grant, and the status for `xdive-client doctor` is
/// recorded either way.
private final class CountingMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    private(set) var starts = 0
    func start() throws { starts += 1 }
    func stop() {}
}

@MainActor
private func readinessState(_ p: InputReadiness.Permissions, mic: CountingMic = CountingMic())
    -> (AppState, () -> [InputReadiness.Status]) {
    KeychainStore.service = "ai.xdive.input-readiness-tests"
    let suite = "ai.xdive.app.input-readiness-tests"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store, mic: mic)
    s.keyIsSaved = { _ in false }
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: true)))
    s.startAudioWatch = { _ in { } }
    s.readPermissions = { p }
    var recorded: [InputReadiness.Status] = []
    s.recordReadiness = { recorded.append($0) }
    s.session = ClientSession(config: SessionConfig())
    s.status = .connected
    return (s, { recorded })
}

@MainActor @Test func typedRequestWithoutScreenRecordingIsNotSentAndSaysWhatToTurnOn() {
    let (s, recorded) = readinessState(.init(screenRecording: false, accessibility: true, microphone: .allowed))
    s.draft = "open the Downloads folder"
    s.ask("open the Downloads folder")
    #expect(s.pendingText.isEmpty)
    #expect(s.answerIsProblem)
    #expect(s.answer?.contains("Screen Recording is off for xdive") == true)
    #expect(s.draft == "open the Downloads folder", "the request can be sent again once it is fixed")
    let status = recorded().last
    #expect(status?.problems == ["screen-recording", "model-key"])
    #expect(status?.provider == "OpenAI")
}

/// The preflight said no, but this session's capture delivered a frame a
/// moment ago: Screen Recording works, so the request goes out.
@MainActor @Test func aPreflightFalseNegativeDoesNotStopARequestWhileFramesArrive() {
    let (s, recorded) = readinessState(.init(screenRecording: false, accessibility: true, microphone: .allowed))
    s.session?.noteScreenFrame()
    s.draft = "scroll down"
    s.ask("scroll down")
    #expect(!s.answerIsProblem)
    #expect(s.answer == nil)
    #expect(s.draft.isEmpty, "sent at once")
    let status = recorded().last
    #expect(status?.screenRecording == false)
    #expect(status?.screenFramesSeen == true)
    #expect(status?.problems == ["model-key"])
}

@MainActor @Test func anOldFrameIsNoProofOfScreenRecording() {
    let (s, _) = readinessState(.init(screenRecording: false, accessibility: true, microphone: .allowed))
    s.session?.noteScreenFrame(at: Date().addingTimeInterval(-60))
    s.ask("scroll down")
    #expect(s.pendingText.isEmpty)
    #expect(s.answer?.contains("Screen Recording is off for xdive") == true)
}

@MainActor @Test func typedRequestWithoutAccessibilityIsNotSent() {
    let (s, _) = readinessState(.init(screenRecording: true, accessibility: false, microphone: .denied))
    s.ask("scroll down")
    #expect(s.pendingText.isEmpty)
    #expect(s.answer?.contains("is off for xdive, so no screen is sent") == true)
}

@MainActor @Test func talkShortcutWithTheMicrophoneOffDoesNotShowListening() {
    let mic = CountingMic()
    let (s, recorded) = readinessState(.init(screenRecording: true, accessibility: true, microphone: .denied), mic: mic)
    s.startListening()
    #expect(mic.starts == 0)
    #expect(!s.listening)
    #expect(s.answer?.contains("the microphone is off for xdive") == true)
    #expect(recorded().last?.microphone == .denied)
}

@MainActor @Test func typingStillWorksWithTheMicrophoneOff() {
    let (s, _) = readinessState(.init(screenRecording: true, accessibility: true, microphone: .denied))
    s.draft = "scroll down"
    s.ask("scroll down")  // the session is up: sent at once
    #expect(s.draft.isEmpty)
    #expect(!s.answerIsProblem)
    #expect(s.answer == nil)
}

@MainActor @Test func selfTestSessionsAreNeverStopped() {
    let (s, recorded) = readinessState(.init(screenRecording: false, accessibility: false, microphone: .denied))
    s.quietSessions = true
    #expect(s.checkReadiness(for: .typed) == nil)
    #expect(recorded().count == 1)
}

/// The card leaves by itself once the permission is on, and doctor's status follows.
@MainActor @Test func thePermissionCardClearsItselfWhenThePermissionIsTurnedOn() {
    let (s, recorded) = readinessState(.init(screenRecording: true, accessibility: false, microphone: .allowed))
    var next: DispatchWorkItem?
    s.schedulePermissionCheck = { next = $0 }
    s.ask("scroll down")
    let card = s.answer
    #expect(s.answerIsProblem && card != nil)
    next?.perform()
    #expect(s.answer == card, "still off: the card stays")
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    next?.perform()
    #expect(s.answer == nil && !s.answerIsProblem)
    #expect(recorded().last?.accessibility == true)
}

@MainActor @Test func thePermissionCardMovesOnToTheNextMissingPermission() {
    let (s, _) = readinessState(.init(screenRecording: false, accessibility: false, microphone: .allowed))
    var next: DispatchWorkItem?
    s.schedulePermissionCheck = { next = $0 }
    s.ask("scroll down")
    #expect(s.answer?.contains("Screen Recording is off for xdive") == true)
    s.readPermissions = { .init(screenRecording: true, accessibility: false, microphone: .allowed) }
    next?.perform()
    #expect(s.answer?.contains("so no screen is sent") == true)
}

/// Turning the permission on never removes an answer or another problem.
@MainActor @Test func aPermissionCheckLeavesOtherCardsAlone() {
    let (s, _) = readinessState(.init(screenRecording: true, accessibility: false, microphone: .allowed))
    var next: DispatchWorkItem?
    s.schedulePermissionCheck = { next = $0 }
    s.ask("scroll down")
    s.showProblem("The connection dropped.")
    s.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    next?.perform()
    #expect(s.answer == "The connection dropped." && s.answerIsProblem)
}
