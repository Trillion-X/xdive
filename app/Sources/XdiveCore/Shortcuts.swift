import Foundation

/// A global keyboard shortcut: one key plus modifiers, or a modifier-only chord (such as ⌃⌥).
/// Pure, so the rules (defaults, display, conflicts) are tested without registering anything.
public struct Shortcut: Codable, Equatable, Hashable, Sendable {
    public enum Modifier: String, Codable, CaseIterable, Comparable, Sendable {
        case control, option, shift, cmd
        public var symbol: String {
            switch self {
            case .control: return "⌃"
            case .option: return "⌥"
            case .shift: return "⇧"
            case .cmd: return "⌘"
            }
        }
        /// Carbon `RegisterEventHotKey` modifier bits (cmdKey, shiftKey, optionKey, controlKey).
        public var carbon: UInt32 {
            switch self {
            case .cmd: return 0x0100
            case .shift: return 0x0200
            case .option: return 0x0800
            case .control: return 0x1000
            }
        }
        public static func < (a: Modifier, b: Modifier) -> Bool {
            allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
        }
    }

    /// Sentinel `keyCode` for modifier-only chord shortcuts (e.g. `⌃⌥`).
    /// Real macOS virtual key codes are 0...127, so `0xFFFF` never collides.
    public static let modifierOnlyKeyCode: UInt16 = 0xFFFF

    public var keyCode: UInt16
    public var modifiers: Set<Modifier>

    /// True when this shortcut is a modifier-only chord (no non-modifier key).
    public var isModifierOnly: Bool { keyCode == Self.modifierOnlyKeyCode }

    public init(keyCode: UInt16, modifiers: Set<Modifier>) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Creates a modifier-only chord shortcut (for example `Shortcut.modifierOnly([.control, .option])`).
    public static func modifierOnly(_ modifiers: Set<Modifier>) -> Shortcut {
        Shortcut(keyCode: Self.modifierOnlyKeyCode, modifiers: modifiers)
    }

    /// Convenience parser matching `Shortcut.init?(_:)`.
    public static func parse(_ combo: String) -> Shortcut? {
        Shortcut(combo)
    }

    private static let modifierSymbolMap: [Character: Modifier] = [
        "⌃": .control,
        "⌥": .option,
        "⇧": .shift,
        "⌘": .cmd,
    ]

    enum CodingKeys: String, CodingKey {
        case keyCode, modifiers, isModifierOnly
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.modifiers = try c.decode(Set<Modifier>.self, forKey: .modifiers)
        if let code = try c.decodeIfPresent(UInt16.self, forKey: .keyCode) {
            self.keyCode = code
        } else if (try c.decodeIfPresent(Bool.self, forKey: .isModifierOnly)) == true {
            self.keyCode = Self.modifierOnlyKeyCode
        } else {
            self.keyCode = try c.decode(UInt16.self, forKey: .keyCode)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keyCode, forKey: .keyCode)
        try c.encode(modifiers, forKey: .modifiers)
    }

    /// Parses key+modifier combos (`"ctrl+space"`, `"cmd+option+k"`) and modifier-only chords
    /// (`"ctrl+opt"`, `"control+option"`, `"⌃⌥"`). Returns `nil` for unknown keys, duplicate
    /// non-modifier keys, or a single modifier with no key.
    public init?(_ combo: String) {
        let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !trimmed.contains("+") {
            let compact = trimmed.filter { !$0.isWhitespace }
            if !compact.isEmpty && compact.allSatisfy({ Self.modifierSymbolMap[$0] != nil }) {
                var mods = Set<Modifier>()
                for ch in compact {
                    guard let m = Self.modifierSymbolMap[ch], !mods.contains(m) else { return nil }
                    mods.insert(m)
                }
                guard mods.count >= 2 else { return nil }
                self.init(keyCode: Self.modifierOnlyKeyCode, modifiers: mods)
                return
            }
        }
        guard let keys = Keys.parseCombo(combo) else { return nil }
        var mods = Set<Modifier>()
        var key: UInt16?
        for k in keys {
            switch k {
            case "control", "rightcontrol": mods.insert(.control)
            case "option", "rightoption": mods.insert(.option)
            case "shift", "rightshift": mods.insert(.shift)
            case "cmd", "rightcmd": mods.insert(.cmd)
            default:
                guard key == nil, let c = Keys.codes[k], !Keys.isModifier(k) else { return nil }
                key = c
            }
        }
        if let key {
            self.init(keyCode: key, modifiers: mods)
        } else if mods.count >= 2 {
            self.init(keyCode: Self.modifierOnlyKeyCode, modifiers: mods)
        } else {
            return nil
        }
    }

    /// Push to talk: hold ⌃⌥ (Control + Option), never colliding with macOS ⌃Space input-source switching.
    public static let defaultTalk = Shortcut.modifierOnly([.control, .option])
    /// Legacy 0.1 default (`⌃Space`), kept for smooth one-time migration on launch.
    public static let legacyDefaultTalk = Shortcut(keyCode: 49, modifiers: [.control])
    /// Open the command box from any app: ⇧⌘Space. Not ⌃⌥ (talk), not ⌃⇧Space,
    /// and none of macOS's own Space shortcuts.
    public static let defaultOpen = Shortcut(keyCode: 49, modifiers: [.shift, .cmd])

    public var carbonModifiers: UInt32 { modifiers.reduce(0) { $0 | $1.carbon } }

    /// From NSEvent.ModifierFlags raw bits (same values as CGEventFlags).
    /// Ignores capsLock, numericPad, and function flags.
    public static func modifiers(fromFlags raw: UInt64) -> Set<Modifier> {
        var m = Set<Modifier>()
        if raw & 0x0004_0000 != 0 { m.insert(.control) }
        if raw & 0x0008_0000 != 0 { m.insert(.option) }
        if raw & 0x0002_0000 != 0 { m.insert(.shift) }
        if raw & 0x0010_0000 != 0 { m.insert(.cmd) }
        return m
    }

    /// "⌃⌥", "⌃Space", "⌥⌘K".
    public var display: String {
        let mods = modifiers.sorted().map(\.symbol).joined()
        return isModifierOnly ? mods : mods + Self.keyName(keyCode)
    }

    /// How it's saved as text, so that `Shortcut(_:)` reads the same one back: "control+option+u". Nil for a key without a name.
    public var written: String? {
        let mods = modifiers.sorted().map(\.rawValue)
        if isModifierOnly { return mods.joined(separator: "+") }
        return Keys.codes.filter { $0.value == keyCode && $0.key != "+" && !Keys.isModifier($0.key) }.keys.min().map { (mods + [$0]).joined(separator: "+") }
    }

    /// Individual keycap labels for UI pills (e.g. `["⌃ control", "⌥ option"]` for `⌃⌥`).
    public var keyCaps: [String] {
        var caps = modifiers.sorted().map { m -> String in
            switch m {
            case .control: return "⌃ control"
            case .option: return "⌥ option"
            case .shift: return "⇧ shift"
            case .cmd: return "⌘ command"
            }
        }
        if !isModifierOnly {
            caps.append(keyCode == 49 ? "space" : Self.keyName(keyCode))
        }
        return caps
    }

    /// For VoiceOver: "Control and Option", "Control and Space", "Option, Command and K".
    public var words: String {
        let mods = modifiers.sorted().map { m -> String in
            switch m {
            case .control: return "Control"
            case .option: return "Option"
            case .shift: return "Shift"
            case .cmd: return "Command"
            }
        }
        let parts = isModifierOnly ? mods : mods + [Self.keyName(keyCode)]
        if parts.isEmpty { return "" }
        if parts.count == 1 { return parts[0] }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }

    static let named: [UInt16: String] = [
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 53: "Esc", 117: "Fwd Delete",
        115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
    ]

    public static func keyName(_ code: UInt16) -> String {
        if let n = named[code] { return n }
        if let k = Keys.codes.first(where: { $0.value == code && $0.key.count == 1 && $0.key != "+" })?.key {
            return k.uppercased()
        }
        return "Key \(code)"
    }

    public static let escapeKeyCode: UInt16 = Keys.escapeKeyCode
    static let functionKeys: Set<UInt16> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    public var isFunctionKey: Bool { !isModifierOnly && Self.functionKeys.contains(keyCode) }
}

/// Pure state machine for modifier-only hold-to-talk chords (e.g. `⌃⌥`).
/// Tracks active modifier flags and non-modifier key interrupts so holding the
/// exact chord fires `.down` once, releasing any chord modifier fires `.up`,
/// extra modifiers (like `⌘` in `⌃⌥⌘`) never falsely trigger, and a non-modifier
/// keyDown within `keyInterruptWindow` (e.g. `⌃⌥←` window snapping) cancels cleanly.
public struct ModifierChordDetector: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        case down
        case up
        case cancel
    }

    public let chord: Set<Shortcut.Modifier>
    public let keyInterruptWindow: TimeInterval
    public private(set) var isHeld: Bool = false
    private var heldSince: TimeInterval?
    private var suppressed: Bool = false

    public init(chord: Set<Shortcut.Modifier>, keyInterruptWindow: TimeInterval = 0.12) {
        self.chord = chord
        self.keyInterruptWindow = keyInterruptWindow
    }

    /// Convenience overload accepting raw `NSEvent.ModifierFlags` / `CGEventFlags` bits
    /// (automatically ignores capsLock, numericPad, and function flags).
    public mutating func flagsChanged(rawFlags: UInt64, at now: TimeInterval = 0) -> Action {
        flagsChanged(Shortcut.modifiers(fromFlags: rawFlags), at: now)
    }

    public mutating func flagsChanged(_ active: Set<Shortcut.Modifier>, at now: TimeInterval = 0) -> Action {
        guard !chord.isEmpty else { return .none }
        let extras = active.subtracting(chord)

        if isHeld {
            if active == chord {
                return .none
            }
            let elapsed = heldSince.map { max(0, now - $0) } ?? keyInterruptWindow
            isHeld = false
            heldSince = nil
            if !extras.isEmpty {
                suppressed = true
                return elapsed <= keyInterruptWindow ? .cancel : .up
            }
            return .up
        }

        if !extras.isEmpty {
            if chord.isSubset(of: active) || !active.isDisjoint(with: chord) {
                suppressed = true
            }
            return .none
        }

        if suppressed {
            if !chord.isSubset(of: active) {
                suppressed = false
            }
            return .none
        }

        if active == chord {
            isHeld = true
            heldSince = now
            return .down
        }

        return .none
    }

    /// Called when a non-modifier keyDown arrives. If the chord was just pressed
    /// within `keyInterruptWindow`, cancels it so shortcuts like `⌃⌥←` never trigger talk.
    public mutating func nonModifierKeyDown(at now: TimeInterval = 0) -> Action {
        guard isHeld else { return .none }
        let elapsed = heldSince.map { max(0, now - $0) } ?? keyInterruptWindow
        guard elapsed <= keyInterruptWindow else { return .none }
        isHeld = false
        heldSince = nil
        suppressed = true
        return .cancel
    }

    public mutating func reset() {
        isHeld = false
        heldSince = nil
        suppressed = false
    }
}

/// What macOS itself holds on this Mac. With more than one keyboard input
/// source, macOS switches the source on ⌃Space (and ⌃⌥Space). `⌃⌥` alone
/// never clashes with macOS input-source switching.
public enum SystemShortcuts {
    /// Legacy fallback talk shortcut (`⌃⇧Space`) used when ⌃Space was the default.
    public static let fallbackTalk = Shortcut(keyCode: 49, modifiers: [.control, .shift])

    /// The default talk shortcut (`⌃⌥`), which does not clash with macOS's
    /// `⌃Space` or `⌃⌥Space` input-source shortcuts.
    public static var talkDefault: Shortcut { Shortcut.defaultTalk }

    /// The enabled input-source shortcuts, from `AppleSymbolicHotKeys` in
    /// `com.apple.symbolichotkeys` (60 = previous source, 61 = next source).
    /// A Mac that never changed them has no entry: the macOS defaults apply.
    public static func inputSourceShortcuts(symbolicHotKeys: [String: Any]?) -> [Shortcut] {
        let defaults: [(id: String, shortcut: Shortcut)] = [
            ("60", Shortcut(keyCode: 49, modifiers: [.control])),
            ("61", Shortcut(keyCode: 49, modifiers: [.control, .option])),
        ]
        var out: [Shortcut] = []
        for d in defaults {
            guard let entry = symbolicHotKeys?[d.id] as? [String: Any] else {
                out.append(d.shortcut)
                continue
            }
            guard (entry["enabled"] as? NSNumber)?.boolValue ?? false else { continue }
            let parameters = ((entry["value"] as? [String: Any])?["parameters"] as? [NSNumber]) ?? []
            guard parameters.count >= 3, let key = UInt16(exactly: parameters[1].intValue) else {
                out.append(d.shortcut)
                continue
            }
            out.append(Shortcut(keyCode: key, modifiers: Shortcut.modifiers(fromFlags: parameters[2].uint64Value)))
        }
        return out
    }

    /// Keyboard layouts and input methods among `AppleEnabledInputSources`
    /// (`com.apple.HIToolbox`); the emoji palette and press-and-hold do not count.
    public static func keyboardSources(_ enabled: [[String: Any]]?) -> Int {
        (enabled ?? []).filter { ($0["InputSourceKind"] as? String) != "Non Keyboard Input Method" }.count
    }

    /// True when macOS acts on `s` itself: it switches the input source.
    public static func holds(_ s: Shortcut, symbolicHotKeys: [String: Any]?, keyboardSources: Int) -> Bool {
        guard !s.isModifierOnly else { return false }
        return keyboardSources > 1 && inputSourceShortcuts(symbolicHotKeys: symbolicHotKeys).contains(s)
    }

    /// The talk shortcut for a user who never picked one: `⌃⌥` (`Shortcut.defaultTalk`),
    /// which never clashes with macOS's `⌃Space` or `⌃⌥Space` input-source shortcuts.
    public static func defaultTalk(symbolicHotKeys: [String: Any]?, keyboardSources: Int) -> Shortcut {
        holds(Shortcut.defaultTalk, symbolicHotKeys: symbolicHotKeys, keyboardSources: keyboardSources)
            ? fallbackTalk : Shortcut.defaultTalk
    }

    /// Shown in the popover if a saved shortcut was moved off a macOS input-source clash.
    public static func movedNote(from old: Shortcut = Shortcut.legacyDefaultTalk, to new: Shortcut = Shortcut.defaultTalk) -> String {
        "Your talk shortcut is now \(new.display). macOS uses \(old.display) to switch the keyboard input source on this Mac. Change it in Settings > Shortcuts."
    }

    /// Shown in Settings > Shortcuts and the popover when the chosen shortcut is one macOS holds.
    public static func note(_ s: Shortcut) -> String {
        "\(s.display) also switches the keyboard input source on this Mac. Pick another shortcut, for example \(Shortcut.defaultTalk.display)."
    }
}

/// "Is a key saved" answers, remembered for a few seconds. The popover asks
/// for every provider on each redraw while its model card shows, and each
/// answer is a Keychain query. `clear()` after a key is saved or removed.
/// Asked from more than one thread.
public final class KeyPresence {
    private let lock = NSLock()
    private var seen: [String: (saved: Bool, at: Date)] = [:]
    private let lookup: (String) -> Bool
    private let now: () -> Date
    public let ttl: TimeInterval

    public init(ttl: TimeInterval = 5, now: @escaping () -> Date = Date.init, lookup: @escaping (String) -> Bool) {
        self.ttl = ttl
        self.now = now
        self.lookup = lookup
    }

    public func has(_ account: String) -> Bool {
        let t = now()
        // Compare with `<` only: on the macOS 27.3 SDK `Date >=` is back-deployed and
        // weakly imported, and macOS 27.2 does not export it (#1167).
        if let hit = lock.withLock({ seen[account] }), t.timeIntervalSince(hit.at) < ttl, !(t < hit.at) { return hit.saved }
        let saved = lookup(account)
        lock.withLock { seen[account] = (saved, t) }
        return saved
    }

    public func clear() { lock.withLock { seen.removeAll() } }
}

/// Which talk and stop shortcuts are safe to use. A `blocking` conflict is
/// refused in Settings; a warning is shown but the shortcut is kept.
public enum ShortcutRules {
    public struct Conflict: Equatable, Sendable {
        public var message: String
        public var blocking: Bool
    }

    struct Known {
        var combo: String
        var name: String
        var blocking = true
    }

    /// Common macOS system and app shortcuts (US layout key codes).
    static let known: [Known] = [
        Known(combo: "cmd+space", name: "Spotlight"),
        Known(combo: "option+cmd+space", name: "Finder search"),
        Known(combo: "control+cmd+space", name: "Emoji & Symbols"),
        Known(combo: "cmd+tab", name: "the app switcher"),
        Known(combo: "shift+cmd+tab", name: "the app switcher"),
        Known(combo: "cmd+`", name: "switching windows"),
        Known(combo: "cmd+q", name: "Quit"),
        Known(combo: "shift+cmd+q", name: "Log Out"),
        Known(combo: "control+cmd+q", name: "Lock Screen"),
        Known(combo: "option+cmd+escape", name: "Force Quit"),
        Known(combo: "cmd+w", name: "Close Window"),
        Known(combo: "cmd+h", name: "Hide"),
        Known(combo: "option+cmd+h", name: "Hide Others"),
        Known(combo: "cmd+m", name: "Minimize"),
        Known(combo: "cmd+,", name: "Settings in every app"),
        Known(combo: "control+cmd+f", name: "Full Screen"),
        Known(combo: "cmd+c", name: "Copy"),
        Known(combo: "cmd+v", name: "Paste"),
        Known(combo: "cmd+x", name: "Cut"),
        Known(combo: "cmd+z", name: "Undo"),
        Known(combo: "shift+cmd+z", name: "Redo"),
        Known(combo: "cmd+a", name: "Select All"),
        Known(combo: "cmd+s", name: "Save"),
        Known(combo: "cmd+p", name: "Print"),
        Known(combo: "cmd+n", name: "New"),
        Known(combo: "cmd+o", name: "Open"),
        Known(combo: "cmd+f", name: "Find"),
        Known(combo: "cmd+t", name: "New Tab"),
        Known(combo: "shift+cmd+3", name: "Screenshot"),
        Known(combo: "shift+cmd+4", name: "Screenshot"),
        Known(combo: "shift+cmd+5", name: "Screenshot"),
        Known(combo: "shift+cmd+/", name: "Help"),
        Known(combo: "control+up", name: "Mission Control"),
        Known(combo: "control+down", name: "App Exposé"),
        Known(combo: "control+left", name: "switching Spaces"),
        Known(combo: "control+right", name: "switching Spaces"),
        Known(combo: "control+space", name: "Select the previous input source (only with more than one keyboard input source)", blocking: false),
        Known(combo: "control+option+space", name: "Select the next input source (only with more than one keyboard input source)", blocking: false),
    ]

    static let table: [Shortcut: Known] = {
        var t: [Shortcut: Known] = [:]
        for k in known { if let s = Shortcut(k.combo) { t[s] = k } }
        return t
    }()

    /// Nil when `s` is fine. `other` is the other xdive shortcut (talk vs stop).
    public static func conflict(_ s: Shortcut, other: Shortcut? = nil) -> Conflict? {
        if s.keyCode == Shortcut.escapeKeyCode {
            return Conflict(message: "Esc is kept for stopping: Esc twice always stops everything.", blocking: true)
        }
        if let other, other == s {
            return Conflict(message: "Talk and stop need different shortcuts.", blocking: true)
        }
        if s.isModifierOnly && s.modifiers.count < 2 {
            return Conflict(message: "Modifier-only shortcuts need at least two modifier keys (for example ⌃⌥).", blocking: true)
        }
        let strong = s.modifiers.subtracting([.shift])
        if strong.isEmpty && !s.isFunctionKey {
            return Conflict(message: "Add ⌃, ⌥ or ⌘ so normal typing never triggers it.", blocking: true)
        }
        if let k = table[s] {
            return Conflict(message: "\(s.display) is used by macOS for \(k.name).", blocking: k.blocking)
        }
        return nil
    }

    /// True when Settings may save `s`.
    public static func allowed(_ s: Shortcut, other: Shortcut? = nil) -> Bool {
        !(conflict(s, other: other)?.blocking ?? false)
    }

    /// The same rules against every other xdive shortcut (talk, stop, open).
    public static func conflict(_ s: Shortcut, others: [Shortcut]) -> Conflict? {
        if s.keyCode != Shortcut.escapeKeyCode, others.contains(s) {
            return Conflict(message: "\(s.display) is already a xdive shortcut. Each one needs its own keys.", blocking: true)
        }
        return conflict(s, other: nil)
    }

    public static func allowed(_ s: Shortcut, others: [Shortcut]) -> Bool {
        !(conflict(s, others: others)?.blocking ?? false)
    }
}
