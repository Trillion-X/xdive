import Foundation
import Testing
@testable import XdiveCore

/// Settings > Privacy's per-app notes (#143): the names offered come from the
/// running apps as macOS reports them, and the brain's answer is read back.
@Suite struct AppNotesTests {
    @Test func offersTheRunningAppsByTheirLocalizedNames() {
        // A French Mac reports Mail as "Courrier": that name is offered, as is,
        // because it is also what the client reports as the front app.
        let running: [(name: String?, regular: Bool)] = [
            ("Courrier", true), ("Safari", true), ("courrier", true),  // the same app twice
            ("Finder", true), (nil, true), ("  ", true),
            ("Spotlight", false),  // an agent, not an app the user works in
            ("xdive", true),  // Freefall itself
            ("Éditeur de script", true),
        ]
        let names = AppNotes.choices(running: running, own: "xdive")
        #expect(names == ["Courrier", "Éditeur de script", "Finder", "Safari"])
        #expect(!names.contains("Mail"))
        #expect(AppNotes.choices(running: [], own: nil).isEmpty)
    }

    @Test func notesNameWhoGetsThemLikeTheDisclosure() {
        #expect(Disclosure.notesRecipient(provider: "OpenAI", model: nil, localBaseURL: nil) == "OpenAI")
        #expect(Disclosure.notesRecipient(provider: "OpenRouter", model: "google/gemini-3.1-flash-lite", localBaseURL: nil)
            == "OpenRouter (Google model)")
        #expect(Disclosure.notesRecipient(provider: "Demo", model: nil, localBaseURL: nil) == nil)
        #expect(Disclosure.notesRecipient(provider: "Local", model: nil, localBaseURL: "http://127.0.0.1:11434/v1") == nil)
        #expect(Disclosure.notesRecipient(provider: "Local", model: nil, localBaseURL: "http://gpu-box.lan:11434/v1")
            == "the Ollama server at gpu-box.lan")
        #expect(Disclosure.appNotesLine(recipient: "OpenAI").contains("go to OpenAI"))
        #expect(Disclosure.appNotesLine(recipient: nil).contains("stay on this Mac"))
    }

    @Test func readsTheDaemonsAnswer() throws {
        let got = try JSONDecoder().decode(AppNotes.Answer.self, from: Data(
            #"{"ok": true, "app": "Courrier", "apps": {"Safari": ["Use private windows"], "Courrier": ["Signe Sam"]}, "enabled": true}"#.utf8))
        #expect(got.ok && got.app == "Courrier" && got.enabled && got.error == nil)
        #expect(got.appNames == ["Courrier", "Safari"])
        #expect(got.apps["Courrier"] == ["Signe Sam"])
    }
}
