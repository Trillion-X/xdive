import AppKit
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Settings > "Your name, voice and face" > Triggers: a word, a gesture, a few keys or a sound, and what then happens. No microphone and no camera opens here.
@MainActor @Suite final class TriggersTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString)")
    private let store: ProfileTriggersStore

    /// Somebody who has taught xdive one sound.
    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"templates": [{"id": "pen_click", "label": "Pen click"}]}"#.utf8).write(to: folder.appendingPathComponent("sound-gestures.json"))
        store = ProfileTriggersStore(fileURL: folder.appendingPathComponent("triggers.json"))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private var afterARestart: ProfileTriggersStore { ProfileTriggersStore(fileURL: store.fileURL) }
    private var nobodyTeaches: SoundLesson { SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true }) }

    /// What a screen reader finds in the list, with this trigger open.
    private func words(open: ProfileTriggerBinding? = nil, _ look: (NSView?, [String]) throws -> Void) async throws {
        let window = hidden(TriggersSection(store: store, lesson: nobodyTeaches, open: open), size: CGSize(width: 620, height: 1_100))
        try await withAScreenReader {
            try await settle(window)
            try look(window.contentView, labels(in: window.contentView))
        }
    }

    // MARK: The list

    /// Fresh install has ZERO baked English starter triggers; user triggers render cleanly with open modalities (including unseen custom modalities like `midi_cc`).
    @Test func eachRowSaysItsWordOrItsHandAndWhatHappens() async throws {
        #expect(store.bindings.isEmpty, "fresh install must have zero baked-in English starter triggers")
        store.keep(ProfileTriggerBinding(label: "Exit", modality: "voice_phrase", match_key: "poo-poo gaga", operation: "call_end"))
        store.keep(ProfileTriggerBinding(label: "Open palm", modality: "hand_gesture", match_key: "open_palm", operation: "pause_mic"))
        store.keep(ProfileTriggerBinding(label: "Night", modality: "hotkey", match_key: "control+option+u", operation: "party_set_mode:lock"))
        store.keep(ProfileTriggerBinding(label: "Sustain Pedal", modality: "midi_cc", match_key: "cc64:127", operation: "call_mic"))
        let reloaded = afterARestart
        #expect(reloaded.bindings.contains { $0.modality == "midi_cc" && $0.match_key == "cc64:127" && $0.operation == "call_mic" })
        try await words { _, words in
            for (title, does) in [("“poo-poo gaga”", "End call"), ("Open palm", "Mute your mic"), ("⌃⌥U", "Let nobody else in"), ("Sustain Pedal", "Mute your mic"), ("Triple clap", "Stop everything")] {
                #expect(words.contains(title) && words.contains(does), "\(title): \(words)")
            }
            #expect(!words.contains { $0.contains("→") || $0.contains("_") || $0.contains("party") }, "\(words)")
            #expect(!words.contains("Night"), "the keys say it")
        }
    }

    @Test func aFailedSaveDoesNotChangeTheSwitchOrRegisterAHotkey() throws {
        let blocked = folder.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let store = ProfileTriggersStore(fileURL: blocked.appendingPathComponent("triggers.json"))
        var changed = false
        store.onChange = { changed = true }
        let row = ProfileTriggerBinding(label: "Test", modality: "voice_phrase", match_key: "poo-poo gaga", operation: "call_end")
        #expect(!store.keep(row))
        #expect(store.bindings.isEmpty && store.problem != nil && !changed)
    }

    @Test func aWordOrAHandDoesOneThing() {
        store.keep(ProfileTriggerBinding(label: "", match_key: "poo-poo gaga", operation: "call_end"))
        store.keep(ProfileTriggerBinding(label: "", match_key: "Poo-Poo Gaga", operation: "toggle_live"))
        store.keep(ProfileTriggerBinding(label: "", modality: "hand_gesture", match_key: "open_palm", operation: "toggle_live"))
        let saved = afterARestart
        #expect(saved.bindings.filter { $0.match_key.lowercased() == "poo-poo gaga" }.map(\.operation) == ["toggle_live"])
        #expect(saved.operation(forGesture: "open_palm") == "toggle_live")
        #expect(saved.bindings.count == 2)
    }

    /// Three claps stop everything, whether or not somebody made a trigger for it.
    @Test func aSoundThatActsByItselfIsOnTheListAndCanBeSwitchedOff() throws {
        let acts = store.sounds.filter { !$0.action.isEmpty }
        #expect(acts.map(\.id).contains("triple_clap") && acts.allSatisfy { sound in store.rows.contains { $0.match_key == sound.id && $0.enabled } })
        #expect(store.bindings.isEmpty, "nothing is written before the person changes something")
        var claps = try #require(store.rows.first { $0.match_key == "triple_clap" })
        claps.enabled = false
        store.keep(claps)
        #expect(afterARestart.rows.filter { $0.match_key == "triple_clap" }.map(\.enabled) == [false])
    }

    @Test func aHandIsOnOnlyWhileTheCameraLooksForHands() async throws {
        store.keep(ProfileTriggerBinding(label: "Open palm", modality: "hand_gesture", match_key: "open_palm", operation: "pause_mic"))
        store.keep(ProfileTriggerBinding(label: "Exit", modality: "voice_phrase", match_key: "poo-poo gaga", operation: "call_end"))
        let camera = MultimodalGazeGesturesStore(
            gazeState: GazeCursorState(), visionTracker: VisionMultimodalTracker(),
            gesturesFileURL: folder.appendingPathComponent("gaze-gestures.json"),
            gazeCursorFileURL: folder.appendingPathComponent("gaze-cursor.json"),
            cameraBusFileURL: folder.appendingPathComponent("camera-bus.json")
        )
        let window = hidden(TriggersSection(store: store, lesson: nobodyTeaches, camera: camera),
                            size: CGSize(width: 620, height: 1_100))
        try await withAScreenReader {
            for looks in [false, true] {
                camera.handGesturesEnabled = looks
                try await settle(window)
                let words = labels(in: window.contentView)
                func isOn(_ title: String) -> Bool { zip(words, words.dropFirst()).contains { $0 == title && $1 == "On" } }
                #expect(isOn("Open palm") == looks && isOn("“poo-poo gaga”"), "\(words)")
            }
        }
    }

    // MARK: What can happen

    /// Whatever stands on the list is done by the app or by the service.
    @Test func somebodyDoesEveryAction() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..")
        let code = try ["app/Sources/XdiveApp/AppState.swift", "app/Sources/XdiveApp/main.swift", "crates/xdive-service/src/sound_gestures.rs"]
            .map { try String(contentsOf: sources.appendingPathComponent($0), encoding: .utf8) }.joined()
        for id in TriggerAction.groups.joined().flatMap(\.ids) {
            #expect(code.contains("\"\(id)\"") || code.contains("\"\(id.prefix { $0 != ":" }):"), "\(id)")
        }
    }

    @Test func anActionFromSomebodysOwnFileKeepsItsWords() {
        #expect(TriggerAction.name(of: " POINTER.CLICK_AT_GAZE ") == "Click where you look")
        #expect(TriggerAction.name(of: "decision.approve") == TriggerAction.name(of: "approve_pending"))
        #expect(TriggerAction.name(of: "workspace.open_daily_notes") == "Workspace · Open daily notes")
        #expect(TriggerAction.name(of: "custom.toggle_studio_lamp") == "Toggle studio lamp")
        #expect(TriggerAction.name(of: "jump-to-inbox_now") == "Jump to inbox now")
        #expect(TriggerAction.name(of: "   ") == "Your own")
        let options = TriggerAction.options(now: "workspace.open_daily_notes")
        #expect(options.last?.label == "Workspace · Open daily notes" && options.count == TriggerAction.options(now: "").count + 1)
        #expect(TriggerAction.options(now: "talk.toggle").filter { $0.value == "talk.toggle" }.map(\.label) == ["Start or stop Live"])
    }

    @Test func cameraStartsWithoutGestureDefaultsAndPreservesSavedRows() throws {
        let gestures = folder.appendingPathComponent("gaze-gestures.json")
        let camera = MultimodalGazeGesturesStore(
            gazeState: GazeCursorState(), gesturesFileURL: gestures,
            gazeCursorFileURL: folder.appendingPathComponent("gaze-cursor.json"),
            cameraBusFileURL: folder.appendingPathComponent("camera-bus.json")
        )
        #expect(VisionMultimodalTracker.sees.isEmpty)
        #expect(camera.detectors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: gestures.path))

        let saved = GazeGesturesPersistenceDocument(detectors: [
            .init(id: "blink_5x", label: "5 blinks", modality: "eye", evaluator: "blink_sequence",
                  action: "custom.toggle_studio_lamp", enabled: true, blinkCount: 5)
        ])
        let savedData = try JSONEncoder().encode(saved)
        try savedData.write(to: gestures)
        let reloaded = MultimodalGazeGesturesStore(
            gazeState: GazeCursorState(), gesturesFileURL: gestures,
            gazeCursorFileURL: folder.appendingPathComponent("gaze-cursor.json"),
            cameraBusFileURL: folder.appendingPathComponent("camera-bus.json")
        )
        #expect(reloaded.detectors == saved.detectors)
        #expect(try Data(contentsOf: gestures) == savedData)
        #expect(VisionMultimodalTracker.sees.isEmpty)
    }

    // MARK: One trigger

    @Test func onlyATriggerOfYourOwnCanBeRemoved() async throws {
        let own = ProfileTriggerBinding(label: "“good night”", match_key: "good night", operation: "pause_mic")
        store.keep(own)
        try await words(open: own) { view, words in
            #expect(words.contains("Save") && words.contains("Remove"))
            try press("Remove", in: view)
        }
        #expect(!afterARestart.bindings.contains { $0.match_key == "good night" })
        let builtinSound = ProfileTriggerBinding(id: "sound-triple_clap", label: "Triple clap", modality: "sound", match_key: "triple_clap", operation: "control.emergency_stop", custom: false)
        try await words(open: builtinSound) { _, words in #expect(words.contains("Save") && !words.contains("Remove")) }
        try await words(open: ProfileTriggerBinding(label: "", match_key: "", operation: "")) { _, words in #expect(words.contains("Add") && !words.contains("Remove")) }
    }

    /// A key press sounds like a snap, so only a sound the person taught may say yes for them.
    @Test func onlyYourOwnSoundCanAllowSomething() async throws {
        #expect(!TriggerAction.options(now: "", canAllow: false).contains { $0.label == "Press “Allow”" })
        for (sound, isKept) in [("single_snap", false), ("pen_click", true)] {
            try await words(open: ProfileTriggerBinding(label: "", modality: "sound", match_key: sound, operation: "approve_pending")) { view, _ in
                try press("Add", in: view)
            }
            #expect(store.bindings.contains { $0.match_key == sound } == isKept, "\(sound)")
        }
    }

    @Test func theKeysOfATriggerAreReadAsTheyWereWritten() throws {
        for keys in ["control+option+u", "command+shift+l", "f5", "control+option", "command+left"] {
            let shortcut = try #require(Shortcut(keys), "\(keys)")
            #expect(try Shortcut(#require(shortcut.written)) == shortcut, "\(keys) is written \(shortcut.written ?? "nothing")")
        }
    }

    // MARK: A sound of your own

    private func noise(_ loud: Int16, _ seconds: Double) -> [Int16] { (0 ..< Int(seconds * Double(SoundCut.rate))).map { $0 % 2 == 0 ? loud : -loud } }

    @Test func aSoundIsCutOutOfWhatTheMicrophoneHears() {
        var cut = SoundCut()
        #expect(cut.hear(noise(50, 0.5)) == nil && cut.hear(noise(9_000, 0.1)) == nil, "it isn't over yet")
        let click = cut.hear(noise(50, 0.4))
        let seconds = Double(click?.count ?? 0) / Double(SoundCut.rate)
        #expect(seconds > 0.3 && seconds < 0.4)
        #expect(cut.hear(noise(50, 2)) == nil, "one click is one sound")
        #expect(cut.hear(noise(9_000, 20)) == nil, "a fan that starts isn't one")
        #expect(cut.hear(noise(50, 0.5)) == nil)
        #expect(cut.hear(noise(9_000, 3.2)) == nil)
        #expect(cut.hear(noise(50, 0.5)) == nil, "the end of a long sound is not a click")
        #expect(cut.hear(noise(9_000, 0.1) + noise(50, 0.5)) != nil, "the next click still counts")
    }

    @Test func aLockWhileTheServiceAnswersPreventsRecording() async {
        var locked = false, opened = false
        let lesson = SoundLesson(ask: { _ in
            locked = true
            return ["id": "bell"]
        }, listen: { _, _ in opened = true; return {} }, mayListen: { true }, canRecord: { !locked })
        #expect(await lesson.learn("Bell") == nil)
        #expect(locked && !opened && lesson.heard == nil)
    }

    /// xdive asks the service, which says no to a sound it can't use.
    @Test func aSoundIsLearnedOnceItWasHeardThreeTimes() async throws {
        var asked: [String] = [], stopped = 0, isUsable = false
        var hears: ([Int16]) -> Void = { _ in }
        let lesson = SoundLesson(ask: { question in
            let what = question["op"] as? String ?? ""
            asked.append(what)
            if what == "sound_gesture_record_sample", !isUsable {
                isUsable = true
                throw BrainControlSocketError.serverError("That was too quiet.")
            }
            return ["id": "door_bell"]
        }, listen: { hear, _ in
            hears = hear
            return { stopped += 1 }
        }, mayListen: { true })
        let click = noise(50, 0.1) + noise(9_000, 0.1) + noise(50, 0.4)
        func teach(_ times: Int) async throws -> Task<String?, Never> {
            let learned = Task { await lesson.learn(" Door bell ") }
            for _ in 0 ..< 200 where lesson.heard == nil { try await Task.sleep(for: .milliseconds(5)) }
            for _ in 0 ..< times { hears(click) }
            return learned
        }
        #expect(try await teach(4).value == "door_bell")
        let samples = Array(repeating: "sound_gesture_record_sample", count: 4)
        let expected = ["sound_gesture_record_start"] + samples + ["sound_gesture_record_save"]
        #expect(asked == expected)
        #expect(stopped == 1 && lesson.heard == nil && lesson.problem == nil)

        asked = []
        let given = try await teach(1)
        lesson.stop()
        #expect(await given.value == nil && stopped == 2 && lesson.heard == nil && !asked.contains("sound_gesture_record_save"), "nothing hears on once it is stopped")

        let no = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { false })
        #expect(await no.learn("Door bell") == nil && no.problem == "Turn on the microphone for xdive, then record again.")
    }
}
