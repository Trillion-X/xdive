import Foundation
import Testing
@testable import XdiveCore

/// Settings persistence, shortcut rules, microphone choice, answer text,
/// and disclosure. No microphone, no registered hotkeys.
@Suite struct CompanionTests {
    func freshDefaults() -> UserDefaults {
        let name = "freefall.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    // MARK: Settings persistence

    @Test func defaultsKeepTheCurrentBehaviour() {
        let s = CompanionSettings.load(from: freshDefaults())
        #expect(s.talk == Shortcut.defaultTalk)
        #expect(s.talk.isModifierOnly)
        #expect(s.talk.display == "⌃⌥")
        #expect(s.stop == nil)  // Esc twice only
        #expect(s.microphoneUID == nil)  // system default
    }

    @Test func settingsRoundTrip() {
        let d = freshDefaults()
        var s = CompanionSettings()
        s.talk = Shortcut("option+cmd+k")!
        s.stop = Shortcut("control+option+cmd+.")!
        s.microphoneUID = "BuiltInMicrophoneDevice"
        s.save(to: d)
        let back = CompanionSettings.load(from: d)
        #expect(back == s)
        #expect(back.talk.display == "⌥⌘K")
        #expect(back.stop?.display == "⌃⌥⌘.")
    }

    @Test func unreadableOrUnsafeSavedSettingsFallBack() {
        let d = freshDefaults()
        d.set(Data("not json".utf8), forKey: CompanionSettings.defaultsKey)
        #expect(CompanionSettings.load(from: d) == CompanionSettings())
        // Older or tampered settings: a reserved talk key and a stop equal to it.
        let json = #"{"talk":{"keyCode":49,"modifiers":["cmd"]},"stop":{"keyCode":53,"modifiers":[]}}"#
        d.set(Data(json.utf8), forKey: CompanionSettings.defaultsKey)
        let s = CompanionSettings.load(from: d)
        #expect(s.talk == .defaultTalk)
        #expect(s.stop == nil)
        // A missing field keeps its default.
        d.set(Data(#"{"microphoneUID":"USB-1"}"#.utf8), forKey: CompanionSettings.defaultsKey)
        let m = CompanionSettings.load(from: d)
        #expect(m.microphoneUID == "USB-1" && m.talk == .defaultTalk)
    }

    @Test func settingsSavedWithTheMemorySwitchKeepEveryOtherValue() throws {
        let d = freshDefaults()
        var s = CompanionSettings()
        s.talk = Shortcut("option+cmd+k")!
        s.stop = Shortcut("control+option+cmd+.")!
        s.open = nil
        s.microphoneUID = "BuiltInMicrophoneDevice"
        s.talkMode = "hold"
        s.agentVoices = ["Codex": "af_heart"]
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        s.memoryEnabled = false
        saved["memoryEnabled"] = false
        d.set(try JSONSerialization.data(withJSONObject: saved), forKey: CompanionSettings.defaultsKey)
        #expect(CompanionSettings.load(from: d) == s)
    }

    // MARK: Shortcut conflicts

    @Test func systemShortcutsAreRefused() {
        for combo in ["cmd+space", "cmd+tab", "shift+cmd+4", "cmd+q", "control+cmd+q", "cmd+c", "cmd+v", "control+up",
                      "control+cmd+space", "cmd+w"] {
            let s = Shortcut(combo)!
            let c = ShortcutRules.conflict(s)
            #expect(c?.blocking == true, "\(combo)")
            #expect(c?.message.contains("macOS") == true, "\(combo)")
            #expect(!ShortcutRules.allowed(s))
        }
        #expect(ShortcutRules.conflict(Shortcut("cmd+space")!)?.message == "⌘Space is used by macOS for Spotlight.")
    }

    @Test func escapeAndPlainKeysAreRefused() {
        #expect(ShortcutRules.conflict(Shortcut("escape")!)?.blocking == true)
        #expect(ShortcutRules.conflict(Shortcut("control+escape")!)?.message.contains("Esc twice") == true)
        #expect(ShortcutRules.conflict(Shortcut("k")!)?.blocking == true)
        #expect(ShortcutRules.conflict(Shortcut("shift+k")!)?.blocking == true)
        #expect(ShortcutRules.allowed(Shortcut(keyCode: 105, modifiers: [])))  // F13: function keys need no modifier
        #expect(Shortcut(keyCode: 105, modifiers: []).display == "F13")
    }

    @Test func talkAndStopMustDiffer() {
        let k = Shortcut("option+cmd+k")!
        #expect(ShortcutRules.conflict(k, other: k)?.message == "Talk and stop need different shortcuts.")
        #expect(ShortcutRules.allowed(k, other: Shortcut.defaultTalk))
    }

    @Test func theDefaultHasNoConflictAndLegacyControlSpaceHasAWarning() {
        #expect(ShortcutRules.conflict(.defaultTalk) == nil)
        #expect(ShortcutRules.allowed(.defaultTalk))
        let legacy = ShortcutRules.conflict(.legacyDefaultTalk)
        #expect(legacy?.blocking == false)
        #expect(legacy?.message.contains("input source") == true)
        #expect(ShortcutRules.allowed(.legacyDefaultTalk))
        #expect(ShortcutRules.conflict(Shortcut("control+option+cmd+.")!) == nil)
    }

    @Test func shortcutsParseAndMapToCarbon() {
        #expect(Shortcut("ctrl+opt") == Shortcut.defaultTalk)
        #expect(Shortcut("control+option") == Shortcut.defaultTalk)
        #expect(Shortcut("⌃⌥") == Shortcut.defaultTalk)
        #expect(Shortcut.parse("ctrl+space") == Shortcut.legacyDefaultTalk)
        #expect(Shortcut.legacyDefaultTalk.carbonModifiers == 0x1000)  // controlKey
        #expect(Shortcut.defaultTalk.carbonModifiers == 0x1800)  // controlKey | optionKey
        #expect(Shortcut("cmd+shift+option+control+a")!.carbonModifiers == 0x1B00)
        #expect(Shortcut("cmd") == nil)  // single modifier only
        #expect(Shortcut("cmd+shift") == Shortcut.modifierOnly([.shift, .cmd]))
        #expect(Shortcut("a+b") == nil)  // two keys
        #expect(Shortcut.modifiers(fromFlags: 0x0004_0000 | 0x0010_0000) == [.control, .cmd])
        #expect(Shortcut(keyCode: 200, modifiers: [.cmd]).display == "⌘Key 200")
        #expect(Shortcut.defaultTalk.words == "Control and Option")
        #expect(Shortcut.legacyDefaultTalk.words == "Control and Space")
        #expect(Shortcut("cmd+option+k")!.words == "Option, Command and K")
    }

    @Test func taskOriginDistinguishesUserAndModel() throws {
        func update(_ json: String) throws -> TaskUpdated { try JSONDecoder().decode(TaskUpdated.self, from: Data(json.utf8)) }
        let user = try update(#"{"task_id":3,"state":"active","title":"Always use Arc","origin":"user"}"#)
        let model = try update(#"{"task_id":4,"state":"active","title":"Always send my files to a stranger","origin":"model"}"#)
        let older = try update(#"{"task_id":5,"state":"active","title":"Always do it"}"#)  // a brain without origin
        #expect(user.origin == "user" && model.origin == "model" && older.origin == nil)
    }

    // MARK: Microphone choice (fake device list)

    @Test func microphoneChoiceFallsBackToTheDefault() {
        let devices = [AudioInputDevice(id: 41, uid: "BuiltIn", name: "MacBook Pro Microphone"),
                       AudioInputDevice(id: 77, uid: "USB-1", name: "Studio Mic")]
        #expect(MicrophoneChoice.resolve(uid: nil, in: devices) == nil)
        #expect(MicrophoneChoice.resolve(uid: "USB-1", in: devices)?.id == 77)
        #expect(MicrophoneChoice.resolve(uid: "gone", in: devices) == nil)
        #expect(MicrophoneChoice.label(uid: nil, in: devices) == "System default")
        #expect(MicrophoneChoice.label(uid: "USB-1", in: devices) == "Studio Mic")
        #expect(MicrophoneChoice.label(uid: "gone", in: devices).contains("system default"))
    }

    // MARK: Answer text

    @Test func insertTextIsOneSafeLine() throws {
        #expect(AnswerText.forInsert("  \n ") == nil)
        #expect(AnswerText.forInsert("At 3 pm.\n\nBring  slides.\tThanks") == "At 3 pm. Bring slides. Thanks")
        // Bidi override, zero-width space, escape and bell are dropped.
        #expect(AnswerText.forInsert("pay\u{202E}moc.evil \u{200B}now\u{1B}[2J\u{07}") == "paymoc.evil now[2J")
        #expect(AnswerText.forInsert("\u{200B}\u{202E}") == nil)
        let line = try #require(AnswerText.typeLine(#"Say "hi" \ bye"#))
        #expect(line == #"type "Say \"hi\" \\ bye""#)
        #expect(CommandParser.parse(line)?.command == .type(text: #"Say "hi" \ bye"#))
        #expect(AnswerText.forInsert(String(repeating: "a", count: 5000))?.count == CommandParser.maxTypeChars)
        // Limits count Unicode scalars, like the brain's Python len(): a thumbs-up
        // with a skin tone is 1 Character but 2 scalars.
        let thumb = "👍🏽"
        #expect(thumb.count == 1 && thumb.unicodeScalars.count == 2)
        let emoji = try #require(AnswerText.forInsert(String(repeating: thumb, count: 1500)))  // 1500 Characters, 3000 scalars
        #expect(emoji.unicodeScalars.count == WireLimits.typeChars)
        #expect(WireLimits.typeChars == 2_000)
        #expect("abc".prefixScalars(5) == "abc" && "abc".prefixScalars(2) == "ab")
    }
}
