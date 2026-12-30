import Foundation
import Testing
@testable import XdiveCore

/// Settings > "What AIs see and know"'s per-app notes (#143): the names offered come from the
/// running apps as macOS reports them, and the brain's answer is read back.
@Suite struct AppNotesTests {
    @Test func offersTheRunningAppsByTheirLocalizedNames() {
        // A French Mac reports Mail as "Courrier": that name is offered, as is,
        // because it is also what the client reports as the front app.
        let running: [String?] = [
            "Courrier", "Safari", "courrier",  // the same app twice
            "Finder", nil, "  ",
            "xdive",  // xdive itself
            "Éditeur de script",
        ]
        let names = AppNotes.choices(running: running, own: "xdive")
        #expect(names == ["Courrier", "Éditeur de script", "Finder", "Safari"])
        #expect(!names.contains("Mail"))
        #expect(AppNotes.choices(running: [], own: nil).isEmpty)
    }

    @Test func readsTheServicesAnswer() throws {
        let got = try JSONDecoder().decode(AppNotes.Answer.self, from: Data(
            #"{"ok": true, "app": "Courrier", "apps": {"Safari": ["Use private windows"], "Courrier": ["Signe Sam"]}, "enabled": true}"#.utf8))
        #expect(got.ok && got.app == "Courrier" && got.enabled && got.error == nil)
        #expect(got.appNames == ["Courrier", "Safari"])
        #expect(got.apps["Courrier"] == ["Signe Sam"])
    }
}
