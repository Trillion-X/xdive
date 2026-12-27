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

/// Open `Trigger -> Operation` binding stored as pure JSON (infinite modalities & operations).
struct ProfileTriggerBinding: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var modality: String      // e.g. "voice_phrase", "silent_speech", "hand_gesture", "hotkey", "sound", or any custom string
    var match_key: String     // e.g. "undock", "dock", "show everyone", "quiet mode", "pinch"
    var operation: String     // e.g. "undock", "dock", "show_everyone", "party_set_mode:lock", or any custom op
    var enabled: Bool
    var custom: Bool

    init(
        id: String = UUID().uuidString,
        label: String,
        modality: String = "voice_phrase",
        match_key: String,
        operation: String,
        enabled: Bool = true,
        custom: Bool = true
    ) {
        self.id = id
        self.label = label
        self.modality = modality
        self.match_key = match_key
        self.operation = operation
        self.enabled = enabled
        self.custom = custom
    }

    var displayLabel: String {
        switch (id, label) {
        case ("starter-undock", "Float popover"), ("starter-dock", "Dock popover to menu bar"),
             ("starter-quiet-mode", "Lock party & mute chimes"):
            return TriggerAction.name(of: operation)
        default: return label
        }
    }

    /// The service runs these same rows until someone changes a trigger.
    static let starterBindings: [ProfileTriggerBinding] = ThemeTokens.loadBundledJSON(named: "starter-triggers")
        .flatMap { try? JSONDecoder().decode([ProfileTriggerBinding].self, from: $0) }?
        .filter { AIDesktops.areOn || $0.operation != "show_everyone" } ?? []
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

    /// The service uses the same starters until rules are saved (`crates/xdive-daemon/read-data/action-rules.json`).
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
            .appendingPathComponent(".xdive/profile-triggers.json")
    }

    init(fileURL: URL = ProfileTriggersStore.defaultFileURL) {
        self.fileURL = fileURL
        self.bindings = Self.load(from: fileURL) ?? ProfileTriggerBinding.starterBindings
        self.sounds = TriggerSound.known(in: fileURL.deletingLastPathComponent())
    }

    func readSounds() { sounds = TriggerSound.known(in: fileURL.deletingLastPathComponent()) }

    /// Every trigger that does something. A sound with an action of its own does it until the person says otherwise, so it's a row, too.
    var rows: [ProfileTriggerBinding] {
        bindings + sounds
            .filter { sound in !sound.action.isEmpty && !bindings.contains { $0.kind == .sound && $0.match_key.lowercased() == sound.id } }
            .map { ProfileTriggerBinding(id: "sound-\($0.id)", label: $0.name, modality: TriggerKind.sound.rawValue, match_key: $0.id, operation: $0.action, custom: false) }
    }

    /// One word, gesture or sound does one thing: this trigger takes the place of the one that had it.
    @discardableResult
    func keep(_ item: ProfileTriggerBinding) -> Bool {
        var bindings = self.bindings
        bindings.removeAll { $0.id != item.id && $0.kind == item.kind && $0.match_key.lowercased() == item.match_key.lowercased() }
        if let place = bindings.firstIndex(where: { $0.id == item.id }) { bindings[place] = item } else { bindings.append(item) }
        return save(bindings)
    }

    /// Told after every change, so a new hotkey works at once.
    var onChange: (() -> Void)?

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

    /// The service reads this same file. A failed write must not change the rows or register a shortcut.
    @discardableResult
    private func save(_ next: [ProfileTriggerBinding]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: fileURL, options: .atomic)
        } catch {
            problem = "That wasn't saved. Try again."
            return false
        }
        problem = nil
        bindings = next
        onChange?()
        return true
    }

    private static func load(from url: URL) -> [ProfileTriggerBinding]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        if let bindings = try? decoder.decode([ProfileTriggerBinding].self, from: data) { return bindings }
        // Until Dec 2026 the service wrapped the same list in its own request.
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

// MARK: - Voice Quiet Mode

@MainActor
final class CapabilitiesSettingsStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var livestreamCameraQuietMode: Bool

    /// What wasn't saved, in words for the person.
    @Published var problem: String?

    private let saves = SavesInOrder()

    let fileURL: URL
    var transport: ControlTransport?

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/capabilities-settings.json")
    }

    init(
        fileURL: URL = CapabilitiesSettingsStore.defaultFileURL,
        transport: ControlTransport? = nil
    ) {
        self.fileURL = fileURL
        self.transport = transport

        let saved = Self.saved(at: fileURL)
        livestreamCameraQuietMode = saved["livestream_camera_quiet_mode"] as? Bool ?? true
    }

    func setLivestreamQuietMode(_ enabled: Bool) {
        let before = livestreamCameraQuietMode
        livestreamCameraQuietMode = enabled
        problem = nil
        guard write() else { return putBack(before) }
        guard let transport else { return }
        saves.save(back: { [weak self] in self?.putBack(before) }) { [weak self] in
            guard let self else { return true }
            let answer = try? await transport(["op": "capabilities_set_preferences"].merging(self.settings) { _, new in new })
            return answer != nil && answer?["ok"] as? Bool != false
        }
    }

    private func putBack(_ before: Bool) {
        livestreamCameraQuietMode = before
        _ = write()
        problem = AppState.notSaved
    }

    private var settings: [String: Bool] {
        [
            "livestream_camera_quiet_mode": livestreamCameraQuietMode,
        ]
    }

    private func write() -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: Self.saved(at: fileURL).merging(settings) { _, new in new }, options: [.prettyPrinted, .sortedKeys])
                .write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// The service writes this file too: any setting can be missing, and others can be there.
    private static func saved(at url: URL) -> [String: Any] {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}
