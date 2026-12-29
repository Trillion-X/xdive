import Foundation
import ScreenLookMacChrome
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite struct InlineMarkdownAndL244Tests {
    @Test func inlineMarkdownStripsLinksAndFormatsBoldCodeCleanly() {
        let raw = "Done in [Voice Stack](t3-thread://abc-123) — see **PLAN.md** and `triggers.json` at [file](file:///tmp/test.md)."
        let rendered = InlineMarkdown.attributed(from: raw)
        let plain = String(rendered.characters)
        #expect(plain.contains("Voice Stack"))
        #expect(plain.contains("PLAN.md"))
        #expect(plain.contains("triggers.json"))
        #expect(plain.contains("file"))
        #expect(!plain.contains("t3-thread://"))
        #expect(!plain.contains("file:///"))
        #expect(!plain.contains("**"))
        #expect(!plain.contains("`"))
    }

    @Test func inlineMarkdownHandlesDanglingMarkersAndHeadingsSafely() {
        let raw = "## **Unclosed bold and `dangling code"
        let rendered = InlineMarkdown.attributed(from: raw)
        let plain = String(rendered.characters)
        #expect(!plain.hasPrefix("##"))
        #expect(!plain.contains("**"))
        #expect(!plain.contains("`"))
        #expect(plain.contains("Unclosed bold"))
    }

    @Test func shortAffirmativesAreNeverDroppedByRoomMessageCoalescer() {
        for word in ["okay", "yeah", "ok", "um", "actually", "no"] {
            let kept = RoomMessageCoalescer.sanitize(word, isUser: true, modality: "voice")
            #expect(kept == word, "short user reply \(word) must never be dropped")
        }
    }

    @MainActor
    @Test func legacyProfileTriggersMigrationPreservesEditedStartersAndAbortsOnMalformedJSON() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Valid legacy file: untouched `starter-undock` dropped, label-renamed `starter-dock` preserved, custom rows preserved.
        let legacyJSON = """
        [
          {"id":"starter-undock","label":"Keep xdive on the screen","modality":"voice_phrase","match_key":"undock","operation":"undock","enabled":true,"custom":false},
          {"id":"starter-dock","label":"My renamed dock","modality":"voice_phrase","match_key":"dock","operation":"dock","enabled":true,"custom":false},
          {"id":"usr-custom-1","label":"My exit","modality":"voice_phrase","match_key":"poo-poo gaga","operation":"call_end","enabled":true,"custom":true},
          {"id":"usr-midi-1","label":"Foot pedal","modality":"midi_cc","match_key":"cc64:127","operation":"call_mic","enabled":true,"custom":true}
        ]
        """
        let legacyURL = dir.appendingPathComponent("profile-triggers.json")
        try Data(legacyJSON.utf8).write(to: legacyURL)

        let targetURL = dir.appendingPathComponent("triggers.json")
        let store = ProfileTriggersStore(fileURL: targetURL)
        #expect(!store.bindings.contains { $0.id == "starter-undock" })
        #expect(store.bindings.contains { $0.id == "starter-dock" && $0.label == "My renamed dock" && $0.custom })
        #expect(store.bindings.contains { $0.match_key == "poo-poo gaga" && $0.operation == "call_end" })
        let midiRow = try #require(store.bindings.first { $0.modality == "midi_cc" })
        #expect(midiRow.operations.first?.args["state"]?.string == "mute")
        #expect(FileManager.default.fileExists(atPath: targetURL.path))

        // 2. Malformed legacy file: migration MUST abort without creating an empty `triggers.json`!
        let badDir = dir.appendingPathComponent("malformed")
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let badLegacy = badDir.appendingPathComponent("profile-triggers.json")
        try Data("{ broken json".utf8).write(to: badLegacy)
        let badTarget = badDir.appendingPathComponent("triggers.json")
        _ = ProfileTriggersStore(fileURL: badTarget)
        #expect(!FileManager.default.fileExists(atPath: badTarget.path))
        #expect(FileManager.default.fileExists(atPath: badLegacy.path))
    }

    @MainActor
    @Test func triggerBindingPreservesMultiOperationsAndTypedJSONArgsAcrossEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ops-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetURL = dir.appendingPathComponent("triggers.json")
        let initialJSON = """
        {
          "schema_version": 1,
          "triggers": [
            {
              "id": "usr-multi-1",
              "label": "Multi-op",
              "enabled": true,
              "modality": "midi_cc",
              "match": { "value": "cc64:127", "mode": "event_key" },
              "operations": [
                { "op": "call_voice_control", "args": { "action": "set_speed", "speed": 1.5, "force": true } },
                { "op": "call_mic", "args": { "state": "mute", "reason": "pedal" } }
              ],
              "require_speaker_match": false,
              "custom": true
            }
          ]
        }
        """
        try Data(initialJSON.utf8).write(to: targetURL)

        let store = ProfileTriggersStore(fileURL: targetURL)
        var row = try #require(store.bindings.first { $0.id == "usr-multi-1" })
        #expect(row.operations.count == 2)
        #expect(row.operations[0].args["speed"] == .number(1.5))
        #expect(row.operations[0].args["force"] == .bool(true))
        #expect(row.operations[1].op == "call_mic")
        #expect(row.operations[1].args["state"] == .string("mute"))

        // Edit label and save -> full operations & typed JSON args MUST survive untouched!
        row.label = "Updated pedal"
        #expect(store.keep(row))

        let reloaded = ProfileTriggersStore(fileURL: targetURL)
        let saved = try #require(reloaded.bindings.first { $0.id == "usr-multi-1" })
        #expect(saved.label == "Updated pedal")
        #expect(saved.operations.count == 2)
        #expect(saved.operations[0].args["speed"] == .number(1.5))
        #expect(saved.operations[0].args["force"] == .bool(true))
        #expect(saved.operations[1].op == "call_mic")
        #expect(saved.operations[1].args["reason"] == .string("pedal"))

        // Preset defaultArgs for call_mic and call_voice_control must carry required args.
        #expect(TriggerAction.defaultArgs(for: "call_mic")["state"] == .string("mute"))
        #expect(TriggerAction.defaultArgs(for: "call_voice_control")["action"] == .string("stop_speaking"))
    }

    @MainActor
    @Test func resumePhrasesReflectUnmuteTriggersAndSpotterStopsWhenCleared() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ProfileTriggersStore(fileURL: dir.appendingPathComponent("triggers.json"))
        #expect(store.resumePhrases.isEmpty)
        store.add(label: "Wake", modality: "voice_phrase", matchKey: "wake up buttercup", operation: "unmute_mic")
        #expect(store.resumePhrases == ["wake up buttercup"])
        let id = try #require(store.bindings.first?.id)
        #expect(store.remove(id: id))
        #expect(store.resumePhrases.isEmpty)

        let spotter = ResumeSpotter()
        spotter.start(phrases: [])
        #expect(!spotter.listening)
        spotter.start(phrases: ["   ", ""])
        #expect(!spotter.listening)

        // Fault 9 (Review #3): ResumeSpotter returns the exact matched phrase so multi-operation
        // resume triggers dispatch ALL bound operations (unmute + sibling actions).
        #expect(
            ResumeSpotter.matchedPhrase(
                in: "Hey, wake up buttercup!",
                phrases: ["open sesame", "wake up buttercup"]
            ) == "wake up buttercup"
        )
        #expect(
            ResumeSpotter.matchedPhrase(
                in: "ordinary conversation",
                phrases: ["open sesame", "wake up buttercup"]
            ) == nil
        )
    }
}
