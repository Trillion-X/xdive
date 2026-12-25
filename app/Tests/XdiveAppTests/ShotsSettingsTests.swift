import Foundation
import Testing
import XdiveClient
@testable import XdiveApp

/// Settings kept in memory, so the test touches no file in ~/Library/Preferences.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: "freefall.tests.memory")! }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func string(forKey key: String) -> String? { values[key] as? String }
}

/// Regression: `--shot` of a page that is gone set the Demo model in the user's own
/// settings, so the real install kept planning without ever acting.
@MainActor @Test func shotsNeverWriteTheUsersSettings() {
    let before = (AppState.store, AvatarStyleStore.defaults, HistoryStore.enabled)
    defer {
        AppState.store = before.0
        AvatarStyleStore.setDefaults(before.1)
        HistoryStore.enabled = before.2
    }
    let marker = "shots-isolation-\(UUID().uuidString)"
    let stdAvatarBefore = UserDefaults.standard.string(forKey: AvatarStylePreference.storageKey)

    // A shot's own store is a named throwaway suite, never the standard settings.
    #expect(Shots.suite == "ai.xdive.app.shots")
    #expect(Shots.suite != Bundle.main.bundleIdentifier)

    Shots.isolateSettings(store: MemoryDefaults())
    #expect(AppState.store !== UserDefaults.standard)
    #expect(AvatarStyleStore.defaults !== UserDefaults.standard)
    #expect(HistoryStore.enabled == false)

    // What a shot sets (provider Demo or avatar style Globs) lands in that store only.
    AppState.store.set("Demo", forKey: marker)
    AvatarStyleStore.shared.style = .globs
    #expect(AppState.store.string(forKey: marker) == "Demo")
    #expect(AvatarStylePreference.load(from: AvatarStyleStore.defaults) == .globs)
    #expect(UserDefaults.standard.object(forKey: marker) == nil)
    #expect(UserDefaults.standard.string(forKey: AvatarStylePreference.storageKey) == stdAvatarBefore)
}

@Test func settingsSidebarSearchFiltersPanesByTitleAndKeywords() {
    #expect(SettingsView.Pane.matching("") == SettingsView.Pane.allCases)
    #expect(SettingsView.Pane.matching("   ") == SettingsView.Pane.allCases)
    #expect(SettingsView.Pane.allCases.contains(.history))
    #expect(SettingsView.Pane.matching("globs") == [.general])
    #expect(SettingsView.Pane.matching("avatar") == [.general])
    #expect(SettingsView.Pane.matching("history") == [.history])
    #expect(SettingsView.Pane.matching("replay") == [.history])
    #expect(SettingsView.Pane.matching("voice signature") == [.profiles])
    #expect(SettingsView.Pane.matching("whisper") == [.voice])
    #expect(SettingsView.Pane.matching("ollama") == [.models])
    #expect(SettingsView.Pane.matching("keychain") == [.models])
    #expect(SettingsView.Pane.matching("hotkey") == [.shortcuts])
    #expect(SettingsView.Pane.matching("no-such-setting-xyz").isEmpty)

    // Every sidebar pane must use clean Sentence/Title Case (zero ALL-CAPS) and a real SF Symbol badge.
    for pane in SettingsView.Pane.allCases {
        #expect(pane.rawValue != pane.rawValue.uppercased(), "pane \(pane.rawValue) must not be ALL-CAPS")
        #expect(!pane.iconSymbol.isEmpty)
    }
}
