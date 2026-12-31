import Combine
import Darwin
import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Thin Open-DATA JSON Models (ZERO closed enums, ZERO business logic)

/// One open Party presence mode option loaded from DATA (`party-policies.json`
/// bundled resource or backend `party_status`, falling back to open JSON defaults).
struct PartyModeDescriptor: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var symbol: String
    var summary: String

    static let defaultModes: [PartyModeDescriptor] = [
        PartyModeDescriptor(
            id: "open",
            label: "Open",
            symbol: "door.left.hand.open",
            summary: "Friends & teammates can join your screen or drop notes right in."
        ),
        PartyModeDescriptor(
            id: "knock",
            label: "Ask first",
            symbol: "hand.raised",
            summary: "Ask before anyone joins or drops onto your screen."
        ),
        PartyModeDescriptor(
            id: "lock",
            label: "Locked",
            symbol: "lock.fill",
            summary: "Quiet mode — incoming drops go straight to your inbox."
        ),
    ]

    /// Normalizes raw backend mode labels (`"Knock"`, `"Lock"`) to plain-English UI copy (`"Ask first"`, `"Locked"`).
    var plainLabel: String {
        switch id.lowercased() {
        case "open": return "Open"
        case "knock": return "Ask first"
        case "lock": return "Locked"
        default: return label
        }
    }
}

/// One operation call inside a trigger's `operations` array, preserving full typed JSON arguments.
struct TriggerOpCall: Codable, Equatable, Sendable {
    var op: String
    var args: [String: JSONValue]

    init(op: String, args: [String: JSONValue] = [:]) {
        self.op = op
        self.args = args
    }

    private enum CodingKeys: String, CodingKey {
        case op, args
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        op = try c.decode(String.self, forKey: .op)
        args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) ?? [:]
    }
}

/// Open `Trigger -> Operation` binding stored as pure JSON in `~/.xdive/triggers.json`
/// (infinite modalities & operations, zero baked-in starter phrases).
struct ProfileTriggerBinding: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var modality: String      // e.g. "voice_phrase", "silent_speech", "hand_gesture", "eye_gesture", "hotkey", "sound", "midi_cc", or any custom string
    var match_key: String     // e.g. any user word, sound id, gesture, hotkey, or custom sensor event key
    var operations: [TriggerOpCall]
    var enabled: Bool
    var custom: Bool
    var match_mode: String
    var locale: String?
    var require_speaker_match: Bool?

    /// Primary operation id (first entry of `operations`), preserving typed `args` and tail operations on edits.
    var operation: String {
        get { operations.first?.op ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if operations.count <= 1 {
                    operations = []
                } else {
                    operations.removeFirst()
                }
                return
            }
            if operations.isEmpty {
                operations = [TriggerOpCall(op: trimmed, args: TriggerAction.defaultArgs(for: trimmed))]
            } else if operations[0].op != trimmed {
                operations[0] = TriggerOpCall(op: trimmed, args: TriggerAction.defaultArgs(for: trimmed))
            }
        }
    }

    init(
        id: String = UUID().uuidString,
        label: String,
        modality: String = "voice_phrase",
        match_key: String,
        operation: String,
        args: [String: JSONValue]? = nil,
        enabled: Bool = true,
        custom: Bool = true,
        match_mode: String = "exact",
        locale: String? = nil,
        require_speaker_match: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.modality = modality
        self.match_key = match_key
        let cleanOp = operation.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanOp.isEmpty {
            self.operations = []
        } else {
            self.operations = [TriggerOpCall(op: cleanOp, args: args ?? TriggerAction.defaultArgs(for: cleanOp))]
        }
        self.enabled = enabled
        self.custom = custom
        self.match_mode = match_mode
        self.locale = locale
        self.require_speaker_match = require_speaker_match
    }

    init(
        id: String = UUID().uuidString,
        label: String,
        modality: String = "voice_phrase",
        match_key: String,
        operations: [TriggerOpCall],
        enabled: Bool = true,
        custom: Bool = true,
        match_mode: String = "exact",
        locale: String? = nil,
        require_speaker_match: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.modality = modality
        self.match_key = match_key
        self.operations = operations
        self.enabled = enabled
        self.custom = custom
        self.match_mode = match_mode
        self.locale = locale
        self.require_speaker_match = require_speaker_match
    }

    var displayLabel: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? match_key : trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, modality, match_key, operation, enabled, custom, match_mode, locale
        case match, operations, require_speaker_match
    }

    private struct WireMatch: Codable {
        var value: String
        var mode: String?
        var locale: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        modality = try c.decodeIfPresent(String.self, forKey: .modality) ?? "voice_phrase"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        custom = try c.decodeIfPresent(Bool.self, forKey: .custom) ?? true
        require_speaker_match = try c.decodeIfPresent(Bool.self, forKey: .require_speaker_match)
        if let wireMatch = try c.decodeIfPresent(WireMatch.self, forKey: .match) {
            match_key = wireMatch.value
            match_mode = wireMatch.mode ?? "exact"
            locale = wireMatch.locale
        } else {
            match_key = try c.decodeIfPresent(String.self, forKey: .match_key) ?? ""
            match_mode = try c.decodeIfPresent(String.self, forKey: .match_mode) ?? "exact"
            locale = try c.decodeIfPresent(String.self, forKey: .locale)
        }
        if let ops = try c.decodeIfPresent([TriggerOpCall].self, forKey: .operations) {
            operations = ops
        } else {
            let flatOp = (try c.decodeIfPresent(String.self, forKey: .operation) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            operations = flatOp.isEmpty ? [] : [TriggerOpCall(op: flatOp, args: TriggerAction.defaultArgs(for: flatOp))]
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(modality, forKey: .modality)
        let mode: String
        if !match_mode.isEmpty && match_mode != "exact" {
            mode = match_mode
        } else {
            switch modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "sound": mode = "template_id"
            case "hand_gesture", "eye_gesture", "hotkey": mode = "event_key"
            default: mode = "exact"
            }
        }
        try c.encode(WireMatch(value: match_key, mode: mode, locale: locale), forKey: .match)
        try c.encode(operations, forKey: .operations)
        let speakerMatch = require_speaker_match ?? (modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "voice_phrase")
        try c.encode(speakerMatch, forKey: .require_speaker_match)
        try c.encode(custom, forKey: .custom)
    }
}

/// Open N×N `(actor_scope × event_kind) -> sound` chime rule (zero closed enums).
struct ChimeRuleItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var event_kind: String    // e.g. "task_finished", "needs_approval", "party_knock", "locket_drop", or any custom string
    var actor_scope: String   // e.g. "*", "all", or specific actor ID/name
    var sound_mode: String    // e.g. "preconfigured", "custom_file", "silent", or any custom string
    var sound_asset: String   // e.g. "glass_soft", "marimba_done", "/path/to/chime.wav", or ""
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        event_kind: String,
        actor_scope: String = "*",
        sound_mode: String = "preconfigured",
        sound_asset: String = "glass_soft",
        enabled: Bool = true
    ) {
        self.id = id
        self.event_kind = event_kind
        self.actor_scope = actor_scope
        self.sound_mode = sound_mode
        self.sound_asset = sound_asset
        self.enabled = enabled
    }

    static let starterRules: [ChimeRuleItem] = [
        ChimeRuleItem(id: "chime-task-done", event_kind: "task_finished", actor_scope: "*", sound_mode: "preconfigured", sound_asset: "glass_soft", enabled: true),
        ChimeRuleItem(id: "chime-needs-you", event_kind: "needs_approval", actor_scope: "*", sound_mode: "preconfigured", sound_asset: "tink_clear", enabled: true),
        ChimeRuleItem(id: "chime-party-knock", event_kind: "party_knock", actor_scope: "*", sound_mode: "preconfigured", sound_asset: "wood_knock", enabled: true),
        ChimeRuleItem(id: "chime-drop", event_kind: "locket_drop", actor_scope: "*", sound_mode: "preconfigured", sound_asset: "drop_ping", enabled: true),
    ]
}

/// Open DND / out-of-office schedule window (infinite windows, pure DATA).
struct AvailabilityScheduleWindow: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var days: [String]        // e.g. ["mon","tue","wed","thu","fri"]
    var start_hhmm: String    // e.g. "22:00"
    var end_hhmm: String      // e.g. "08:00"
    var posture: String       // e.g. "dnd", "out_of_office", "lock", "focus" (open string)
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        label: String,
        days: [String] = ["mon", "tue", "wed", "thu", "fri"],
        start_hhmm: String = "22:00",
        end_hhmm: String = "08:00",
        posture: String = "dnd",
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.days = days
        self.start_hhmm = start_hhmm
        self.end_hhmm = end_hhmm
        self.posture = posture
        self.enabled = enabled
    }

    static let starterWindows: [AvailabilityScheduleWindow] = [
        AvailabilityScheduleWindow(
            id: "sched-night-dnd",
            label: "Quiet hours",
            days: ["mon", "tue", "wed", "thu", "fri", "sat", "sun"],
            start_hhmm: "22:00",
            end_hhmm: "08:00",
            posture: "dnd",
            enabled: false
        ),
        AvailabilityScheduleWindow(
            id: "sched-focus-block",
            label: "Deep work",
            days: ["mon", "tue", "wed", "thu", "fri"],
            start_hhmm: "09:00",
            end_hhmm: "11:30",
            posture: "lock",
            enabled: false
        ),
    ]
}

extension AvailabilityScheduleWindow {
    /// Minutes after midnight for "22:00", or nil.
    static func minutes(_ hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":").map { Int($0) }
        guard parts.count == 2, let hour = parts[0], let minute = parts[1],
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    var asksForQuiet: Bool {
        !["open", "available", "free", "knock", "ask", "request"].contains(posture.lowercased())
    }

    /// A window that runs past midnight belongs to the day it started.
    func isActive(at date: Date, calendar: Calendar) -> Bool {
        let now = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard enabled, let start = Self.minutes(start_hhmm), let end = Self.minutes(end_hhmm),
              let weekday = now.weekday, let hour = now.hour, let minute = now.minute else { return false }
        let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        let minutes = hour * 60 + minute
        let today = days.contains(names[weekday - 1])
        let yesterday = days.contains(names[(weekday + 5) % 7])
        return start < end
            ? today && minutes >= start && minutes < end
            : (today && minutes >= start) || (yesterday && minutes < end)
    }
}

struct ChimesAndSchedulesDocument: Codable, Equatable, Sendable {
    var chimes: [ChimeRuleItem]
    var schedules: [AvailabilityScheduleWindow]

    static let starter = ChimesAndSchedulesDocument(
        chimes: ChimeRuleItem.starterRules,
        schedules: AvailabilityScheduleWindow.starterWindows
    )
}

/// Open 3-state permission rule (`"auto" | "ask" | "off"`, stored as open strings — zero closed enums).
struct ToolGateRuleItem: Codable, Equatable, Identifiable, Sendable {
    static let decisionAuto = "auto"
    static let decisionAsk = "ask"
    static let decisionOff = "off"

    var id: String
    var actor_scope: String   // e.g. "*", "all", or specific actor name/ID
    var tool_id: String       // "payments", "message_send", or part of an app's name
    var label: String
    var decision: String      // "auto" | "ask" | "off" (open string)

    init(
        id: String = UUID().uuidString,
        actor_scope: String = "*",
        tool_id: String,
        label: String,
        decision: String = ToolGateRuleItem.decisionAsk
    ) {
        self.id = id
        self.actor_scope = actor_scope
        self.tool_id = tool_id
        self.label = label
        self.decision = decision
    }

    /// The service uses the same starters until rules are saved (`crates/xdive-service/read-data/action-rules.json`).
    static let starterRules: [ToolGateRuleItem] = [
        ToolGateRuleItem(id: "gate-payments", tool_id: "payments", label: "Purchases & billing", decision: decisionAsk),
        ToolGateRuleItem(id: "gate-messages", tool_id: "message_send", label: "Send emails & messages", decision: decisionAuto),
    ]

    /// Starters of older versions for things xdive never sees an AI do. They could not be enforced.
    static let retiredIDs: Set<String> = ["gate-read-files", "gate-shell", "gate-screen-drop"]
}

/// `~/.xdive/action-gate-rules.json`. The service reads it before each click or key press (`owner_rules.rs`).
struct ToolRulesDocument: Codable, Equatable, Sendable {
    var rules: [ToolGateRuleItem]
}

// MARK: - Tool DATA Discovery Helper

enum OpenToolDataLocator {
    static func discoverJSON(relativePath: String, startingFrom filePath: String? = nil) -> Data? {
        let fm = FileManager.default
        var roots: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            roots.append(resURL.appendingPathComponent("brain"))
            roots.append(resURL)
        }
        if let filePath {
            roots.append(URL(fileURLWithPath: filePath).deletingLastPathComponent())
        }
        #if DEBUG
        roots.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
        #endif
        roots.append(contentsOf: [
            URL(fileURLWithPath: fm.currentDirectoryPath),
            Bundle.main.bundleURL,
        ])
        for start in roots {
            var dir = start
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relativePath)
                if fm.fileExists(atPath: candidate.path), let data = try? Data(contentsOf: candidate) {
                    return data
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }
}

// MARK: - Party Presence Controller

@MainActor
final class PartyPresenceController: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var availableModes: [PartyModeDescriptor]
    @Published var mode: String
    @Published var effectiveMode: String
    @Published var statusNote: String?

    /// The owner's own room in the service.
    static let owner = "actor:local"
    private let transport: ControlTransport

    init(transport: @escaping ControlTransport) {
        self.transport = transport
        self.availableModes = Self.loadModeDescriptors()
        self.mode = "knock"
        self.effectiveMode = "knock"
    }

    var currentDescriptor: PartyModeDescriptor {
        availableModes.first(where: { $0.id == mode })
            ?? PartyModeDescriptor(id: mode, label: mode.capitalized, symbol: "person.2", summary: "")
    }

    func refresh() async {
        if let reply = try? await transport(["op": "party_status", "actor_id": Self.owner]) { apply(reply) }
    }

    func setMode(_ nextMode: String) async {
        let cleaned = nextMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return }
        let before = (mode, effectiveMode)
        mode = cleaned
        effectiveMode = cleaned
        let reply = try? await transport(["op": "party_set_mode", "actor_id": Self.owner, "mode": cleaned])
        if let reply, reply["ok"] as? Bool != false {
            apply(reply)
            statusNote = nil
        } else {
            (mode, effectiveMode) = before
            statusNote = AppState.noService
        }
    }

    private func apply(_ reply: [String: Any]) {
        if let posture = reply["configured_posture"] as? String, !posture.isEmpty { mode = posture }
        effectiveMode = (reply["effective_posture"] as? String) ?? mode
    }

    private static func loadModeDescriptors() -> [PartyModeDescriptor] {
        guard let data = ThemeTokens.loadBundledJSON(named: "party-policies"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return PartyModeDescriptor.defaultModes
        }
        if let rawModes = json["presence_modes"] as? [[String: Any]], !rawModes.isEmpty {
            let parsed: [PartyModeDescriptor] = rawModes.compactMap { row in
                guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                let fallback = PartyModeDescriptor.defaultModes.first(where: { $0.id == id })
                return PartyModeDescriptor(
                    id: id,
                    label: (row["label"] as? String) ?? fallback?.label ?? id.capitalized,
                    symbol: (row["symbol"] as? String) ?? fallback?.symbol ?? "circle.fill",
                    summary: (row["summary"] as? String) ?? (row["description"] as? String) ?? fallback?.summary ?? ""
                )
            }
            if !parsed.isEmpty { return parsed }
        }
        return PartyModeDescriptor.defaultModes
    }
}

// MARK: - Profile Triggers Store

@MainActor
final class ProfileTriggersStore: ObservableObject {
    @Published var problem: String?
    @Published private(set) var bindings: [ProfileTriggerBinding]
    @Published private(set) var sounds: [TriggerSound]

    let fileURL: URL

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/triggers.json")
    }

    init(fileURL: URL = ProfileTriggersStore.defaultFileURL) {
        self.fileURL = fileURL
        Self.migrateLegacyProfileTriggersIfNeeded(to: fileURL)
        self.bindings = Self.load(from: fileURL) ?? []
        self.sounds = TriggerSound.known(in: fileURL.deletingLastPathComponent())
    }

    func readSounds() { sounds = TriggerSound.known(in: fileURL.deletingLastPathComponent()) }

    /// Every trigger that does something. A sound with an action of its own does it until the person says otherwise, so it's a row, too.
    var rows: [ProfileTriggerBinding] {
        bindings + sounds
            .filter { sound in !sound.action.isEmpty && !bindings.contains { $0.normalizedModality == "sound" && $0.match_key.lowercased() == sound.id } }
            .map { ProfileTriggerBinding(id: "sound-\($0.id)", label: $0.name, modality: "sound", match_key: $0.id, operation: $0.action, custom: false) }
    }

    /// One word, gesture or sound does one thing: this trigger takes the place of the one that had it.
    @discardableResult
    func keep(_ item: ProfileTriggerBinding) -> Bool {
        var bindings = self.bindings
        bindings.removeAll { $0.id != item.id && $0.normalizedModality == item.normalizedModality && $0.match_key.lowercased() == item.match_key.lowercased() }
        if let place = bindings.firstIndex(where: { $0.id == item.id }) { bindings[place] = item } else { bindings.append(item) }
        return save(bindings)
    }

    /// Told after every change, so hotkeys and ResumeSpotter phrases update at once.
    var onChange: (() -> Void)?

    /// Spoken phrases explicitly bound to `unmute_mic` / `resume_mic` in `~/.xdive/triggers.json`.
    var resumePhrases: [String] {
        var out: [String] = []
        for item in bindings where item.enabled && item.normalizedModality == "voice_phrase" {
            let unmutes = item.operations.contains { call in
                ["unmute_mic", "resume_mic", "mic.unmute", "mic.resume"].contains(
                    call.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                )
            }
            let phrase = item.match_key.trimmingCharacters(in: .whitespacesAndNewlines)
            if unmutes, !phrase.isEmpty, !out.contains(where: { $0.caseInsensitiveCompare(phrase) == .orderedSame }) {
                out.append(phrase)
            }
        }
        return out
    }

    /// The shortcuts to listen for. A trigger can't take over one of xdive's own.
    func hotkeys(taken: [Shortcut]) -> [(shortcut: Shortcut, key: String)] {
        var used = Set(taken)
        return bindings.compactMap { item in
            guard item.enabled, item.modality.lowercased() == "hotkey", let shortcut = Shortcut(item.match_key.lowercased()),
                  used.insert(shortcut).inserted else { return nil }
            return (shortcut, item.match_key)
        }
    }

    func add(label: String, modality: String, matchKey: String, operation: String) {
        let cleanKey = matchKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOp = operation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty, !cleanOp.isEmpty else { return }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModality = modality.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ProfileTriggerBinding(
            id: "trigger-\(UUID().uuidString.prefix(8).lowercased())",
            label: cleanLabel.isEmpty ? cleanKey : cleanLabel,
            modality: cleanModality.isEmpty ? "voice_phrase" : cleanModality,
            match_key: cleanKey,
            operation: cleanOp,
            enabled: true,
            custom: true
        )
        keep(item)
    }

    /// What a hand gesture does; empty when nothing.
    func operation(forGesture id: String) -> String {
        bindings.first { $0.modality == "hand_gesture" && $0.match_key == id && $0.enabled }?.operation ?? ""
    }

    func setGesture(_ id: String, label: String, operation: String) {
        if operation.isEmpty {
            save(bindings.filter { !($0.modality == "hand_gesture" && $0.match_key == id) })
        } else {
            add(label: label, modality: "hand_gesture", matchKey: id, operation: operation)
        }
    }

    @discardableResult
    func remove(id: String) -> Bool {
        save(bindings.filter { $0.id != id })
    }

    private struct TriggersEnvelope: Codable {
        var schema_version: Int = 1
        var triggers: [ProfileTriggerBinding]
    }

    /// The service reads this same file (`~/.xdive/triggers.json`). A failed write must not change the rows or register a shortcut.
    @discardableResult
    private func save(_ next: [ProfileTriggerBinding]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(TriggersEnvelope(schema_version: 1, triggers: next)).write(to: fileURL, options: .atomic)
        } catch {
            problem = "That wasn't saved. Try again."
            return false
        }
        problem = nil
        bindings = next
        onChange?()
        return true
    }

    private static let untouchedLegacyStarterHashes: Set<UInt64> = [
        0xef7f890e4bf4af02,
        0xe961195d5ae69960,
        0x3349524ceabc8e99,
        0xb77319d493aa6b34,
        0xc3c527d1b9f7c730,
        0x9ccc836032bc8412,
    ]

    private static func fnv1a64(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return h
    }

    private static func isUntouchedLegacyStarter(_ row: ProfileTriggerBinding) -> Bool {
        guard !row.custom, row.id.hasPrefix("starter-") else { return false }
        guard row.operations.count <= 1 else { return false }
        if let first = row.operations.first, !first.args.isEmpty { return false }
        let fp = [
            row.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            row.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            row.modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            row.match_key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            row.operation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            row.enabled ? "true" : "false",
        ].joined(separator: "|")
        return untouchedLegacyStarterHashes.contains(fnv1a64(fp))
    }

    /// One-time lossless migration from legacy `~/.xdive/profile-triggers.json` into `~/.xdive/triggers.json`.
    /// - Aborts cleanly on malformed/unreadable legacy JSON without writing an empty `triggers.json`.
    /// - Drops ONLY unmodified legacy `"starter-*"` rows matching the original starter fingerprints.
    /// - Preserves ALL user custom triggers AND user-edited `"starter-*"` rows.
    private static func migrateLegacyProfileTriggersIfNeeded(to targetURL: URL) {
        let fm = FileManager.default
        guard targetURL.lastPathComponent == "triggers.json", !fm.fileExists(atPath: targetURL.path) else { return }
        let legacyURL = targetURL.deletingLastPathComponent().appendingPathComponent("profile-triggers.json")
        guard fm.fileExists(atPath: legacyURL.path), let legacyRows = load(from: legacyURL) else { return }
        let userRows: [ProfileTriggerBinding] = legacyRows.compactMap { row in
            if isUntouchedLegacyStarter(row) { return nil }
            var kept = row
            if kept.id.hasPrefix("starter-") { kept.custom = true }
            return kept
        }
        do {
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(TriggersEnvelope(schema_version: 1, triggers: userRows)).write(to: targetURL, options: .atomic)
            let backupURL = targetURL.deletingLastPathComponent().appendingPathComponent("profile-triggers.json.migrated")
            try? fm.moveItem(at: legacyURL, to: backupURL)
        } catch {
            // Non-fatal: leave legacy file untouched if migration write fails.
        }
    }

    private static func load(from url: URL) -> [ProfileTriggerBinding]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(TriggersEnvelope.self, from: data) { return envelope.triggers }
        if let bindings = try? decoder.decode([ProfileTriggerBinding].self, from: data) { return bindings }
        // Legacy wrapper format
        struct Wrapped: Decodable { var trigger_bindings: [ProfileTriggerBinding] }
        return (try? decoder.decode(Wrapped.self, from: data))?.trigger_bindings
    }
}

// MARK: - Chimes & Schedules Store

@MainActor
final class ChimesAndSchedulesStore: ObservableObject {
    @Published var chimes: [ChimeRuleItem]
    @Published var schedules: [AvailabilityScheduleWindow]

    let fileURL: URL

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/chimes-schedules.json")
    }

    init(fileURL: URL = ChimesAndSchedulesStore.defaultFileURL) {
        self.fileURL = fileURL
        let loaded = Self.load(from: fileURL) ?? .starter
        self.chimes = loaded.chimes
        self.schedules = loaded.schedules
    }

    func addChime(eventKind: String, actorScope: String, soundMode: String, soundAsset: String) {
        let cleanEvent = eventKind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty else { return }
        let cleanScope = actorScope.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMode = soundMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ChimeRuleItem(
            id: "chime-\(UUID().uuidString.prefix(8).lowercased())",
            event_kind: cleanEvent,
            actor_scope: cleanScope.isEmpty ? "*" : cleanScope,
            sound_mode: cleanMode.isEmpty ? "preconfigured" : cleanMode,
            sound_asset: soundAsset.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: true
        )
        chimes.append(item)
        save()
    }

    func updateChime(_ item: ChimeRuleItem) {
        guard let idx = chimes.firstIndex(where: { $0.id == item.id }) else { return }
        chimes[idx] = item
        save()
    }

    func removeChime(id: String) {
        chimes.removeAll { $0.id == id }
        save()
    }

    func addSchedule(label: String, days: [String], startHHMM: String, endHHMM: String, posture: String) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty else { return }
        let cleanStart = startHHMM.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEnd = endHHMM.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPosture = posture.trimmingCharacters(in: .whitespacesAndNewlines)
        let window = AvailabilityScheduleWindow(
            id: "sched-\(UUID().uuidString.prefix(8).lowercased())",
            label: cleanLabel,
            days: days.isEmpty ? ["mon", "tue", "wed", "thu", "fri"] : days,
            start_hhmm: cleanStart.isEmpty ? "22:00" : cleanStart,
            end_hhmm: cleanEnd.isEmpty ? "08:00" : cleanEnd,
            posture: cleanPosture.isEmpty ? "dnd" : cleanPosture,
            enabled: true
        )
        schedules.append(window)
        save()
    }

    func updateSchedule(_ item: AvailabilityScheduleWindow) {
        guard let idx = schedules.firstIndex(where: { $0.id == item.id }) else { return }
        schedules[idx] = item
        save()
    }

    func removeSchedule(id: String) {
        schedules.removeAll { $0.id == id }
        save()
    }

    /// The service reads the schedules from this same file.
    private func save() {
        let doc = ChimesAndSchedulesDocument(chimes: chimes, schedules: schedules)
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// True inside a schedule that asks for quiet. The service applies the same windows to the owner's room.
    func isQuiet(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        schedules.contains { $0.asksForQuiet && $0.isActive(at: date, calendar: calendar) }
    }

    /// "Build failed", "build_failed" and "build-failed" are the same event.
    private static func plain(_ name: String) -> String {
        name.lowercased().split { $0 == " " || $0 == "_" || $0 == "-" }.joined(separator: " ")
    }

    /// The chime chosen for an event: one for this actor first, then one for everyone. The newest wins.
    func chime(for event: SoundCueEventID, actor: [String] = []) -> ChimeRuleItem? {
        let forEvent = chimes.filter { [event.rawValue, event.chimeKind].map(Self.plain).contains(Self.plain($0.event_kind)) }
        let names = Set(actor.map { $0.lowercased() })
        return forEvent.last { names.contains($0.actor_scope.lowercased()) }
            ?? forEvent.last { ["*", "all"].contains($0.actor_scope.lowercased()) }
    }

    private static func load(from url: URL) -> ChimesAndSchedulesDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ChimesAndSchedulesDocument.self, from: data)
    }
}

// MARK: - Tool Rules Store

@MainActor
final class ToolRulesStore: ObservableObject {
    @Published var rules: [ToolGateRuleItem]

    let fileURL: URL

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/action-gate-rules.json")
    }

    init(fileURL: URL = ToolRulesStore.defaultFileURL) {
        self.fileURL = fileURL
        let saved = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(ToolRulesDocument.self, from: $0) }
        rules = saved?.rules.filter { !ToolGateRuleItem.retiredIDs.contains($0.id) } ?? ToolGateRuleItem.starterRules
    }

    func setDecision(ruleID: String, decision: String) {
        let cleaned = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty, let idx = rules.firstIndex(where: { $0.id == ruleID }) else { return }
        rules[idx].decision = cleaned
        save()
    }

    func addRule(actorScope: String, toolID: String, label: String, decision: String) {
        let cleanTool = toolID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTool.isEmpty else { return }
        let cleanScope = actorScope.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDecision = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let item = ToolGateRuleItem(
            id: "gate-\(UUID().uuidString.prefix(8).lowercased())",
            actor_scope: cleanScope.isEmpty ? "*" : cleanScope,
            tool_id: cleanTool,
            label: cleanLabel.isEmpty ? cleanTool : cleanLabel,
            decision: cleanDecision.isEmpty ? ToolGateRuleItem.decisionAsk : cleanDecision
        )
        rules.append(item)
        save()
    }

    func removeRule(id: String) {
        rules.removeAll { $0.id == id }
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(ToolRulesDocument(rules: rules)) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - Capabilities Preferences (Voice Quiet Mode & New-Chat Auto-Sort)

/// Who is allowed to sort new chats into folders (`new_ais_are_sorted_by` in `capabilities-settings.json`).
/// The person sets it, or an AI they let edit the list. The service refuses every other one.
enum NewAISortMode: Equatable, Hashable {
    case off
    case eachOwnProvider
    case onlyProgram(String)

    static let defaultOnlyProgram = "claude-code"

    static func fromJSON(_ raw: Any?) -> NewAISortMode {
        if let flag = raw as? Bool {
            return flag ? .eachOwnProvider : .off
        }
        if let named = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !named.isEmpty {
            return .onlyProgram(named)
        }
        return .off
    }

    var jsonValue: Any {
        switch self {
        case .off: return false
        case .eachOwnProvider: return true
        case .onlyProgram(let program):
            let trimmed = program.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? false : trimmed
        }
    }
}

@MainActor
final class CapabilitiesSettingsStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var livestreamCameraQuietMode: Bool
    @Published var aiDesktopsEnabled: Bool
    @Published var newAISortMode: NewAISortMode

    /// What wasn't saved, in words for the person.
    @Published var problem: String?

    private static let quietModeKey = "livestream_camera_quiet_mode"
    private let quietSaves = SavesInOrder()
    private static let sortModeKey = "new_ais_are_sorted_by"
    private let desktopsSaves = SavesInOrder()
    private let sortingSaves = SavesInOrder()
    private var changeObserver: AnyCancellable?

    let fileURL: URL
    var transport: ControlTransport?

    nonisolated static var defaultFileURL: URL {
        AIDesktops.defaultSettingsURL
    }

    init(
        fileURL: URL = CapabilitiesSettingsStore.defaultFileURL,
        transport: ControlTransport? = nil
    ) {
        self.fileURL = fileURL
        self.transport = transport

        let saved = try? Self.saved(at: fileURL)
        livestreamCameraQuietMode = AIDesktops.strictBool(saved?[Self.quietModeKey]) ?? true
        aiDesktopsEnabled = saved.map(AIDesktops.areOn(in:)) ?? false
        newAISortMode = NewAISortMode.fromJSON(saved?[Self.sortModeKey])

        changeObserver = NotificationCenter.default.publisher(for: AIDesktops.didChangeNotification)
            .sink { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let sender = notification.object as AnyObject?, sender === self { return }
                    if let url = notification.userInfo?["fileURL"] as? URL, url.standardizedFileURL != self.fileURL.standardizedFileURL {
                        return
                    }
                    self.reload(notifyChanges: false)
                }
            }
    }

    /// Reloads persisted preferences from disk so external changes are reflected without restarting.
    func reload() {
        reload(notifyChanges: true)
    }

    private func reload(notifyChanges: Bool) {
        let saved = try? Self.saved(at: fileURL)
        let quiet = AIDesktops.strictBool(saved?[Self.quietModeKey]) ?? true
        let desktops = saved.map(AIDesktops.areOn(in:)) ?? false
        if livestreamCameraQuietMode != quiet { livestreamCameraQuietMode = quiet }
        let sortMode = NewAISortMode.fromJSON(saved?[Self.sortModeKey])
        if newAISortMode != sortMode { newAISortMode = sortMode }
        if aiDesktopsEnabled != desktops {
            aiDesktopsEnabled = desktops
            if notifyChanges { postAIDesktopsChanged(desktops) }
        }
    }

    func setLivestreamQuietMode(_ enabled: Bool) {
        let before = livestreamCameraQuietMode
        guard save(patch: [Self.quietModeKey: enabled]) else { return }
        livestreamCameraQuietMode = enabled
        guard let transport else { return }
        quietSaves.save(back: { [weak self] in
            self?.putBackQuietMode(before)
        }) { [weak self] in
            guard let self else { return true }
            let answer = try? await transport([
                "op": "capabilities_set_preferences",
                Self.quietModeKey: self.livestreamCameraQuietMode,
            ])
            return answer != nil && answer?["ok"] as? Bool != false
        }
    }

    func setAIDesktopsEnabled(_ enabled: Bool) {
        let before = aiDesktopsEnabled
        guard save(patch: [AIDesktops.settingsKey: enabled]) else { return }
        aiDesktopsEnabled = enabled
        postAIDesktopsChanged(enabled)
        guard let transport else { return }
        desktopsSaves.save(back: { [weak self] in
            self?.putBackAIDesktops(before)
        }) { [weak self] in
            guard let self else { return true }
            let answer = try? await transport([
                "op": "capabilities_set_preferences",
                AIDesktops.settingsKey: self.aiDesktopsEnabled,
            ])
            return answer != nil && answer?["ok"] as? Bool != false
        }
    }

    func setNewAISortMode(_ mode: NewAISortMode) {
        let before = newAISortMode
        guard save(patch: [Self.sortModeKey: mode.jsonValue]) else { return }
        newAISortMode = mode
        guard let transport else { return }
        sortingSaves.save(back: { [weak self] in
            guard let self else { return }
            self.newAISortMode = before
            if self.save(patch: [Self.sortModeKey: before.jsonValue]) { self.problem = AppState.notSaved }
        }) { [weak self] in
            guard let self else { return true }
            let answer = try? await transport([
                "op": "capabilities_set_preferences",
                Self.sortModeKey: self.newAISortMode.jsonValue,
            ])
            return answer != nil && answer?["ok"] as? Bool != false
        }
    }

    private func putBackQuietMode(_ before: Bool) {
        livestreamCameraQuietMode = before
        if save(patch: [Self.quietModeKey: before]) { problem = AppState.notSaved }
    }

    private func putBackAIDesktops(_ before: Bool) {
        aiDesktopsEnabled = before
        if save(patch: [AIDesktops.settingsKey: before]) { problem = AppState.notSaved }
        postAIDesktopsChanged(before)
    }

    private func postAIDesktopsChanged(_ enabled: Bool) {
        NotificationCenter.default.post(
            name: AIDesktops.didChangeNotification,
            object: self,
            userInfo: ["enabled": enabled, "fileURL": fileURL]
        )
    }

    private static func withFileLock<T>(for url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockURL = url.appendingPathExtension("lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return try body()
    }

    private func save(patch: [String: Any]) -> Bool {
        do {
            try write(patch: patch)
            problem = nil
            return true
        } catch {
            problem = "Couldn't save settings. \(error.localizedDescription)"
            return false
        }
    }

    /// Reload under the daemon's lock so a patch preserves every other key.
    private func write(patch: [String: Any]) throws {
        try Self.withFileLock(for: fileURL) {
            let merged = try Self.saved(at: fileURL).merging(patch) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fileURL, options: .atomic)
        }
    }

    /// Only a genuinely missing file is safe to initialize when saving.
    private static func saved(at url: URL) throws -> [String: Any] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw CocoaError(.fileReadCorruptFile)
            }
            return [:]
        }
        guard let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return settings
    }
}
