import AppKit
import AVFoundation
import Foundation
import SwiftUI
import XdiveClient

// MARK: - Open-DATA Sound Cue Identifiers (Zero Closed Enums)

/// Open-DATA sound-cue event identifier backed by
/// `tools/capture-and-play-live-audio/read-data/sound-design-catalog.json` (`sound_cue_events`).
/// Any event ID declared in JSON or dropped into `~/.xdive/sounds/<event_id>.<ext>` works with
/// zero Swift recompilation.
struct SoundCueEventID: RawRepresentable, Hashable, Identifiable, Codable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    init(stringLiteral value: String) {
        self.rawValue = value
    }

    var id: String { rawValue }

    // Open convenience identifiers matching canonical catalog rows (never a closed enum).
    static let coordinatorReply = SoundCueEventID("coordinator.reply")
    static let coordinatorThinking = SoundCueEventID("coordinator.thinking")
    static let decisionNeedsYou = SoundCueEventID("decision.needs_you")
    static let agentFinished = SoundCueEventID("agent.finished")
    static let agentError = SoundCueEventID("agent.error")
    static let voiceSent = SoundCueEventID("voice.sent")
    static let stickerPlaced = SoundCueEventID("sticker.placed")
    static let handoffBetweenAIs = SoundCueEventID("handoff.between_ais")
    static let partyKnock = SoundCueEventID("party.knock")
    static let dropArrived = SoundCueEventID("drop.arrived")

    /// The name a chime rule gives this event.
    var chimeKind: String {
        switch self {
        case .agentFinished: return "task_finished"
        case .decisionNeedsYou: return "needs_approval"
        case .partyKnock: return "party_knock"
        case .dropArrived: return "locket_drop"
        default: return rawValue
        }
    }

    /// Dynamic list of catalog-declared sound cue event IDs.
    static var allCases: [SoundCueEventID] {
        SoundFeedbackCatalog.loadEvents().map { SoundCueEventID($0.id) }
    }

    var descriptor: SoundCueEventDescriptor {
        SoundFeedbackCatalog.eventDescriptor(for: rawValue)
    }

    var label: String { descriptor.label }
    var description: String { descriptor.description }
    var symbol: String { descriptor.symbol }
    var initialOverrideRule: SoundCuePlayRuleID? { descriptor.initialOverrideRule }

    /// Filename stems accepted inside `~/.xdive/sounds/` and custom packs.
    var candidateFileStems: [String] {
        var stems = [
            rawValue,
            rawValue.replacingOccurrences(of: ".", with: "_"),
            rawValue.replacingOccurrences(of: ".", with: "-"),
        ]
        if rawValue.contains("_") {
            stems.append(rawValue.replacingOccurrences(of: "_", with: "."))
            stems.append(rawValue.replacingOccurrences(of: "_", with: "-"))
        }
        var unique: [String] = []
        var seen = Set<String>()
        for stem in stems where seen.insert(stem).inserted {
            unique.append(stem)
        }
        return unique
    }
}

/// Source-compatibility alias so untouched callers referencing `SoundCueEvent` use open-DATA `SoundCueEventID`.
typealias SoundCueEvent = SoundCueEventID

/// Open-DATA context-aware play rule identifier backed by `context_play_rules` in
/// `tools/capture-and-play-live-audio/read-data/sound-design-catalog.json`.
struct SoundCuePlayRuleID: RawRepresentable, Hashable, Identifiable, Codable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    init(stringLiteral value: String) {
        self.rawValue = value
    }

    var id: String { rawValue }

    // Open convenience identifiers matching canonical `context_play_rules` rows.
    static let whenChatClosed = SoundCuePlayRuleID("when_chat_closed")
    static let whenChatOpen = SoundCuePlayRuleID("when_chat_open")
    static let always = SoundCuePlayRuleID("always")
    static let off = SoundCuePlayRuleID("off")

    static var allCases: [SoundCuePlayRuleID] {
        SoundFeedbackCatalog.loadPlayRules().map { SoundCuePlayRuleID($0.id) }
    }

    var descriptor: SoundCuePlayRuleDescriptor {
        SoundFeedbackCatalog.playRuleDescriptor(for: rawValue)
    }

    var label: String { descriptor.label }
    var shortLabel: String { descriptor.shortLabel }
    var subtitle: String { descriptor.description }
    var symbol: String { descriptor.symbol }
    var predicate: String { descriptor.predicate }
}

/// Source-compatibility alias so untouched callers referencing `SoundCuePlayRule` use open-DATA `SoundCuePlayRuleID`.
typealias SoundCuePlayRule = SoundCuePlayRuleID

/// Per-event rule selection allowing either inheritance from global default or an explicit open rule ID.
struct SoundCueEventRuleSelection: Hashable, Sendable {
    let explicitRule: SoundCuePlayRuleID?

    static let inheritGlobal = SoundCueEventRuleSelection(explicitRule: nil)

    static func explicit(_ rule: SoundCuePlayRuleID) -> SoundCueEventRuleSelection {
        SoundCueEventRuleSelection(explicitRule: rule)
    }
}

/// Snapshot of live UI & quiet-schedule state used to evaluate open-DATA context predicates.
struct SoundCueContext: Equatable, Sendable {
    var popoverIsOpen: Bool = false
    var coordinatorChatExpanded: Bool = false
    var deskWindowVisible: Bool = false
    var appIsActive: Bool = false
    var dndActive: Bool = false

    init(
        popoverIsOpen: Bool = false,
        coordinatorChatExpanded: Bool = false,
        deskWindowVisible: Bool = false,
        appIsActive: Bool = false,
        dndActive: Bool = false
    ) {
        self.popoverIsOpen = popoverIsOpen
        self.coordinatorChatExpanded = coordinatorChatExpanded
        self.deskWindowVisible = deskWindowVisible
        self.appIsActive = appIsActive
        self.dndActive = dndActive
    }

    /// True when the user is actively viewing Coordinator chat (inline popover chat or detached Desk window).
    var isChatOpen: Bool {
        (popoverIsOpen && coordinatorChatExpanded) || deskWindowVisible
    }

    /// Evaluates an open-DATA boolean predicate expression from `context_play_rules`
    /// (supports `||`, `&&`, `!`, `true`, `false`, `ui.chat_visible`, `ui.popover_open`,
    /// `ui.desk_visible`, `ui.app_active`, `schedule.dnd_active`).
    func evaluate(predicate raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // Split on logical OR (`||`)
        let orBranches = trimmed.components(separatedBy: "||")
        for branch in orBranches {
            // Split on logical AND (`&&`)
            let andTerms = branch.components(separatedBy: "&&")
            var allTrue = true
            for rawTerm in andTerms {
                if !evaluateAtom(rawTerm) {
                    allTrue = false
                    break
                }
            }
            if allTrue { return true }
        }
        return false
    }

    private func evaluateAtom(_ raw: String) -> Bool {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while token.hasPrefix("(") && token.hasSuffix(")") && token.count >= 2 {
            token = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var negated = false
        while token.hasPrefix("!") {
            negated.toggle()
            token = String(token.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let base: Bool
        switch token.lowercased() {
        case "true", "1":
            base = true
        case "false", "0":
            base = false
        case "ui.chat_visible":
            base = isChatOpen
        case "ui.popover_open":
            base = popoverIsOpen
        case "ui.desk_visible":
            base = deskWindowVisible
        case "ui.app_active":
            base = appIsActive
        case "schedule.dnd_active":
            base = dndActive
        default:
            base = false
        }
        return negated ? !base : base
    }
}

// MARK: - Unified Open-DATA Catalog Descriptors

struct ChimeNoteSpec: Decodable, Sendable, Equatable {
    let freq_hz: Double
    let freq_end_hz: Double?
    let start_ms: Double
    let duration_ms: Double
    let gain: Double
    let attack_ms: Double?
    let decay_ms: Double?
    let harmonics: [Harmonic]?

    struct Harmonic: Decodable, Sendable, Equatable {
        let ratio: Double
        let gain: Double
    }
}

struct ChimePresetDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let kind: String
    let notes: [ChimeNoteSpec]

    static func == (lhs: ChimePresetDescriptor, rhs: ChimePresetDescriptor) -> Bool {
        lhs.id == rhs.id && lhs.label == rhs.label && lhs.kind == rhs.kind
    }
}

struct SoundGeneratorDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let fallbackSound: String
}

struct DiscoveredSoundFile: Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let source: String
}

struct SoundCueEventDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let symbol: String
    let defaultRuleID: String
    let inheritGlobal: Bool
    let fallbackPreset: String
    let proceduralNotes: [ChimeNoteSpec]

    var eventID: SoundCueEventID { SoundCueEventID(id) }

    var initialOverrideRule: SoundCuePlayRuleID? {
        inheritGlobal ? nil : SoundCuePlayRuleID(defaultRuleID)
    }
}

struct SoundCuePlayRuleDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let shortLabel: String
    let description: String
    let symbol: String
    let predicate: String

    var ruleID: SoundCuePlayRuleID { SoundCuePlayRuleID(id) }
}

/// One selectable sound pack (built-in, special `custom` / `silent`, or user-created under `~/.xdive/sounds/packs/<name>/`).
struct SoundCuePackDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let isSilent: Bool
    let isBuiltIn: Bool
    let pitchShift: Double
    let directoryURL: URL?

    init(
        id: String,
        label: String,
        description: String,
        isSilent: Bool,
        isBuiltIn: Bool,
        pitchShift: Double = 1.0,
        directoryURL: URL?
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.isSilent = isSilent
        self.isBuiltIn = isBuiltIn
        self.pitchShift = pitchShift
        self.directoryURL = directoryURL
    }
}

/// Resolved concrete audio source for a given event.
enum SoundCueResolvedSource: Equatable, Sendable {
    case customFile(URL)
    case dropInFile(URL)
    case packFile(packID: String, url: URL)
    case proceduralFallback(packID: String)
    case chime(ChimePresetDescriptor)
    case silent

    var displayLabel: String {
        switch self {
        case .customFile(let url):
            return "Custom: \(url.lastPathComponent)"
        case .dropInFile(let url):
            return "~/.xdive/sounds/\(url.lastPathComponent)"
        case .packFile(let packID, _):
            return SoundFeedbackEngine.humanPackLabel(for: packID)
        case .proceduralFallback(let packID):
            return SoundFeedbackEngine.humanPackLabel(for: packID)
        case .chime(let preset):
            return preset.label
        case .silent:
            return "Silent"
        }
    }
}

// MARK: - Canonical Sound Catalog Loader (Unified `sound-design-catalog.json`, Zero HOME Leaks)

enum SoundFeedbackCatalog {
    static let catalogRelativePath = "tools/capture-and-play-live-audio/read-data/sound-design-catalog.json"
    static let legacyChimesRelativePath = "tools/capture-and-play-live-audio/read-data/chimes.json"
    static let soundPacksRelativePath = "tools/capture-and-play-live-audio/read-data/sound-packs"

    static func loadCatalogRoot(from overrideURL: URL? = nil) -> [String: Any]? {
        if let overrideURL,
           let data = try? Data(contentsOf: overrideURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return root
        }
        if let data = OpenToolDataLocator.discoverJSON(relativePath: catalogRelativePath),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return root
        }
        return nil
    }

    static func discoverDirectory(relativePath: String) -> URL? {
        let fm = FileManager.default
        var roots: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            roots.append(resURL.appendingPathComponent("brain"))
            roots.append(resURL)
        }
        #if DEBUG
        roots.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
        #endif
        roots.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        roots.append(Bundle.main.bundleURL)

        for start in roots {
            var dir = start
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relativePath)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }

    static func loadPlayRules(from catalogRoot: [String: Any]? = nil) -> [SoundCuePlayRuleDescriptor] {
        let root = catalogRoot ?? loadCatalogRoot()
        var out: [SoundCuePlayRuleDescriptor] = []

        if let rawList = root?["context_play_rules"] as? [[String: Any]] {
            for row in rawList {
                guard let id = row["id"] as? String, !id.isEmpty else { continue }
                let label = (row["label"] as? String) ?? id.replacingOccurrences(of: "_", with: " ").capitalized
                let shortLabel = (row["short_label"] as? String) ?? label
                let desc = (row["description"] as? String) ?? ""
                let symbol = (row["symbol"] as? String) ?? "speaker.wave.2"
                let predicate = (row["predicate"] as? String) ?? defaultPredicate(for: id)
                out.append(SoundCuePlayRuleDescriptor(
                    id: id,
                    label: label,
                    shortLabel: shortLabel,
                    description: desc,
                    symbol: symbol,
                    predicate: predicate
                ))
            }
        } else if let rawMap = root?["context_play_rules"] as? [String: [String: Any]] {
            let preferredOrder = ["when_chat_closed", "when_chat_open", "always", "off"]
            let keys = preferredOrder.filter { rawMap[$0] != nil }
                + rawMap.keys.filter { !preferredOrder.contains($0) }.sorted()
            for id in keys {
                guard let row = rawMap[id] else { continue }
                let label = (row["label"] as? String) ?? id.replacingOccurrences(of: "_", with: " ").capitalized
                let shortLabel = (row["short_label"] as? String) ?? label
                let desc = (row["description"] as? String) ?? ""
                let symbol = (row["symbol"] as? String) ?? "speaker.wave.2"
                let predicate = (row["predicate"] as? String) ?? defaultPredicate(for: id)
                out.append(SoundCuePlayRuleDescriptor(
                    id: id,
                    label: label,
                    shortLabel: shortLabel,
                    description: desc,
                    symbol: symbol,
                    predicate: predicate
                ))
            }
        }
        return out.isEmpty ? fallbackPlayRules : out
    }

    static func playRuleDescriptor(for id: String, from catalogRoot: [String: Any]? = nil) -> SoundCuePlayRuleDescriptor {
        if let found = loadPlayRules(from: catalogRoot).first(where: { $0.id == id }) {
            return found
        }
        return SoundCuePlayRuleDescriptor(
            id: id,
            label: id.replacingOccurrences(of: "_", with: " ").capitalized,
            shortLabel: id.replacingOccurrences(of: "_", with: " ").capitalized,
            description: "Custom context play rule",
            symbol: "slider.horizontal.3",
            predicate: defaultPredicate(for: id)
        )
    }

    static func defaultPredicate(for ruleID: String) -> String {
        switch ruleID {
        case "when_chat_closed": return "!ui.chat_visible && !schedule.dnd_active"
        case "when_chat_open": return "ui.chat_visible && !schedule.dnd_active"
        case "always": return "!schedule.dnd_active"
        case "off": return "false"
        default: return "!schedule.dnd_active"
        }
    }

    static func loadEvents(from catalogRoot: [String: Any]? = nil) -> [SoundCueEventDescriptor] {
        let root = catalogRoot ?? loadCatalogRoot()
        var out: [SoundCueEventDescriptor] = []

        if let rawList = root?["sound_cue_events"] as? [[String: Any]] {
            for row in rawList {
                guard let id = row["id"] as? String, !id.isEmpty else { continue }
                out.append(parseEventRow(id: id, row: row))
            }
        } else if let rawMap = root?["sound_cue_events"] as? [String: [String: Any]] {
            for id in rawMap.keys.sorted() {
                if let row = rawMap[id] {
                    out.append(parseEventRow(id: id, row: row))
                }
            }
        }
        return out.isEmpty ? fallbackEvents : out
    }

    private static func parseEventRow(id: String, row: [String: Any]) -> SoundCueEventDescriptor {
        let label = (row["label"] as? String) ?? id.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        let desc = (row["description"] as? String) ?? ""
        let symbol = (row["symbol"] as? String) ?? "speaker.wave.2"
        let defaultRule = (row["default_rule"] as? String) ?? "when_chat_closed"
        let inheritGlobal = (row["inherit_global"] as? Bool) ?? (defaultRule == "when_chat_closed")
        let fallbackPreset = (row["fallback_preset"] as? String) ?? "chime:soft-marimba"
        var notes: [ChimeNoteSpec] = []
        if let rawNotes = row["procedural_notes"],
           let noteData = try? JSONSerialization.data(withJSONObject: rawNotes),
           let decoded = try? JSONDecoder().decode([ChimeNoteSpec].self, from: noteData) {
            notes = decoded
        }
        return SoundCueEventDescriptor(
            id: id,
            label: label,
            description: desc,
            symbol: symbol,
            defaultRuleID: defaultRule,
            inheritGlobal: inheritGlobal,
            fallbackPreset: fallbackPreset,
            proceduralNotes: notes
        )
    }

    static func eventDescriptor(for id: String, from catalogRoot: [String: Any]? = nil) -> SoundCueEventDescriptor {
        if let found = loadEvents(from: catalogRoot).first(where: { $0.id == id }) {
            return found
        }
        return SoundCueEventDescriptor(
            id: id,
            label: id.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ").capitalized,
            description: "Custom sound cue event",
            symbol: "waveform",
            defaultRuleID: "when_chat_closed",
            inheritGlobal: true,
            fallbackPreset: "chime:soft-marimba",
            proceduralNotes: []
        )
    }

    static func packPitchShift(for packID: String, from catalogRoot: [String: Any]? = nil) -> Double {
        let root = catalogRoot ?? loadCatalogRoot()
        if let packsObj = root?["sound_cue_packs"] as? [String: [String: Any]],
           let row = packsObj[packID],
           let shift = row["pitch_shift"] as? Double,
           shift > 0.1 {
            return shift
        }
        switch packID {
        case "soft-tactile": return 0.72
        case "retro-synth": return 1.08
        default: return 1.0
        }
    }

    static let fallbackPlayRules: [SoundCuePlayRuleDescriptor] = [
        SoundCuePlayRuleDescriptor(
            id: "when_chat_closed",
            label: "When chat closed",
            shortLabel: "Chat closed",
            description: "Only when chat is closed or you're away",
            symbol: "eye.slash",
            predicate: "!ui.chat_visible && !schedule.dnd_active"
        ),
        SoundCuePlayRuleDescriptor(
            id: "when_chat_open",
            label: "When chat open",
            shortLabel: "Chat open",
            description: "Only while Coordinator chat is open",
            symbol: "eye",
            predicate: "ui.chat_visible && !schedule.dnd_active"
        ),
        SoundCuePlayRuleDescriptor(
            id: "always",
            label: "Always",
            shortLabel: "Always",
            description: "Play whether chat is open or closed",
            symbol: "speaker.wave.2",
            predicate: "!schedule.dnd_active"
        ),
        SoundCuePlayRuleDescriptor(
            id: "off",
            label: "Off",
            shortLabel: "Off",
            description: "Muted for this event",
            symbol: "speaker.slash",
            predicate: "false"
        ),
    ]

    static let fallbackEvents: [SoundCueEventDescriptor] = [
        SoundCueEventDescriptor(
            id: "coordinator.reply",
            label: "Coordinator replies",
            description: "When Coordinator finishes replying",
            symbol: "bubble.left.and.text.bubble.right",
            defaultRuleID: "when_chat_closed",
            inheritGlobal: true,
            fallbackPreset: "chime:soft-marimba",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 587.33, freq_end_hz: nil, start_ms: 0, duration_ms: 130, gain: 0.65, attack_ms: 3, decay_ms: 75, harmonics: [.init(ratio: 2, gain: 0.16)]),
                ChimeNoteSpec(freq_hz: 880.0, freq_end_hz: nil, start_ms: 60, duration_ms: 175, gain: 0.72, attack_ms: 3, decay_ms: 105, harmonics: [.init(ratio: 2, gain: 0.14)]),
            ]
        ),
        SoundCueEventDescriptor(
            id: "coordinator.thinking",
            label: "Coordinator starts working",
            description: "Subtle soft tick when work starts",
            symbol: "sparkles",
            defaultRuleID: "off",
            inheritGlobal: false,
            fallbackPreset: "chime:subtle-tick",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 740.0, freq_end_hz: 810.0, start_ms: 0, duration_ms: 52, gain: 0.35, attack_ms: 2, decay_ms: 24, harmonics: [.init(ratio: 2, gain: 0.08)]),
            ]
        ),
        SoundCueEventDescriptor(
            id: "decision.needs_you",
            label: "Approval / decision arrives",
            description: "When a decision card needs your call",
            symbol: "checkmark.seal",
            defaultRuleID: "always",
            inheritGlobal: false,
            fallbackPreset: "chime:gentle-bell",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 783.99, freq_end_hz: nil, start_ms: 0, duration_ms: 145, gain: 0.72, attack_ms: 2.5, decay_ms: 85, harmonics: [.init(ratio: 2, gain: 0.18)]),
                ChimeNoteSpec(freq_hz: 1046.5, freq_end_hz: nil, start_ms: 90, duration_ms: 205, gain: 0.76, attack_ms: 2.5, decay_ms: 125, harmonics: [.init(ratio: 2, gain: 0.14)]),
            ]
        ),
        SoundCueEventDescriptor(
            id: "agent.finished",
            label: "Teammate finishes task",
            description: "When a background teammate completes work",
            symbol: "flag.checkered",
            defaultRuleID: "when_chat_closed",
            inheritGlobal: true,
            fallbackPreset: "chime:soft-marimba",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 523.25, freq_end_hz: nil, start_ms: 0, duration_ms: 115, gain: 0.60, attack_ms: 3, decay_ms: 68, harmonics: [.init(ratio: 2, gain: 0.14)]),
                ChimeNoteSpec(freq_hz: 659.25, freq_end_hz: nil, start_ms: 55, duration_ms: 130, gain: 0.65, attack_ms: 3, decay_ms: 78, harmonics: [.init(ratio: 2, gain: 0.14)]),
                ChimeNoteSpec(freq_hz: 1046.5, freq_end_hz: nil, start_ms: 110, duration_ms: 185, gain: 0.70, attack_ms: 3, decay_ms: 110, harmonics: [.init(ratio: 2, gain: 0.12)]),
            ]
        ),
        SoundCueEventDescriptor(
            id: "agent.error",
            label: "Error or disconnected",
            description: "Calm alert on error or disconnect",
            symbol: "exclamationmark.triangle",
            defaultRuleID: "always",
            inheritGlobal: false,
            fallbackPreset: "chime:low-pulse",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 440.0, freq_end_hz: 415.3, start_ms: 0, duration_ms: 130, gain: 0.65, attack_ms: 4, decay_ms: 78, harmonics: nil),
                ChimeNoteSpec(freq_hz: 329.63, freq_end_hz: 311.13, start_ms: 100, duration_ms: 170, gain: 0.62, attack_ms: 4, decay_ms: 105, harmonics: nil),
            ]
        ),
        SoundCueEventDescriptor(
            id: "voice.sent",
            label: "Hands-free voice sent",
            description: "When a hands-free voice turn auto-sends",
            symbol: "waveform",
            defaultRuleID: "always",
            inheritGlobal: false,
            fallbackPreset: "chime:water-drop",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 622.25, freq_end_hz: 932.33, start_ms: 0, duration_ms: 100, gain: 0.56, attack_ms: 2.5, decay_ms: 52, harmonics: [.init(ratio: 2, gain: 0.12)]),
            ]
        ),
        SoundCueEventDescriptor(
            id: "sticker.placed",
            label: "Sticker or GIF placed",
            description: "When a sticker or GIF drops on a layer",
            symbol: "face.smiling",
            defaultRuleID: "always",
            inheritGlobal: false,
            fallbackPreset: "chime:water-drop",
            proceduralNotes: [
                ChimeNoteSpec(freq_hz: 698.46, freq_end_hz: 1174.66, start_ms: 0, duration_ms: 95, gain: 0.62, attack_ms: 2, decay_ms: 46, harmonics: [.init(ratio: 2, gain: 0.15)]),
            ]
        ),
    ]
}

// MARK: - Unified Chime Catalog (Reads `sound-design-catalog.json` v2 with `chimes.json` Fallback)

enum ChimeAudioCatalog {
    static let defaultLegacyAliasMap: [String: String] = [
        "glass_soft": "chime:soft-marimba",
        "marimba_done": "chime:soft-marimba",
        "tink_clear": "chime:gentle-bell",
        "wood_knock": "chime:wood-knock",
        "drop_ping": "chime:water-drop",
    ]

    static var legacyAliasMap: [String: String] {
        if let root = SoundFeedbackCatalog.loadCatalogRoot(),
           let aliases = root["legacy_preset_aliases"] as? [String: String],
           !aliases.isEmpty {
            return aliases
        }
        return defaultLegacyAliasMap
    }

    static func canonicalPresetID(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return legacyAliasMap[trimmed] ?? trimmed
    }

    static func loadPresets() -> [ChimePresetDescriptor] {
        if let root = SoundFeedbackCatalog.loadCatalogRoot(),
           let presetsObj = (root["chime_presets"] as? [String: [String: Any]])
            ?? (root["presets"] as? [String: [String: Any]]) {
            let parsed = parsePresets(presetsObj)
            if !parsed.isEmpty { return parsed }
        }
        if let data = OpenToolDataLocator.discoverJSON(relativePath: SoundFeedbackCatalog.legacyChimesRelativePath),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let presetsObj = root["presets"] as? [String: [String: Any]] {
            let parsed = parsePresets(presetsObj)
            if !parsed.isEmpty { return parsed }
        }
        return fallbackPresets
    }

    private static func parsePresets(_ presetsObj: [String: [String: Any]]) -> [ChimePresetDescriptor] {
        var result: [ChimePresetDescriptor] = []
        for (id, row) in presetsObj {
            let kind = (row["kind"] as? String) ?? "procedural"
            guard kind != "silent" else { continue }
            let label = (row["label"] as? String) ?? id
            let description = (row["description"] as? String) ?? ""
            var notes: [ChimeNoteSpec] = []
            if let rawNotes = row["notes"],
               let noteData = try? JSONSerialization.data(withJSONObject: rawNotes),
               let decoded = try? JSONDecoder().decode([ChimeNoteSpec].self, from: noteData) {
                notes = decoded
            }
            result.append(ChimePresetDescriptor(id: id, label: label, description: description, kind: kind, notes: notes))
        }
        return result.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    static func loadGenerators() -> [SoundGeneratorDescriptor] {
        if let root = SoundFeedbackCatalog.loadCatalogRoot(),
           let gens = root["generator_protocols"] as? [String: [String: Any]],
           !gens.isEmpty {
            return parseGenerators(gens)
        }
        if let data = OpenToolDataLocator.discoverJSON(relativePath: SoundFeedbackCatalog.legacyChimesRelativePath),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let gens = root["generator_protocols"] as? [String: [String: Any]],
           !gens.isEmpty {
            return parseGenerators(gens)
        }
        return [
            SoundGeneratorDescriptor(id: "diffusers-audio", label: "Local Diffusers.js Audio Generator", fallbackSound: "chime:soft-marimba"),
            SoundGeneratorDescriptor(id: "ace-step", label: "ACE-Step Local Audio Synthesizer", fallbackSound: "chime:gentle-bell"),
        ]
    }

    private static func parseGenerators(_ gens: [String: [String: Any]]) -> [SoundGeneratorDescriptor] {
        gens.map { id, row in
            SoundGeneratorDescriptor(
                id: id,
                label: (row["label"] as? String) ?? id,
                fallbackSound: (row["fallback_sound"] as? String) ?? "chime:soft-marimba"
            )
        }
        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Discovers real local audio files from `~/.xdive/sounds` and bundled tool sound-packs (zero HOME path leaks).
    static func discoverLocalSoundFiles(userSoundsDir: URL? = nil) -> [DiscoveredSoundFile] {
        let fm = FileManager.default
        let exts: Set<String> = ["wav", "aiff", "aif", "caf", "mp3", "m4a"]
        var found: [DiscoveredSoundFile] = []
        var seen = Set<String>()

        let homeSounds = userSoundsDir ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/sounds")
        var dirs: [(url: URL, label: String)] = [(homeSounds, "~/.xdive/sounds")]

        if let packsDir = SoundFeedbackCatalog.discoverDirectory(relativePath: SoundFeedbackCatalog.soundPacksRelativePath) {
            dirs.append((packsDir, "built-in packs"))
        }

        for (dir, sourceLabel) in dirs {
            guard fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }
            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard exts.contains(ext), seen.insert(fileURL.path).inserted else { continue }
                found.append(DiscoveredSoundFile(
                    name: fileURL.deletingPathExtension().lastPathComponent,
                    path: fileURL.path,
                    source: sourceLabel
                ))
                if found.count >= 40 { break }
            }
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static let fallbackPresets: [ChimePresetDescriptor] = [
        ChimePresetDescriptor(
            id: "chime:soft-marimba",
            label: "Soft Marimba",
            description: "Warm two-note major third micro-chime for completed tasks.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 523.25, freq_end_hz: nil, start_ms: 0, duration_ms: 110, gain: 0.72, attack_ms: 4, decay_ms: 75, harmonics: [.init(ratio: 2, gain: 0.18)]),
                ChimeNoteSpec(freq_hz: 659.25, freq_end_hz: nil, start_ms: 58, duration_ms: 140, gain: 0.80, attack_ms: 4, decay_ms: 95, harmonics: [.init(ratio: 2, gain: 0.16)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:gentle-bell",
            label: "Gentle Bell",
            description: "Clear crystalline bell ping for confirmation requests.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 783.99, freq_end_hz: nil, start_ms: 0, duration_ms: 185, gain: 0.78, attack_ms: 3, decay_ms: 135, harmonics: [.init(ratio: 2, gain: 0.22)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:wood-knock",
            label: "Wood Knock",
            description: "Subtle double percussive tap for incoming party knocks.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 440, freq_end_hz: nil, start_ms: 0, duration_ms: 48, gain: 0.85, attack_ms: 1.5, decay_ms: 28, harmonics: [.init(ratio: 1.58, gain: 0.25)]),
                ChimeNoteSpec(freq_hz: 493.88, freq_end_hz: nil, start_ms: 78, duration_ms: 52, gain: 0.82, attack_ms: 1.5, decay_ms: 30, harmonics: [.init(ratio: 1.58, gain: 0.22)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:water-drop",
            label: "Water Drop",
            description: "Quick rising droplet tone for incoming drops or pins.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 587.33, freq_end_hz: 880, start_ms: 0, duration_ms: 85, gain: 0.78, attack_ms: 3, decay_ms: 55, harmonics: [.init(ratio: 2, gain: 0.12)]),
            ]
        ),
    ]
}

// MARK: - Single Canonical Swift Audio Engine (`SoundFeedbackEngine`)

/// Single canonical native sound feedback engine for xdive (L101 single owner).
/// Unifies context-aware UI sound cues, `~/.xdive/sounds/` drop-ins & custom packs,
/// actor/event chime rules, and deterministic PCM16 WAV synthesis — 100% open JSON DATA,
/// zero closed enums, zero hardcoded HOME paths.
@MainActor
final class SoundFeedbackEngine: ObservableObject {
    static let shared = SoundFeedbackEngine()

    nonisolated static let supportedExtensions: [String] = ["wav", "mp3", "aiff", "m4a", "caf"]
    nonisolated static let defaultPackID = "crisp-glass"
    nonisolated static let customPackID = "custom"
    nonisolated static let silentPackID = "silent"

    private enum Keys {
        static let enabled = "soundCues.enabled"
        static let packID = "soundCues.packID"
        static let volume = "soundCues.volume"
        static let globalPlayRule = "soundCues.globalPlayRule"
        static let eventRules = "soundCues.eventRuleOverrides"
        static let customFiles = "soundCues.customEventFiles"
        static let defaultsSeeded = "soundCues.defaultsSeededV1"
    }

    private let defaults: UserDefaults
    let userSoundsDir: URL
    let userPacksDir: URL
    private let explicitBuiltInPacksDir: URL?
    private let explicitCatalogURL: URL?

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Keys.enabled) }
    }

    @Published var packID: String {
        didSet {
            defaults.set(packID, forKey: Keys.packID)
            preloadActivePack()
        }
    }

    @Published var volume: Double {
        didSet {
            let clamped = max(0.0, min(1.0, volume))
            if abs(clamped - volume) > 0.0001 {
                volume = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.volume)
        }
    }

    @Published var globalPlayRule: SoundCuePlayRuleID {
        didSet { defaults.set(globalPlayRule.rawValue, forKey: Keys.globalPlayRule) }
    }

    @Published var eventRuleOverrides: [String: SoundCuePlayRuleID] {
        didSet {
            let raw = eventRuleOverrides.mapValues(\.rawValue)
            defaults.set(raw, forKey: Keys.eventRules)
        }
    }

    @Published var customEventFiles: [String: String] {
        didSet {
            defaults.set(customEventFiles, forKey: Keys.customFiles)
            preloadActivePack()
        }
    }

    @Published private(set) var availablePacks: [SoundCuePackDescriptor] = []
    @Published private(set) var catalogEvents: [SoundCueEventDescriptor] = []
    @Published private(set) var catalogPlayRules: [SoundCuePlayRuleDescriptor] = []
    @Published var context: SoundCueContext = SoundCueContext()

    /// Injectable hook used in unit tests to verify gating & resolved sources without audio hardware output.
    var playbackHook: ((SoundCueEventID, SoundCueResolvedSource, Float) -> Bool)?

    private var preloadedFileData: [URL: Data] = [:]
    private var preloadedProceduralWAV: [String: Data] = [:]
    private var activePlayers: [AVAudioPlayer] = []
    private var activeSounds: [NSSound] = []

    init(
        defaults: UserDefaults = .standard,
        userSoundsDir: URL? = nil,
        builtInPacksDir: URL? = nil,
        catalogURL: URL? = nil
    ) {
        self.defaults = defaults
        let soundsRoot = userSoundsDir ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/sounds")
        self.userSoundsDir = soundsRoot
        self.userPacksDir = soundsRoot.appendingPathComponent("packs")
        self.explicitBuiltInPacksDir = builtInPacksDir
        self.explicitCatalogURL = catalogURL

        let catalogRoot = SoundFeedbackCatalog.loadCatalogRoot(from: catalogURL)
        let loadedRules = SoundFeedbackCatalog.loadPlayRules(from: catalogRoot)
        let loadedEvents = SoundFeedbackCatalog.loadEvents(from: catalogRoot)
        self.catalogPlayRules = loadedRules
        self.catalogEvents = loadedEvents

        self.enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        self.packID = defaults.string(forKey: Keys.packID) ?? Self.defaultPackID
        let savedVol = defaults.object(forKey: Keys.volume) as? Double ?? 0.72
        self.volume = max(0.0, min(1.0, savedVol))
        self.globalPlayRule = defaults.string(forKey: Keys.globalPlayRule)
            .flatMap { $0.isEmpty ? nil : SoundCuePlayRuleID(rawValue: $0) } ?? .whenChatClosed

        if let rawRules = defaults.dictionary(forKey: Keys.eventRules) as? [String: String] {
            var parsed: [String: SoundCuePlayRuleID] = [:]
            for (k, v) in rawRules where !v.isEmpty {
                parsed[k] = SoundCuePlayRuleID(rawValue: v)
            }
            self.eventRuleOverrides = parsed
        } else if !defaults.bool(forKey: Keys.defaultsSeeded) {
            var seeded: [String: SoundCuePlayRuleID] = [:]
            for ev in loadedEvents {
                if let initial = ev.initialOverrideRule {
                    seeded[ev.id] = initial
                }
            }
            self.eventRuleOverrides = seeded
            defaults.set(seeded.mapValues(\.rawValue), forKey: Keys.eventRules)
            defaults.set(true, forKey: Keys.defaultsSeeded)
        } else {
            self.eventRuleOverrides = [:]
        }

        self.customEventFiles = (defaults.dictionary(forKey: Keys.customFiles) as? [String: String]) ?? [:]
        refreshAvailablePacks()
        preloadActivePack()
    }

    // MARK: - Open-DATA Context Gating Contract

    /// Pure deterministic play gate evaluated on every live cue trigger via open-DATA rule predicates.
    nonisolated static func shouldPlay(
        masterEnabled: Bool,
        packID: String,
        volume: Double,
        effectiveRule: SoundCuePlayRuleID,
        context: SoundCueContext,
        playRules: [SoundCuePlayRuleDescriptor]? = nil
    ) -> Bool {
        guard masterEnabled else { return false }
        guard packID.lowercased() != silentPackID else { return false }
        guard volume.isFinite, volume > 0.001 else { return false }

        let predicate: String
        if let custom = playRules?.first(where: { $0.id == effectiveRule.rawValue })?.predicate {
            predicate = custom
        } else {
            predicate = effectiveRule.predicate
        }
        return context.evaluate(predicate: predicate)
    }

    func effectiveRule(for event: SoundCueEventID) -> SoundCuePlayRuleID {
        eventRuleOverrides[event.rawValue] ?? globalPlayRule
    }

    func ruleSelection(for event: SoundCueEventID) -> SoundCueEventRuleSelection {
        if let explicit = eventRuleOverrides[event.rawValue] {
            return .explicit(explicit)
        }
        return .inheritGlobal
    }

    func setRuleSelection(_ selection: SoundCueEventRuleSelection, for event: SoundCueEventID) {
        if let rule = selection.explicitRule {
            eventRuleOverrides[event.rawValue] = rule
        } else {
            eventRuleOverrides.removeValue(forKey: event.rawValue)
        }
    }

    func setCustomFile(_ url: URL?, for event: SoundCueEventID) {
        if let url {
            customEventFiles[event.rawValue] = url.path
        } else {
            customEventFiles.removeValue(forKey: event.rawValue)
        }
    }

    func hasCustomOverride(for event: SoundCueEventID) -> Bool {
        if let path = customEventFiles[event.rawValue], !path.isEmpty { return true }
        if findDropInFile(for: event) != nil { return true }
        let defaultRule = catalogEventDescriptor(for: event).initialOverrideRule
        return eventRuleOverrides[event.rawValue] != defaultRule
    }

    func resetEvent(_ event: SoundCueEventID) {
        customEventFiles.removeValue(forKey: event.rawValue)
        if let initial = catalogEventDescriptor(for: event).initialOverrideRule {
            eventRuleOverrides[event.rawValue] = initial
        } else {
            eventRuleOverrides.removeValue(forKey: event.rawValue)
        }
    }

    func catalogEventDescriptor(for event: SoundCueEventID) -> SoundCueEventDescriptor {
        catalogEvents.first(where: { $0.id == event.rawValue })
            ?? SoundFeedbackCatalog.eventDescriptor(for: event.rawValue)
    }

    func catalogPlayRuleDescriptor(for rule: SoundCuePlayRuleID) -> SoundCuePlayRuleDescriptor {
        catalogPlayRules.first(where: { $0.id == rule.rawValue })
            ?? SoundFeedbackCatalog.playRuleDescriptor(for: rule.rawValue)
    }

    // MARK: - Pack Discovery & Source Resolution (Zero HOME Leaks)

    nonisolated static func humanPackLabel(for packID: String) -> String {
        if let root = SoundFeedbackCatalog.loadCatalogRoot(),
           let packs = root["sound_cue_packs"] as? [String: [String: Any]],
           let label = packs[packID]?["label"] as? String,
           !label.isEmpty {
            return label
        }
        switch packID {
        case "crisp-glass": return "Crisp Glass"
        case "soft-tactile": return "Soft Tactile"
        case "retro-synth": return "Retro Synth"
        case "custom": return "Custom (~/.xdive/sounds)"
        case "silent": return "Silent"
        default:
            let stripped = packID.hasPrefix("user:") ? String(packID.dropFirst(5)) : packID
            return stripped
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }

    /// Discovers built-in packs, catalog events & rules from canonical `sound-design-catalog.json`
    /// plus user custom packs in `~/.xdive/sounds/packs/<pack-name>/` live.
    func refreshAvailablePacks() {
        let catalogRoot = SoundFeedbackCatalog.loadCatalogRoot(from: explicitCatalogURL)
        catalogPlayRules = SoundFeedbackCatalog.loadPlayRules(from: catalogRoot)
        catalogEvents = SoundFeedbackCatalog.loadEvents(from: catalogRoot)

        let catalogPacks = Self.loadCatalogPackMetadata(from: catalogRoot)
        let orderedBuiltIns: [(id: String, fallbackLabel: String, fallbackDesc: String, isSilent: Bool, pitchShift: Double)] = [
            ("crisp-glass", "Crisp Glass", "Clean glass marimba & chime transients", false, 1.0),
            ("soft-tactile", "Soft Tactile", "Warm muted woody taps & click-pops", false, 0.72),
            ("retro-synth", "Retro Synth", "Playful crisp analog synth blips", false, 1.08),
        ]

        var packs: [SoundCuePackDescriptor] = orderedBuiltIns.map { entry in
            let meta = catalogPacks[entry.id]
            return SoundCuePackDescriptor(
                id: entry.id,
                label: meta?.label ?? entry.fallbackLabel,
                description: meta?.description ?? entry.fallbackDesc,
                isSilent: meta?.silent ?? entry.isSilent,
                isBuiltIn: true,
                pitchShift: meta?.pitchShift ?? entry.pitchShift,
                directoryURL: builtInPackDirectory(named: entry.id)
            )
        }

        let knownIDs = Set(orderedBuiltIns.map(\.id) + [Self.customPackID, Self.silentPackID])
        for (id, meta) in catalogPacks.sorted(by: { $0.key < $1.key }) where !knownIDs.contains(id) {
            packs.append(
                SoundCuePackDescriptor(
                    id: id,
                    label: meta.label,
                    description: meta.description,
                    isSilent: meta.silent,
                    isBuiltIn: true,
                    pitchShift: meta.pitchShift,
                    directoryURL: builtInPackDirectory(named: id)
                )
            )
        }

        packs.append(
            SoundCuePackDescriptor(
                id: Self.customPackID,
                label: "Custom",
                description: "Uses files dropped in ~/.xdive/sounds/",
                isSilent: false,
                isBuiltIn: true,
                pitchShift: 1.0,
                directoryURL: userSoundsDir
            )
        )
        let silentMeta = catalogPacks[Self.silentPackID]
        packs.append(
            SoundCuePackDescriptor(
                id: Self.silentPackID,
                label: silentMeta?.label ?? "Silent",
                description: silentMeta?.description ?? "All sound effects muted",
                isSilent: true,
                isBuiltIn: true,
                pitchShift: 1.0,
                directoryURL: nil
            )
        )

        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(
            at: userPacksDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let userDirs = children
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            for dir in userDirs {
                let folderName = dir.lastPathComponent
                let id = "user:\(folderName)"
                let (label, desc) = loadPackManifestMeta(at: dir) ?? (
                    Self.humanPackLabel(for: id),
                    "Custom pack in ~/.xdive/sounds/packs/\(folderName)"
                )
                packs.append(
                    SoundCuePackDescriptor(
                        id: id,
                        label: label,
                        description: desc,
                        isSilent: false,
                        isBuiltIn: false,
                        pitchShift: 1.0,
                        directoryURL: dir
                    )
                )
            }
        }

        availablePacks = packs
    }

    private struct CatalogPackMeta {
        let label: String
        let description: String
        let silent: Bool
        let pitchShift: Double
    }

    private static func loadCatalogPackMetadata(from root: [String: Any]?) -> [String: CatalogPackMeta] {
        guard let packsObj = root?["sound_cue_packs"] as? [String: [String: Any]] else {
            return [:]
        }
        var out: [String: CatalogPackMeta] = [:]
        for (id, row) in packsObj {
            let label = (row["label"] as? String) ?? humanPackLabel(for: id)
            let desc = (row["description"] as? String) ?? ""
            let silent = (row["silent"] as? Bool) ?? (id == silentPackID)
            let shift = (row["pitch_shift"] as? Double) ?? 1.0
            out[id] = CatalogPackMeta(label: label, description: desc, silent: silent, pitchShift: shift)
        }
        return out
    }

    private func loadPackManifestMeta(at dir: URL) -> (String, String)? {
        let manifestURL = dir.appendingPathComponent("pack.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let label = obj["label"] as? String, !label.isEmpty else {
            return nil
        }
        let desc = (obj["description"] as? String) ?? "Custom pack"
        return (label, desc)
    }

    private func builtInPacksRoot() -> URL? {
        if let explicit = explicitBuiltInPacksDir {
            return explicit
        }
        return SoundFeedbackCatalog.discoverDirectory(relativePath: SoundFeedbackCatalog.soundPacksRelativePath)
    }

    private func builtInPackDirectory(named name: String) -> URL? {
        guard let root = builtInPacksRoot() else { return nil }
        let dir = root.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    private func findAudioFile(for event: SoundCueEventID, in directory: URL) -> URL? {
        let fm = FileManager.default
        for stem in event.candidateFileStems {
            for ext in Self.supportedExtensions {
                let candidate = directory.appendingPathComponent("\(stem).\(ext)")
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func findDropInFile(for event: SoundCueEventID) -> URL? {
        findAudioFile(for: event, in: userSoundsDir)
    }

    /// Resolves the concrete audio file/pack source for `event` following strict override precedence:
    /// 1. Explicit per-event custom file picked in Settings
    /// 2. Drop-in file in `~/.xdive/sounds/<event>.<ext>`
    /// 3. Active pack file (`~/.xdive/sounds/packs/<name>/` or built-in 48kHz pack `.wav`)
    /// 4. Procedural fallback synthesized cleanly via `SoundFeedbackEngine.synthesizeWAV`
    func resolveSource(for event: SoundCueEventID, allowWhenSilentForPreview: Bool = false) -> SoundCueResolvedSource {
        let fm = FileManager.default

        if let customPath = customEventFiles[event.rawValue],
           !customPath.isEmpty,
           fm.fileExists(atPath: customPath) {
            return .customFile(URL(fileURLWithPath: customPath))
        }

        if let dropIn = findDropInFile(for: event) {
            return .dropInFile(dropIn)
        }

        if packID.lowercased() == Self.silentPackID {
            return allowWhenSilentForPreview ? .silent : .silent
        }

        if packID == Self.customPackID {
            if let fallbackDir = builtInPackDirectory(named: Self.defaultPackID),
               let url = findAudioFile(for: event, in: fallbackDir) {
                return .packFile(packID: Self.defaultPackID, url: url)
            }
            return .proceduralFallback(packID: Self.defaultPackID)
        }

        if packID.hasPrefix("user:") {
            let folderName = String(packID.dropFirst(5))
            let packDir = userPacksDir.appendingPathComponent(folderName)
            if let url = findAudioFile(for: event, in: packDir) {
                return .packFile(packID: packID, url: url)
            }
        } else if let packDir = builtInPackDirectory(named: packID),
                  let url = findAudioFile(for: event, in: packDir) {
            return .packFile(packID: packID, url: url)
        }

        return .proceduralFallback(packID: packID)
    }

    // MARK: - Low-Latency Preloading & Unified Playback (Cues + Chimes)

    func preloadActivePack() {
        preloadedFileData.removeAll()
        for event in catalogEvents {
            let source = resolveSource(for: event.eventID)
            switch source {
            case .customFile(let url), .dropInFile(let url), .packFile(_, let url):
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    preloadedFileData[url] = data
                }
            case .proceduralFallback, .chime, .silent:
                break
            }
        }
    }

    /// Triggers a live sound cue respecting master enable, volume, active pack, per-event rule, and UI/DND context.
    /// A `chime` rule replaces the pack's sound; one that is off or silent plays nothing.
    @discardableResult
    func trigger(_ event: SoundCueEventID, chime: ChimeRuleItem? = nil, contextOverride: SoundCueContext? = nil) -> Bool {
        let activeContext = contextOverride ?? context
        let rule = effectiveRule(for: event)
        guard Self.shouldPlay(
            masterEnabled: enabled,
            packID: packID,
            volume: volume,
            effectiveRule: rule,
            context: activeContext,
            playRules: catalogPlayRules
        ) else {
            return false
        }
        let source = chime.map { $0.enabled ? Self.source(of: $0) : .silent } ?? resolveSource(for: event)
        guard source != .silent else { return false }
        return play(event: event, source: source, gain: Float(volume))
    }

    /// Open string convenience trigger for any dynamic event ID without Swift recompilation.
    @discardableResult
    func trigger(eventID: String, contextOverride: SoundCueContext? = nil) -> Bool {
        trigger(SoundCueEventID(eventID), contextOverride: contextOverride)
    }

    /// Previews a sound-cue event immediately from Settings (`[▶ Test]`), bypassing chat-open/closed gating.
    @discardableResult
    func preview(_ event: SoundCueEventID) -> Bool {
        let source = resolveSource(for: event, allowWhenSilentForPreview: true)
        guard source != .silent else { return false }
        let gain = Float(max(0.18, volume))
        return play(event: event, source: source, gain: gain)
    }

    /// Plays a chime from Settings, even while sounds are gated.
    @discardableResult
    func preview(rule: ChimeRuleItem) -> Bool {
        let source = Self.source(of: rule)
        guard source != .silent else { return false }
        return play(event: SoundCueEventID(rule.event_kind), source: source, gain: Float(max(0.25, volume)))
    }

    /// The sound a chime names: its file while that exists, else its preset.
    static func source(of rule: ChimeRuleItem) -> SoundCueResolvedSource {
        guard rule.sound_mode != "silent" else { return .silent }
        let path = rule.sound_asset.hasPrefix("file://") ? (URL(string: rule.sound_asset)?.path ?? "") : rule.sound_asset
        if path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) {
            return .customFile(URL(fileURLWithPath: path))
        }
        let presets = ChimeAudioCatalog.loadPresets()
        let id = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
        return (presets.first { $0.id == id } ?? presets.first).map { .chime($0) } ?? .silent
    }

    private func play(event: SoundCueEventID, source: SoundCueResolvedSource, gain: Float) -> Bool {
        if let hook = playbackHook {
            return hook(event, source, gain)
        }

        switch source {
        case .silent:
            return false
        case .customFile(let url), .dropInFile(let url), .packFile(_, let url):
            return playAudioURL(url, gain: gain)
        case .chime(let preset):
            return playWAVData(Self.synthesizeWAV(notes: preset.notes, sampleRate: 24_000, volume: 0.55), gain: gain)
        case .proceduralFallback(let fallbackPackID):
            let key = "\(fallbackPackID):\(event.rawValue)"
            let wav: Data
            if let cached = preloadedProceduralWAV[key] {
                wav = cached
            } else {
                let generated = Self.synthesizeWAV(
                    notes: Self.proceduralNotes(for: event, packID: fallbackPackID),
                    sampleRate: 48_000,
                    volume: 0.52
                )
                preloadedProceduralWAV[key] = generated
                wav = generated
            }
            return playWAVData(wav, gain: gain)
        }
    }

    private func playAudioURL(_ url: URL, gain: Float) -> Bool {
        if let cachedData = preloadedFileData[url] {
            if playWAVData(cachedData, gain: gain) {
                return true
            }
        }
        if let player = try? AVAudioPlayer(contentsOf: url) {
            player.volume = gain
            player.prepareToPlay()
            retainAndPlay(player)
            return true
        }
        if let sound = NSSound(contentsOf: url, byReference: true) {
            sound.volume = gain
            retainAndPlay(sound)
            return true
        }
        return false
    }

    private func playWAVData(_ data: Data, gain: Float) -> Bool {
        guard !data.isEmpty, let player = try? AVAudioPlayer(data: data) else {
            return false
        }
        player.volume = gain
        player.prepareToPlay()
        retainAndPlay(player)
        return true
    }

    private func retainAndPlay(_ player: AVAudioPlayer) {
        activePlayers.removeAll { !$0.isPlaying }
        if activePlayers.count >= 6 {
            activePlayers.removeFirst(activePlayers.count - 5)
        }
        activePlayers.append(player)
        player.play()
    }

    private func retainAndPlay(_ sound: NSSound) {
        activeSounds.removeAll { !$0.isPlaying }
        if activeSounds.count >= 6 {
            activeSounds.removeFirst(activeSounds.count - 5)
        }
        activeSounds.append(sound)
        sound.play()
    }

    func openUserSoundsFolder() {
        let fm = FileManager.default
        try? fm.createDirectory(at: userPacksDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(userSoundsDir)
    }

    // MARK: - Open-DATA Procedural Fallback & Pure Deterministic WAV Synthesis

    /// DATA-driven procedural fallback note recipes read from `sound-design-catalog.json`
    /// (`sound_cue_events[].procedural_notes` + `chime_presets`) shifted by pack `pitch_shift`.
    nonisolated static func proceduralNotes(for event: SoundCueEventID, packID: String) -> [ChimeNoteSpec] {
        let shift = SoundFeedbackCatalog.packPitchShift(for: packID)
        let descriptor = SoundFeedbackCatalog.eventDescriptor(for: event.rawValue)
        let baseNotes: [ChimeNoteSpec]
        if !descriptor.proceduralNotes.isEmpty {
            baseNotes = descriptor.proceduralNotes
        } else {
            let presets = ChimeAudioCatalog.loadPresets()
            let canonical = ChimeAudioCatalog.canonicalPresetID(for: descriptor.fallbackPreset)
            baseNotes = presets.first(where: { $0.id == canonical })?.notes
                ?? ChimeAudioCatalog.fallbackPresets[0].notes
        }
        guard abs(shift - 1.0) > 0.0001 else { return baseNotes }
        return baseNotes.map { note in
            ChimeNoteSpec(
                freq_hz: note.freq_hz * shift,
                freq_end_hz: note.freq_end_hz.map { $0 * shift },
                start_ms: note.start_ms,
                duration_ms: note.duration_ms,
                gain: note.gain,
                attack_ms: note.attack_ms,
                decay_ms: note.decay_ms,
                harmonics: note.harmonics
            )
        }
    }

    /// Pure deterministic PCM16 WAV synthesis from catalog note specs (usable & testable headless).
    nonisolated static func synthesizeWAV(notes: [ChimeNoteSpec], sampleRate: Int = 24_000, volume: Double = 0.55) -> Data {
        guard !notes.isEmpty, sampleRate > 0 else { return Data() }
        let totalMs = notes.map { $0.start_ms + $0.duration_ms }.max() ?? 160
        let totalSamples = max(1, Int((totalMs / 1000.0) * Double(sampleRate)) + 120)
        var mix = [Double](repeating: 0, count: totalSamples)
        let tau = Double.pi * 2.0

        for note in notes {
            let startIdx = max(0, Int((note.start_ms / 1000.0) * Double(sampleRate)))
            let len = max(1, Int((note.duration_ms / 1000.0) * Double(sampleRate)))
            let attackSamples = max(1.0, ((note.attack_ms ?? 3.0) / 1000.0) * Double(sampleRate))
            let decaySamples = max(1.0, ((note.decay_ms ?? (note.duration_ms * 0.7)) / 1000.0) * Double(sampleRate))
            let f0 = note.freq_hz
            let f1 = note.freq_end_hz ?? f0
            let harmonics = note.harmonics ?? []

            var phase = 0.0
            for i in 0..<len {
                let idx = startIdx + i
                guard idx < totalSamples else { break }
                let progress = Double(i) / Double(len)
                let freq = f0 + (f1 - f0) * progress
                phase += tau * freq / Double(sampleRate)

                let env: Double
                if Double(i) < attackSamples {
                    env = Double(i) / attackSamples
                } else {
                    env = exp(-Double(i - Int(attackSamples)) / decaySamples)
                }

                var sample = sin(phase)
                for h in harmonics {
                    sample += sin(phase * h.ratio) * h.gain
                }
                mix[idx] += sample * note.gain * env * volume
            }
        }

        var pcm = Data(capacity: totalSamples * 2)
        for s in mix {
            let clamped = max(-0.98, min(0.98, s))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { pcm.append(contentsOf: $0) }
        }
        return VoiceSignatureAudio.wavData(fromPCM16: pcm, sampleRate: sampleRate)
    }
}

/// Source-compatibility aliases routing all callers to the ONE canonical `SoundFeedbackEngine`.
typealias SoundCuePlayer = SoundFeedbackEngine
typealias ChimeAudioPreviewPlayer = SoundFeedbackEngine
