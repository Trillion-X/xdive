import Foundation
import ScreenLookMacChrome
import Testing
@testable import XdiveApp

// Settings written by an earlier version of the app (made-up values, no real names) still give the same sounds,
// volumes, quiet hours and per-AI chimes. The same expectations hold for the earlier engine (checked in its own copy).
@Suite(.serialized)
struct SavedSettingsSurviveTests {
    @MainActor
    @Test func settingsWrittenByTheEarlierVersionGiveTheSameAnswers() throws {
        let suite = "ai.xdive.test.saved-settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // UserDefaults, as the earlier version wrote them
        defaults.set(true, forKey: "soundCues.enabled")
        defaults.set("soft-tactile", forKey: "soundCues.packID")
        defaults.set(0.6, forKey: "soundCues.volume")
        defaults.set("when_chat_closed", forKey: "soundCues.globalPlayRule")
        defaults.set(["agent.finished": "always"], forKey: "soundCues.eventRuleOverrides")
        defaults.set(true, forKey: "soundCues.defaultsSeededV1")

        // chimes-schedules.json, as the earlier version wrote it: a per-AI chime, and a quiet window every day
        let days = #"["mon","tue","wed","thu","fri","sat","sun"]"#
        let json = """
        {"chimes":[{"id":"chime-builder","event_kind":"task_finished","actor_scope":"Builder","sound_mode":"preconfigured","sound_asset":"chime:water-drop","enabled":true}],
         "schedules":[{"id":"sched-quiet","label":"Quiet","days":\(days),"start_hhmm":"00:00","end_hhmm":"23:59","posture":"dnd","enabled":true}]}
        """
        let schedules = dir.appendingPathComponent("chimes-schedules.json")
        try json.write(to: schedules, atomically: true, encoding: .utf8)
        let store = ChimesAndSchedulesStore(fileURL: schedules)
        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: dir)
        engine.checkOnly = true

        #expect(engine.packID == "soft-tactile")
        #expect(engine.volume == 0.6)
        #expect(engine.globalPlayRule == .whenChatClosed)
        #expect(engine.effectiveRule(for: .agentFinished) == .always)

        // Outside quiet hours, the AI's own chime plays: its preset, at the saved volume
        let builderChime = store.chime(for: .agentFinished, actor: ["Builder"])
        let awake = SoundCueContext(appIsActive: true, dndActive: false)
        #expect(engine.trigger(.agentFinished, chime: builderChime, contextOverride: awake) == true)
        #expect(engine.lastAnswer == .wouldPlay(label: "Water Drop", file: nil, gain: Float(0.6)))

        // Inside quiet hours nothing plays, whatever the rule says
        let quiet = SoundCueContext(appIsActive: true, dndActive: true)
        #expect(store.isQuiet())
        #expect(engine.trigger(.agentFinished, chime: builderChime, contextOverride: quiet) == false)
        #expect(engine.trigger(.agentFinished, contextOverride: quiet) == false)

        // Without the AI's chime, the event's own sound plays from the saved pack, at the saved volume
        #expect(engine.trigger(.agentFinished, contextOverride: awake) == true)
        guard case .wouldPlay(_, let file?, let gain)? = engine.lastAnswer else { Issue.record("answered \(String(describing: engine.lastAnswer))"); return }
        #expect(file.hasSuffix("/sound-packs/soft-tactile/agent.finished.wav"))
        #expect(gain == Float(0.6))
    }

    @MainActor
    @Test func oneChangedValueIsReadBackAndTheRestIsKept() throws {
        let suite = "ai.xdive.test.saved-settings-change.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        defaults.set("soft-tactile", forKey: "soundCues.packID")
        defaults.set(0.6, forKey: "soundCues.volume")
        defaults.set("when_chat_closed", forKey: "soundCues.globalPlayRule")

        let first = SoundFeedbackEngine(defaults: defaults, userSoundsDir: dir)
        first.volume = 0.5

        let again = SoundFeedbackEngine(defaults: defaults, userSoundsDir: dir)
        #expect(again.volume == 0.5)
        #expect(again.packID == "soft-tactile")
        #expect(again.globalPlayRule == .whenChatClosed)
    }
}
