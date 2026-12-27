import Foundation

/// Companion settings: shortcuts, microphone, voices. Stored as one JSON
/// value in UserDefaults so a new field never breaks older saved settings.
/// Launch at login is not stored here: SMAppService is the source of truth.
public struct CompanionSettings: Codable, Equatable, Sendable {
    /// Hold to talk.
    public var talk = Shortcut.defaultTalk
    /// An extra stop shortcut. Esc twice always stops too and cannot be turned off.
    public var stop: Shortcut?
    /// Opens the command box from any app (default ⇧⌘Space; nil = none). It
    /// is how the box opens when the menu-bar icon hides behind the notch.
    public var open: Shortcut? = Shortcut.defaultOpen
    /// Held down: the favourite moments round the pointer. nil = none.
    public var wheel: Shortcut? = CompanionSettings.defaultWheel
    public static let defaultWheel = Shortcut("control+cmd+g")
    /// Core Audio device UID of the chosen microphone; nil = system default.
    public var microphoneUID: String?
    /// Keep the older app’s preference when saving other settings. No tasks are recorded.
    public var memoryEnabled = true
    /// The id of the talk mode picked in the menu bar (a row of TalkModes); nil = the default row.
    /// Optional so settings saved before talk modes still decode.
    public var talkMode: String?
    /// Each agent's voice, picked in the menu bar: the agent's name (what it calls itself in xdive_listen, or its
    /// kind) to a voice id of the brain's voice server. nil or a missing agent = the server's default voice.
    public var agentVoices: [String: String]?

    public init() {}

    public static let defaultsKey = "companion"

    public static func load(from d: UserDefaults) -> CompanionSettings {
        guard let data = d.data(forKey: defaultsKey) else { return CompanionSettings() }
        return (try? JSONDecoder().decode(CompanionSettings.self, from: data)) ?? CompanionSettings()
    }

    /// Set once the legacy ⌃Space clash was handled on this Mac.
    public static let talkMovedKey = "talkMovedOffControlSpace"
    /// Set once untouched legacy ⌃Space defaults have been migrated to ⌃⌥.
    public static let talkMigratedToControlOptionKey = "talkMigratedToControlOption"

    /// The settings for this Mac.
    /// - Smoothly migrates untouched legacy `⌃Space` (or auto-moved `⌃⇧Space`) defaults
    ///   once on launch to `⌃⌥` (`Shortcut.defaultTalk`).
    /// - Preserves any custom shortcut the user explicitly configured.
    /// - Preserves an explicit `⌃Space` choice made after migration.
    public static func load(from d: UserDefaults, symbolicHotKeys: [String: Any]?,
                            keyboardSources: Int) -> (settings: CompanionSettings, moved: Bool) {
        var s = load(from: d)
        let stored = d.data(forKey: defaultsKey) != nil

        if !d.bool(forKey: talkMigratedToControlOptionKey) {
            let wasLegacyDefault = s.talk == Shortcut.legacyDefaultTalk
                || (d.bool(forKey: talkMovedKey) && s.talk == SystemShortcuts.fallbackTalk)
            if stored && wasLegacyDefault {
                s.talk = Shortcut.defaultTalk
                if s.stop == s.talk { s.stop = nil }
                if s.open == s.talk { s.open = nil }
                s.save(to: d)
            }
            d.set(true, forKey: talkMigratedToControlOptionKey)
            d.set(true, forKey: talkMovedKey)
            return (s, false)
        }

        return (s, false)
    }

    public func save(to d: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.defaultsKey) }
    }

    enum CodingKeys: String, CodingKey { case talk, stop, open, wheel, microphoneUID, memoryEnabled, talkMode, agentVoices }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        talk = (try? c.decodeIfPresent(Shortcut.self, forKey: .talk)) ?? Shortcut.defaultTalk
        stop = try? c.decodeIfPresent(Shortcut.self, forKey: .stop)
        // Settings saved before the open shortcut existed get the default;
        // an explicit "none" (null) stays none.
        open = c.contains(.open) ? (try? c.decodeIfPresent(Shortcut.self, forKey: .open)) ?? nil : Shortcut.defaultOpen
        wheel = c.contains(.wheel) ? (try? c.decodeIfPresent(Shortcut.self, forKey: .wheel)) ?? nil : Self.defaultWheel
        microphoneUID = try? c.decodeIfPresent(String.self, forKey: .microphoneUID)
        memoryEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .memoryEnabled)) ?? true
        talkMode = try? c.decodeIfPresent(String.self, forKey: .talkMode)
        agentVoices = try? c.decodeIfPresent([String: String].self, forKey: .agentVoices)
        // A saved shortcut that became unsafe (rules tightened) falls back.
        if !ShortcutRules.allowed(talk) { talk = Shortcut.defaultTalk }
        if let s = stop, !ShortcutRules.allowed(s, other: talk) { stop = nil }
        if let o = open, !ShortcutRules.allowed(o, others: [talk, stop].compactMap { $0 }) { open = nil }
        if let w = wheel, !ShortcutRules.allowed(w, others: [talk, stop, open].compactMap { $0 }) { wheel = nil }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(talk, forKey: .talk)
        try c.encodeIfPresent(stop, forKey: .stop)
        try c.encode(open, forKey: .open)  // null when turned off, so it is not reset to the default
        try c.encode(wheel, forKey: .wheel)
        try c.encodeIfPresent(microphoneUID, forKey: .microphoneUID)
        try c.encode(memoryEnabled, forKey: .memoryEnabled)
        try c.encodeIfPresent(talkMode, forKey: .talkMode)
        try c.encodeIfPresent(agentVoices, forKey: .agentVoices)
    }
}

/// One audio input device as Core Audio lists it. Listing devices never opens one.
public struct AudioInputDevice: Equatable, Sendable, Identifiable {
    public var id: UInt32  // AudioDeviceID
    public var uid: String
    public var name: String
    public init(id: UInt32, uid: String, name: String) {
        self.id = id
        self.uid = uid
        self.name = name
    }
}

public enum MicrophoneChoice {
    /// The device to open: the saved one when it is connected, else nil (system default).
    public static func resolve(uid: String?, in devices: [AudioInputDevice]) -> AudioInputDevice? {
        guard let uid else { return nil }
        return devices.first { $0.uid == uid }
    }

    /// What Settings shows for the saved choice.
    public static func label(uid: String?, in devices: [AudioInputDevice]) -> String {
        guard let uid else { return "System default" }
        return resolve(uid: uid, in: devices)?.name ?? "Not connected, using the system default"
    }
}

extension String {
    /// At most `n` Unicode scalars. The brain counts Python code points, which
    /// are Unicode scalars; Swift's `count` counts grapheme clusters, so an
    /// emoji-heavy text of 2000 Characters can be far over 2000 code points.
    public func prefixScalars(_ n: Int) -> String {
        guard unicodeScalars.count > n else { return self }
        var v = String.UnicodeScalarView()
        v.append(contentsOf: unicodeScalars.prefix(n))
        return String(v)
    }
}

/// Wire limits shared with the brain (Python), in Unicode scalars.
public enum WireLimits {
    /// `answer.insert` text and one `type` line (MAX_TYPE_CHARS in commands.py).
    public static let typeChars = CommandParser.maxTypeChars
}

/// The answer xdive gave in words, made ready to copy or insert.
public enum AnswerText {
    /// What Insert types: one line, so typing never presses Return (which
    /// sends in chat apps), whitespace collapsed, and Unicode control and
    /// format characters (bidi overrides, zero-width marks, escapes) removed.
    /// Copy keeps the exact text. The brain applies the same rule.
    public static func forInsert(_ text: String) -> String? {
        let words = text.components(separatedBy: .whitespacesAndNewlines).map { w -> String in
            var s = String.UnicodeScalarView()
            s.append(contentsOf: w.unicodeScalars.filter {
                $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
            })
            return String(s)
        }
        let t = words.filter { !$0.isEmpty }.joined(separator: " ")
        guard !t.isEmpty else { return nil }
        return t.prefixScalars(CommandParser.maxTypeChars)
    }

    /// The command line the brain runs for Insert (same quoting as the parser reads).
    public static func typeLine(_ text: String) -> String? {
        guard let t = forInsert(text) else { return nil }
        let q = t.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "type \"\(q)\""
    }
}

/// Older apps saved tasks and preferences. The service sometimes replaced them with one summary.
/// Leave either file alone until the person chooses to clear it in Settings.
public final class MemoryStore {
    public struct Contents: Decodable, Sendable {
        public struct Entry: Decodable, Sendable { public let text: String }
        public var tasks: [Entry] = []
        public var preferences: [Entry] = []
        public var memory: String?
        public init() {}

        private enum CodingKeys: String, CodingKey { case tasks, preferences, memory }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            tasks = try values.decodeIfPresent([Entry].self, forKey: .tasks) ?? []
            preferences = try values.decodeIfPresent([Entry].self, forKey: .preferences) ?? []
            memory = try values.decodeIfPresent(String.self, forKey: .memory)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public var isEmpty: Bool { tasks.isEmpty && preferences.isEmpty && (memory ?? "").isEmpty }
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive")
    }

    public let url: URL

    public init(directory: URL = MemoryStore.defaultDirectory) {
        url = directory.appendingPathComponent("memory.json")
    }

    public func load() -> Contents {
        guard let data = try? Data(contentsOf: url) else { return Contents() }
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? Contents()
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
