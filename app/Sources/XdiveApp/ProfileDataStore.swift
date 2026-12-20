import Foundation
import SwiftUI

// MARK: - Thin Open-DATA JSON Models (ZERO closed enums, ZERO business logic)

/// One open Party presence mode option loaded from DATA (`tools/share-anything/read-data/party-policies.json`
/// or backend `party_status`, falling back to open JSON defaults).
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

struct PartyPresenceDocument: Codable, Equatable, Sendable {
    var mode: String
    var effective_mode: String?
    var dnd_active: Bool
    var room_label: String?
    var updated_at: String?

    init(
        mode: String = "knock",
        effective_mode: String? = nil,
        dnd_active: Bool = false,
        room_label: String? = nil,
        updated_at: String? = nil
    ) {
        self.mode = mode
        self.effective_mode = effective_mode
        self.dnd_active = dnd_active
        self.room_label = room_label
        self.updated_at = updated_at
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

    static let starterBindings: [ProfileTriggerBinding] = [
        ProfileTriggerBinding(
            id: "starter-undock",
            label: "Float popover",
            modality: "voice_phrase",
            match_key: "undock",
            operation: "undock",
            enabled: true,
            custom: false
        ),
        ProfileTriggerBinding(
            id: "starter-dock",
            label: "Dock popover to menu bar",
            modality: "voice_phrase",
            match_key: "dock",
            operation: "dock",
            enabled: true,
            custom: false
        ),
        ProfileTriggerBinding(
            id: "starter-show-everyone",
            label: "Open all actor surfaces",
            modality: "voice_phrase",
            match_key: "show everyone",
            operation: "show_everyone",
            enabled: true,
            custom: false
        ),
        ProfileTriggerBinding(
            id: "starter-quiet-mode",
            label: "Lock party & mute chimes",
            modality: "voice_phrase",
            match_key: "quiet mode",
            operation: "party_set_mode:lock",
            enabled: true,
            custom: false
        ),
    ]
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
    var tool_id: String       // e.g. "shell", "browser", "email_send", "payments", "screen_drop", or any custom tool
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

    static let starterRules: [ToolGateRuleItem] = [
        ToolGateRuleItem(id: "gate-read-files", actor_scope: "*", tool_id: "files_read", label: "Read files & inspect", decision: decisionAuto),
        ToolGateRuleItem(id: "gate-shell", actor_scope: "*", tool_id: "shell_exec", label: "Run shell commands", decision: decisionAsk),
        ToolGateRuleItem(id: "gate-messages", actor_scope: "*", tool_id: "message_send", label: "Send emails & messages", decision: decisionAsk),
        ToolGateRuleItem(id: "gate-payments", actor_scope: "*", tool_id: "payments", label: "Purchases & billing", decision: decisionOff),
        ToolGateRuleItem(id: "gate-screen-drop", actor_scope: "*", tool_id: "screen_drop", label: "Drop notes on screen", decision: decisionAuto),
    ]
}

struct SpendCapConfig: Codable, Equatable, Sendable {
    var enabled: Bool
    var daily_usd: Double
    var weekly_usd: Double
    var monthly_usd: Double
    var currency: String

    enum CodingKeys: String, CodingKey {
        case enabled, daily_usd, weekly_usd, monthly_usd, currency
    }

    init(enabled: Bool = true, daily_usd: Double = 10, weekly_usd: Double = 40, monthly_usd: Double = 120, currency: String = "USD") {
        self.enabled = enabled
        self.daily_usd = max(0, daily_usd)
        self.weekly_usd = max(0, weekly_usd)
        self.monthly_usd = max(0, monthly_usd)
        self.currency = currency
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.daily_usd = max(0, try c.decodeIfPresent(Double.self, forKey: .daily_usd) ?? 10)
        self.weekly_usd = max(0, try c.decodeIfPresent(Double.self, forKey: .weekly_usd) ?? 40)
        self.monthly_usd = max(0, try c.decodeIfPresent(Double.self, forKey: .monthly_usd) ?? 120)
        self.currency = try c.decodeIfPresent(String.self, forKey: .currency) ?? "USD"
    }
}

struct PermissionsAndSpendDocument: Codable, Equatable, Sendable {
    var rules: [ToolGateRuleItem]
    var spend_caps: SpendCapConfig

    static let starter = PermissionsAndSpendDocument(
        rules: ToolGateRuleItem.starterRules,
        spend_caps: SpendCapConfig()
    )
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
    @Published var dndActive: Bool = false
    @Published var roomLabel: String?
    @Published var statusNote: String?

    let fileURL: URL
    private let transport: ControlTransport

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/party-state.json")
    }

    init(
        fileURL: URL = PartyPresenceController.defaultFileURL,
        transport: @escaping ControlTransport
    ) {
        self.fileURL = fileURL
        self.transport = transport
        let modes = Self.loadModeDescriptors()
        self.availableModes = modes
        let saved = Self.loadDocument(from: fileURL) ?? PartyPresenceDocument()
        self.mode = saved.mode
        self.effectiveMode = saved.effective_mode ?? saved.mode
        self.dndActive = saved.dnd_active
        self.roomLabel = saved.room_label
    }

    var currentDescriptor: PartyModeDescriptor {
        availableModes.first(where: { $0.id == mode })
            ?? PartyModeDescriptor(id: mode, label: mode.capitalized, symbol: "person.2", summary: "")
    }

    func refresh() async {
        do {
            let reply = try await transport(["op": "party_status"])
            applyReply(reply)
            statusNote = nil
        } catch {
            // Graceful fallback when backend has not restarted with party_status yet.
            if let saved = Self.loadDocument(from: fileURL) {
                mode = saved.mode
                effectiveMode = saved.effective_mode ?? saved.mode
                dndActive = saved.dnd_active
                roomLabel = saved.room_label
            }
        }
    }

    func setMode(_ nextMode: String) async {
        let cleaned = nextMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return }
        mode = cleaned
        if !dndActive { effectiveMode = cleaned }
        persistLocal()
        do {
            let reply = try await transport(["op": "party_set_mode", "mode": cleaned])
            applyReply(reply)
            statusNote = nil
        } catch {
            // Graceful local persistence fallback if backend returns unknown op before restart.
            statusNote = "Saved locally"
        }
    }

    private func applyReply(_ reply: [String: Any]) {
        if let m = (reply["mode"] as? String) ?? (reply["presence_mode"] as? String), !m.isEmpty {
            mode = m.lowercased()
        }
        if let eff = reply["effective_mode"] as? String, !eff.isEmpty {
            effectiveMode = eff.lowercased()
        } else {
            effectiveMode = mode
        }
        if let dnd = reply["dnd_active"] as? Bool {
            dndActive = dnd
        }
        if let label = reply["room_label"] as? String, !label.isEmpty {
            roomLabel = label
        }
        if let rawModes = reply["modes"] as? [[String: Any]], !rawModes.isEmpty {
            let parsed: [PartyModeDescriptor] = rawModes.compactMap { row in
                guard let id = row["id"] as? String, !id.isEmpty else { return nil }
                return PartyModeDescriptor(
                    id: id,
                    label: (row["label"] as? String) ?? id.capitalized,
                    symbol: (row["symbol"] as? String) ?? "circle.fill",
                    summary: (row["summary"] as? String) ?? (row["description"] as? String) ?? ""
                )
            }
            if !parsed.isEmpty {
                availableModes = parsed
            }
        }
        persistLocal()
    }

    private func persistLocal() {
        let doc = PartyPresenceDocument(
            mode: mode,
            effective_mode: effectiveMode,
            dnd_active: dndActive,
            room_label: roomLabel,
            updated_at: ISO8601DateFormatter().string(from: Date())
        )
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func loadDocument(from url: URL) -> PartyPresenceDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PartyPresenceDocument.self, from: data)
    }

    private static func loadModeDescriptors() -> [PartyModeDescriptor] {
        guard let data = OpenToolDataLocator.discoverJSON(relativePath: "tools/share-anything/read-data/party-policies.json"),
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
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var bindings: [ProfileTriggerBinding]
    @Published var statusNote: String?

    let fileURL: URL
    private let transport: ControlTransport

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/profile-triggers.json")
    }

    init(
        fileURL: URL = ProfileTriggersStore.defaultFileURL,
        transport: @escaping ControlTransport
    ) {
        self.fileURL = fileURL
        self.transport = transport
        self.bindings = Self.load(from: fileURL) ?? ProfileTriggerBinding.starterBindings
    }

    func refresh() async {
        do {
            let reply = try await transport(["op": "profile_get"])
            if let profile = reply["profile"] as? [String: Any],
               let raw = profile["trigger_bindings"] ?? profile["triggers"],
               let data = try? JSONSerialization.data(withJSONObject: raw),
               let decoded = try? JSONDecoder().decode([ProfileTriggerBinding].self, from: data),
               !decoded.isEmpty {
                bindings = decoded
                saveLocal()
            }
        } catch {
            // Keep local JSON data intact if brain offline or op unsupported.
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
        bindings.append(item)
        saveAndSync()
    }

    func update(_ item: ProfileTriggerBinding) {
        guard let idx = bindings.firstIndex(where: { $0.id == item.id }) else { return }
        bindings[idx] = item
        saveAndSync()
    }

    func setEnabled(_ id: String, enabled: Bool) {
        guard let idx = bindings.firstIndex(where: { $0.id == id }) else { return }
        bindings[idx].enabled = enabled
        saveAndSync()
    }

    func remove(id: String) {
        bindings.removeAll { $0.id == id }
        saveAndSync()
    }

    private func saveAndSync() {
        saveLocal()
        let snapshot = bindings
        Task {
            guard let data = try? JSONEncoder().encode(snapshot),
                  let raw = try? JSONSerialization.jsonObject(with: data) else { return }
            _ = try? await transport([
                "op": "profile_set_triggers",
                "trigger_bindings": raw,
            ])
        }
    }

    private func saveLocal() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(bindings) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func load(from url: URL) -> [ProfileTriggerBinding]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([ProfileTriggerBinding].self, from: data)
    }
}

// MARK: - Chimes & Schedules Store

@MainActor
final class ChimesAndSchedulesStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var chimes: [ChimeRuleItem]
    @Published var schedules: [AvailabilityScheduleWindow]

    let fileURL: URL
    private let transport: ControlTransport

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/chimes-schedules.json")
    }

    init(
        fileURL: URL = ChimesAndSchedulesStore.defaultFileURL,
        transport: @escaping ControlTransport
    ) {
        self.fileURL = fileURL
        self.transport = transport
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
        saveAndSync()
    }

    func updateChime(_ item: ChimeRuleItem) {
        guard let idx = chimes.firstIndex(where: { $0.id == item.id }) else { return }
        chimes[idx] = item
        saveAndSync()
    }

    func removeChime(id: String) {
        chimes.removeAll { $0.id == id }
        saveAndSync()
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
        saveAndSync()
    }

    func updateSchedule(_ item: AvailabilityScheduleWindow) {
        guard let idx = schedules.firstIndex(where: { $0.id == item.id }) else { return }
        schedules[idx] = item
        saveAndSync()
    }

    func removeSchedule(id: String) {
        schedules.removeAll { $0.id == id }
        saveAndSync()
    }

    private func saveAndSync() {
        let doc = ChimesAndSchedulesDocument(chimes: chimes, schedules: schedules)
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
        Task {
            if let chimeData = try? JSONEncoder().encode(doc.chimes),
               let rawChimes = try? JSONSerialization.jsonObject(with: chimeData) {
                _ = try? await transport(["op": "profile_set_chimes", "chimes": rawChimes])
            }
            if let schedData = try? JSONEncoder().encode(doc.schedules),
               let rawScheds = try? JSONSerialization.jsonObject(with: schedData) {
                _ = try? await transport(["op": "profile_set_schedules", "schedules": rawScheds])
            }
        }
    }

    private static func load(from url: URL) -> ChimesAndSchedulesDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ChimesAndSchedulesDocument.self, from: data)
    }
}

// MARK: - Permissions & Spend (3-State Gate) Store

@MainActor
final class PermissionsAndSpendStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var rules: [ToolGateRuleItem]
    @Published var spendCaps: SpendCapConfig

    let fileURL: URL
    private let transport: ControlTransport

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/action-gate-rules.json")
    }

    init(
        fileURL: URL = PermissionsAndSpendStore.defaultFileURL,
        transport: @escaping ControlTransport
    ) {
        self.fileURL = fileURL
        self.transport = transport
        let loaded = Self.load(from: fileURL) ?? .starter
        self.rules = loaded.rules
        self.spendCaps = loaded.spend_caps
    }

    func setDecision(ruleID: String, decision: String) {
        let cleaned = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty, let idx = rules.firstIndex(where: { $0.id == ruleID }) else { return }
        rules[idx].decision = cleaned
        saveAndSync()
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
        saveAndSync()
    }

    func removeRule(id: String) {
        rules.removeAll { $0.id == id }
        saveAndSync()
    }

    func setSpendCapsEnabled(_ enabled: Bool) {
        spendCaps = SpendCapConfig(
            enabled: enabled,
            daily_usd: spendCaps.daily_usd,
            weekly_usd: spendCaps.weekly_usd,
            monthly_usd: spendCaps.monthly_usd,
            currency: spendCaps.currency
        )
        saveAndSync()
    }

    func updateSpendCaps(daily: Double, weekly: Double, monthly: Double, enabled: Bool? = nil) {
        spendCaps = SpendCapConfig(
            enabled: enabled ?? spendCaps.enabled,
            daily_usd: max(0, daily),
            weekly_usd: max(0, weekly),
            monthly_usd: max(0, monthly),
            currency: spendCaps.currency
        )
        saveAndSync()
    }

    private func saveAndSync() {
        let doc = PermissionsAndSpendDocument(rules: rules, spend_caps: spendCaps)
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
        Task {
            guard let data = try? JSONEncoder().encode(doc),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            var payload = raw
            payload["op"] = "action_gate_set_rules"
            _ = try? await transport(payload)
        }
    }

    private static func load(from url: URL) -> PermissionsAndSpendDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PermissionsAndSpendDocument.self, from: data)
    }
}

// MARK: - DATA-Driven Capabilities Store (Voice Transports, Nuance Scorers & 3-Tier FTS5 Memory)

struct VoiceTransportAdapterOption: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let isLocal: Bool
    let duplex: Bool
}

struct NuanceScorerDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let kind: String
    let description: String
    let defaultEnabled: Bool
    let timeoutMs: Int
}

struct CapabilitiesSettingsDocument: Codable, Equatable, Sendable {
    var voice_transport_mode: String
    var livestream_camera_quiet_mode: Bool
    var enabled_nuance_scorers: [String: Bool]
    var long_horizon_fts5_enabled: Bool
    var remember_quiet_turns: Bool

    init(
        voice_transport_mode: String = "auto",
        livestream_camera_quiet_mode: Bool = true,
        enabled_nuance_scorers: [String: Bool] = [:],
        long_horizon_fts5_enabled: Bool = true,
        remember_quiet_turns: Bool = true
    ) {
        self.voice_transport_mode = voice_transport_mode
        self.livestream_camera_quiet_mode = livestream_camera_quiet_mode
        self.enabled_nuance_scorers = enabled_nuance_scorers
        self.long_horizon_fts5_enabled = long_horizon_fts5_enabled
        self.remember_quiet_turns = remember_quiet_turns
    }
}

@MainActor
final class CapabilitiesSettingsStore: ObservableObject {
    typealias ControlTransport = @Sendable ([String: Any]) async throws -> [String: Any]

    @Published var transportAdapters: [VoiceTransportAdapterOption]
    @Published var nuanceScorers: [NuanceScorerDescriptor]
    @Published var selectedTransportMode: String
    @Published var livestreamCameraQuietMode: Bool
    @Published var enabledScorers: [String: Bool]
    @Published var longHorizonFTS5Enabled: Bool
    @Published var rememberQuietTurns: Bool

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

        let adapters = Self.loadTransportAdapters()
        let scorers = Self.loadNuanceScorers()
        self.transportAdapters = adapters
        self.nuanceScorers = scorers

        let saved = Self.loadDocument(from: fileURL) ?? CapabilitiesSettingsDocument()
        self.selectedTransportMode = saved.voice_transport_mode.isEmpty ? "auto" : saved.voice_transport_mode
        self.livestreamCameraQuietMode = saved.livestream_camera_quiet_mode

        var mergedScorers: [String: Bool] = [:]
        for s in scorers {
            mergedScorers[s.id] = saved.enabled_nuance_scorers[s.id] ?? s.defaultEnabled
        }
        self.enabledScorers = mergedScorers
        self.longHorizonFTS5Enabled = saved.long_horizon_fts5_enabled
        self.rememberQuietTurns = saved.remember_quiet_turns
    }

    func setTransportMode(_ mode: String) {
        let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        selectedTransportMode = clean
        saveAndSync()
    }

    func setLivestreamQuietMode(_ enabled: Bool) {
        livestreamCameraQuietMode = enabled
        saveAndSync()
    }

    func isScorerEnabled(_ id: String) -> Bool {
        enabledScorers[id] ?? nuanceScorers.first(where: { $0.id == id })?.defaultEnabled ?? false
    }

    func setScorer(_ id: String, enabled: Bool) {
        enabledScorers[id] = enabled
        saveAndSync()
    }

    func setLongHorizonFTS5(_ enabled: Bool) {
        longHorizonFTS5Enabled = enabled
        saveAndSync()
    }

    func setRememberQuietTurns(_ enabled: Bool) {
        rememberQuietTurns = enabled
        saveAndSync()
    }

    var activeScorerCount: Int {
        nuanceScorers.filter { isScorerEnabled($0.id) }.count
    }

    private func saveAndSync() {
        let doc = CapabilitiesSettingsDocument(
            voice_transport_mode: selectedTransportMode,
            livestream_camera_quiet_mode: livestreamCameraQuietMode,
            enabled_nuance_scorers: enabledScorers,
            long_horizon_fts5_enabled: longHorizonFTS5Enabled,
            remember_quiet_turns: rememberQuietTurns
        )
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
        if let transport {
            Task {
                _ = try? await transport([
                    "op": "capabilities_set_preferences",
                    "voice_transport_mode": doc.voice_transport_mode,
                    "livestream_camera_quiet_mode": doc.livestream_camera_quiet_mode,
                    "enabled_nuance_scorers": doc.enabled_nuance_scorers,
                    "long_horizon_fts5_enabled": doc.long_horizon_fts5_enabled,
                    "remember_quiet_turns": doc.remember_quiet_turns,
                ])
            }
        }
    }

    private static func loadDocument(from url: URL) -> CapabilitiesSettingsDocument? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CapabilitiesSettingsDocument.self, from: data)
    }

    static func loadTransportAdapters() -> [VoiceTransportAdapterOption] {
        var options: [VoiceTransportAdapterOption] = [
            VoiceTransportAdapterOption(
                id: "auto",
                label: "Automatic",
                description: "Picks cascaded duplex locally or native realtime when cloud live is active.",
                isLocal: true,
                duplex: true
            ),
        ]
        guard let data = OpenToolDataLocator.discoverJSON(relativePath: "tools/talk-to-my-ais-by-voice/read-data/transport-adapters.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let adapters = root["adapters"] as? [String: [String: Any]] else {
            options.append(contentsOf: [
                VoiceTransportAdapterOption(id: "cascaded_duplex", label: "Cascaded duplex", description: "Local full-duplex voice pipeline (VAD + local STT/TTS).", isLocal: true, duplex: true),
                VoiceTransportAdapterOption(id: "realtime_native", label: "Realtime native", description: "Bidirectional provider Live WebSocket transport.", isLocal: false, duplex: true),
                VoiceTransportAdapterOption(id: "turn_based", label: "Turn-based", description: "Push-to-talk discrete turns.", isLocal: true, duplex: false),
            ])
            return options
        }

        let preferredOrder = [
            "cascaded_duplex",
            "duplex_cascade",
            "realtime_native",
            "turn_based",
            "amphion_live",
            "gander",
            "gpt_live",
            "gemini_live_duplex",
        ]
        var decoded: [VoiceTransportAdapterOption] = []
        for (id, row) in adapters {
            if let enabled = row["enabled"] as? Bool, !enabled { continue }
            let friendlyLabel = id
                .replacingOccurrences(of: "_", with: " ")
                .split(separator: " ")
                .map { token -> String in
                    let low = token.lowercased()
                    if low == "gpt" { return "GPT" }
                    return token.prefix(1).uppercased() + token.dropFirst()
                }
                .joined(separator: " ")
            decoded.append(VoiceTransportAdapterOption(
                id: id,
                label: friendlyLabel,
                description: (row["description"] as? String) ?? "",
                isLocal: (row["local_voice"] as? Bool) ?? true,
                duplex: (row["duplex"] as? Bool) ?? true
            ))
        }
        decoded.sort { lhs, rhs in
            let li = preferredOrder.firstIndex(of: lhs.id) ?? Int.max
            let ri = preferredOrder.firstIndex(of: rhs.id) ?? Int.max
            if li != ri { return li < ri }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
        options.append(contentsOf: decoded)
        return options
    }

    static func loadNuanceScorers() -> [NuanceScorerDescriptor] {
        guard let data = OpenToolDataLocator.discoverJSON(relativePath: "tools/talk-to-my-ais-by-voice/read-data/live-desk.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scorersObj = root["nuance_scorers"] as? [String: Any],
              let chain = scorersObj["chain"] as? [[String: Any]] else {
            return fallbackNuanceScorers
        }
        let parsed: [NuanceScorerDescriptor] = chain.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            let kind = (row["kind"] as? String) ?? id
            let enabled = (row["enabled"] as? Bool) ?? false
            let timeout = (row["timeout_ms"] as? Int) ?? 50
            let (label, desc): (String, String) = {
                switch id {
                case "rules_fastpath":
                    return ("Livestream & gaze fast-path", "Stays quiet during OBS streams or camera monologues (<\(timeout) ms)")
                case "onnx_speaker_verify":
                    return ("Speaker verification (ONNX)", "Matches your enrolled voiceprint locally (\(timeout) ms budget)")
                case "http_or_local_classifier":
                    return ("Local intent classifier", "Scores addressed vs background speech locally (\(timeout) ms budget)")
                default:
                    let clean = id.replacingOccurrences(of: "_", with: " ").capitalized
                    return (clean, "Fail-closed nuance scorer (\(timeout) ms budget)")
                }
            }()
            return NuanceScorerDescriptor(
                id: id,
                label: label,
                kind: kind,
                description: desc,
                defaultEnabled: enabled,
                timeoutMs: timeout
            )
        }
        return parsed.isEmpty ? fallbackNuanceScorers : parsed
    }

    private static let fallbackNuanceScorers: [NuanceScorerDescriptor] = [
        NuanceScorerDescriptor(
            id: "rules_fastpath",
            label: "Livestream & gaze fast-path",
            kind: "rules_fastpath",
            description: "Stays quiet during OBS streams or camera monologues (<50 ms)",
            defaultEnabled: true,
            timeoutMs: 50
        ),
        NuanceScorerDescriptor(
            id: "onnx_speaker_verify",
            label: "Speaker verification (ONNX)",
            kind: "onnx_speaker_verify",
            description: "Matches your enrolled voiceprint locally (40 ms budget)",
            defaultEnabled: false,
            timeoutMs: 40
        ),
        NuanceScorerDescriptor(
            id: "http_or_local_classifier",
            label: "Local intent classifier",
            kind: "http_or_local_classifier",
            description: "Scores addressed vs background speech locally (80 ms budget)",
            defaultEnabled: false,
            timeoutMs: 80
        ),
    ]
}
