import Foundation
import XdiveClient
import XdiveCore
@testable import XdiveApp

/// An app like the one of somebody new who agreed to what is sent: made-up settings, no real keys, and no AI program runs.
@MainActor
func onboardingState(loginItem: LaunchAtLogin = LaunchAtLogin()) -> AppState {
    KeychainStore.service = "ai.xdive.onboarding-tests"  // never the real keys
    let suite = "ai.xdive.app.onboarding-tests"
    let store = UserDefaults(suiteName: suite)!  // never the real settings
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store, loginItem: loginItem)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .chatgpt  // no `codex` process in tests
    s.speechModel = ""
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
    return s
}
