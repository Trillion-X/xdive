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
    s.speechModel = ""
    s.captureMode = .screen
    s.voiceOn = true
    s.consent = Disclosure.Consent(accepted: Set(s.recipients))
    return s
}
