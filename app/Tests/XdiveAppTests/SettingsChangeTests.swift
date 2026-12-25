import Foundation
import XdiveCore
import Testing
@testable import XdiveApp

@Test func aChangeRestartsTheAppsBrainReconnectsAnOtherOneAndOnFirstRunDoesNothing() {
    #expect(BrainLaunch.settingsChange(brainRunning: true, sessionOpen: true) == .restart)
    #expect(BrainLaunch.settingsChange(brainRunning: true, sessionOpen: false) == .restart)
    #expect(BrainLaunch.settingsChange(brainRunning: false, sessionOpen: true) == .reconnect)
    #expect(BrainLaunch.settingsChange(brainRunning: false, sessionOpen: false) == .nothing)
}

@MainActor
@Test func spokenRepliesStayOffForUpgradingUsersAndKeepAnExplicitChoice() {
    let suite = "ai.xdive.app.voice-default-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    store.set(true, forKey: "onboarded")  // an install from before, never touched voice
    #expect(!AppState(store: store).voiceOn)
    store.set(true, forKey: "voiceOn")  // someone who turned it on keeps it
    #expect(AppState(store: store).voiceOn)
}

/// The first minute brings a voice for their AIs, so whoever never said whether replies are spoken hears them from then on.
@MainActor
@Test func theFirstMinuteTurnsSpokenRepliesOnForWhoeverNeverSaid() {
    let suite = "ai.xdive.app.voice-first-minute-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let new = AppState(store: store)
    #expect(!new.voiceOn && new.hearsRepliesFromNowOn() && new.voiceOn)
    #expect(AppState(store: store).voiceOn, "Settings shows the same")
    store.set(false, forKey: "voiceOn")
    let quiet = AppState(store: store)
    #expect(!quiet.hearsRepliesFromNowOn() && !quiet.voiceOn, "a switch they set themselves stays")
}

/// The Live model's voice follows Speak replies: off by default, on only for
/// someone who turned spoken replies on, and never in a quiet session.
@MainActor
@Test func liveVoiceIsOptInLikeSpokenReplies() {
    let suite = "ai.xdive.app.live-voice-default-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    #expect(!AppState(store: store).liveVoice)
    store.set(true, forKey: "voiceOn")
    let on = AppState(store: store)
    #expect(on.liveVoice)
    on.quietSessions = true
    #expect(!on.liveVoice)
}

/// Tests run in parallel: each passes its own store, and the global
/// `AppState.store` is neither read nor written by that state.
@MainActor
@Test func anInjectedStoreIsTheOnlyOneTheStateReadsAndWrites() {
    let suite = "ai.xdive.app.injected-store-tests"
    guard let store = UserDefaults(suiteName: suite) else { return }
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    let marker = "injected-\(UUID().uuidString)"
    store.set(marker, forKey: "brainURL")
    let state = AppState(store: store)
    #expect(state.brainURL == marker)
    state.privateApp = marker
    #expect(store.string(forKey: "privateApp") == marker)
    #expect(AppState.store.string(forKey: "privateApp") != marker)
}
