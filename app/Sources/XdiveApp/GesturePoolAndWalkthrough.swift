// Open-DATA Gesture Template Pool, Tactile Live Gesture-Physics Stage, Interactive Do-It-Twice
// Walkthrough (lesson:L247), and Guilt-Free Habit Store for xDive.
//
// - 100% open JSON DATA (`trillion.gesture-pool.v1` + `~/.xdive/gesture-packs/*.json`
//   + `~/.xdive/gesture-pool.json` + `~/.xdive/sound-gestures.json`) — ZERO closed enums!
// - Any unseen modality (`watch`, `stem`, `bci`, custom pack) renders, binds, and runs
//   through the exact same Do-It-Twice Stage with zero Swift changes.
// - Never fires real destructive side effects or risky approvals while practicing.

import AppKit
import AVFoundation
import Combine
import ScreenLookMacChrome
import SwiftUI
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

// MARK: - Plain-English Action Labels for Gesture Copy (Law 168 / brand-rules.md)

enum GestureActionCopy {
    /// Clean, plain-English action names shown in the gesture binding dropdown.
    static func label(for operation: String) -> String {
        let key = operation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "coordinator.focus": return "Open quick message"
        case "toggle_live", "talk.toggle": return "Start or stop Live"
        case "pause_mic": return "Mute your mic"
        case "audio.mute_all": return "Quiet speaking AIs"
        case "control.emergency_stop": return "Stop everything"
        case "approve_pending", "decision.approve", "decision.confirm": return "Approve a question"
        case "dismiss_pending", "decision.dismiss": return "Dismiss a question"
        case "undock": return "Keep xdive on screen"
        case "dock": return "Tuck into the menu bar"
        case "show_everyone": return "Show every AI screen"
        case "party_set_mode:lock": return "Lock the room"
        case "party_set_mode:knock": return "Ask before joining"
        case "party_set_mode:open": return "Open the room"
        case "pointer.click_at_gaze": return "Click where you look"
        case "pointer.double_click_at_gaze": return "Double-click where you look"
        case "pointer.secondary_click_at_gaze": return "Right-click where you look"
        case "gaze_cursor.toggle_visibility": return "Show or hide where you look"
        default: return TriggerAction.name(of: operation)
        }
    }

    /// Natural lowercase verb phrase for spoken-style confirmation sentences
    /// (e.g. "Saved. Whistle up anytime to open quick message.").
    static func verbPhrase(for operation: String) -> String {
        let plain = label(for: operation)
        guard let first = plain.first else { return plain }
        if plain.hasPrefix("Live") { return plain }
        return first.lowercased() + plain.dropFirst()
    }

    static func options(now: String, canAllow: Bool) -> [ScreenLookDropdownOption<String>] {
        TriggerAction.options(now: now, canAllow: canAllow).map { opt in
            ScreenLookDropdownOption(
                value: opt.value,
                label: label(for: opt.value),
                subtitle: opt.subtitle,
                symbol: opt.symbol,
                isDividerBefore: opt.isDividerBefore
            )
        }
    }
}

// MARK: - Open-DATA Pool Models (Zero Closed Enums)

struct GesturePoolPack: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var title: String
    var summary: String
    var origin: String

    init(id: String, title: String, summary: String = "", origin: String = "built_in") {
        self.id = id
        self.title = title
        self.summary = summary
        self.origin = origin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? id
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? "built_in"
    }
}

struct GesturePoolTemplate: Identifiable, Equatable, Codable, Sendable {
    var id: String
    var title: String
    var cue: String
    var useFor: String
    var modality: String
    var detectorRef: String
    var defaultAction: String
    var canApprove: Bool
    var recommendedReps: Int
    var stageScene: String
    var symbol: String
    var packId: String
    var origin: String
    var tags: [String]

    enum CodingKeys: String, CodingKey {
        case id, title, cue, modality, symbol, origin, tags
        case useFor = "use_for"
        case detectorRef = "detector_ref"
        case defaultAction = "default_action"
        case canApprove = "can_approve"
        case recommendedReps = "recommended_reps"
        case stageScene = "stage_scene"
        case packId = "pack_id"
    }

    init(
        id: String,
        title: String,
        cue: String = "",
        useFor: String = "",
        modality: String,
        detectorRef: String = "",
        defaultAction: String = "",
        canApprove: Bool = true,
        recommendedReps: Int = 2,
        stageScene: String = "ripple_pond",
        symbol: String = "sparkles",
        packId: String = "custom",
        origin: String = "built_in",
        tags: [String] = []
    ) {
        self.id = id
        self.title = title
        self.cue = cue
        self.useFor = useFor
        self.modality = modality
        self.detectorRef = detectorRef.isEmpty ? "\(modality):\(id)" : detectorRef
        self.defaultAction = defaultAction
        self.canApprove = canApprove
        self.recommendedReps = max(2, recommendedReps)
        self.stageScene = stageScene
        self.symbol = symbol
        self.packId = packId
        self.origin = origin
        self.tags = tags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? id.replacingOccurrences(of: "_", with: " ").capitalized
        cue = try c.decodeIfPresent(String.self, forKey: .cue) ?? "Perform \(title.lowercased())"
        useFor = try c.decodeIfPresent(String.self, forKey: .useFor) ?? ""
        modality = try c.decodeIfPresent(String.self, forKey: .modality) ?? "sound"
        detectorRef = try c.decodeIfPresent(String.self, forKey: .detectorRef) ?? "\(modality):\(id)"
        defaultAction = try c.decodeIfPresent(String.self, forKey: .defaultAction) ?? ""
        let rawCanApprove = try c.decodeIfPresent(Bool.self, forKey: .canApprove) ?? true
        canApprove = Self.impulsiveBlockedIDs.contains(id.lowercased()) ? false : rawCanApprove
        recommendedReps = max(2, try c.decodeIfPresent(Int.self, forKey: .recommendedReps) ?? 2)
        stageScene = try c.decodeIfPresent(String.self, forKey: .stageScene) ?? "ripple_pond"
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? Self.defaultSymbol(for: modality)
        packId = try c.decodeIfPresent(String.self, forKey: .packId) ?? "custom"
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? "built_in"
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    }

    /// Built-in impulsive sounds that sound like a key press never approve risky steps.
    static let impulsiveBlockedIDs: Set<String> = ["single_snap", "double_snap", "triple_snap", "tongue_click"]

    /// Normalized key used when matching live sensor/detector events.
    var matchKey: String {
        if let idx = detectorRef.firstIndex(of: ":") {
            return String(detectorRef[detectorRef.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return id
    }

    var isSound: Bool { modality.lowercased() == "sound" }
    var isHand: Bool { ["hand", "hand_gesture"].contains(modality.lowercased()) }
    var isEyeOrHead: Bool { ["eye", "head", "face"].contains(modality.lowercased()) }

    static func modalityLabel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "all": return "All"
        case "sound": return "Sound"
        case "hand", "hand_gesture": return "Hands"
        case "eye": return "Eyes"
        case "head": return "Head"
        case "face": return "Face"
        case "silent_speech": return "Silent shortcuts"
        case "watch": return "Watch"
        case "stem": return "AirPods"
        default:
            return raw
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .capitalized
        }
    }

    static func defaultSymbol(for modality: String) -> String {
        switch modality.lowercased() {
        case "sound": return "waveform"
        case "hand", "hand_gesture": return "hand.raised"
        case "eye": return "eye"
        case "head": return "person.wave.2"
        case "silent_speech": return "airpodspro"
        case "watch": return "applewatch"
        default: return "sparkles"
        }
    }
}

struct GesturePoolDocument: Equatable, Codable, Sendable {
    var schema: String
    var packs: [GesturePoolPack]
    var templates: [GesturePoolTemplate]

    init(schema: String = "trillion.gesture-pool.v1", packs: [GesturePoolPack] = [], templates: [GesturePoolTemplate] = []) {
        self.schema = schema
        self.packs = packs
        self.templates = templates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? "trillion.gesture-pool.v1"
        packs = try c.decodeIfPresent([GesturePoolPack].self, forKey: .packs) ?? []
        templates = try c.decodeIfPresent([GesturePoolTemplate].self, forKey: .templates) ?? []
    }
}

// MARK: - Guilt-Free Habit Store (`~/.xdive/gesture-habits.json`, lesson:L247 Step 4)

struct GestureHabitRecord: Identifiable, Equatable, Codable, Sendable {
    var id: String { templateId }
    var templateId: String
    var practicedReps: Int
    var targetReps: Int
    var completedRealWalkthrough: Bool
    var lastPracticedISO: String
    var remindedOnce: Bool

    var isMastered: Bool { practicedReps >= max(2, targetReps) }
}

struct GestureHabitsDocument: Equatable, Codable, Sendable {
    var schema: String = "trillion.gesture-habits.v1"
    var records: [GestureHabitRecord] = []
}

@MainActor
final class GestureHabitStore: ObservableObject {
    static let shared = GestureHabitStore()

    @Published private(set) var records: [String: GestureHabitRecord] = [:]
    let fileURL: URL

    nonisolated static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/gesture-habits.json")
    }

    init(fileURL: URL = GestureHabitStore.defaultFileURL) {
        self.fileURL = fileURL
        load()
    }

    func record(for templateId: String) -> GestureHabitRecord? {
        records[templateId.lowercased()]
    }

    func isMastered(_ templateId: String) -> Bool {
        record(for: templateId)?.isMastered ?? false
    }

    var masteredCount: Int {
        records.values.filter(\.isMastered).count
    }

    func recordPracticeCompletion(templateId: String, reps: Int, targetReps: Int, isReal: Bool) {
        let key = templateId.lowercased()
        let prev = records[key]
        let nextReps = max(prev?.practicedReps ?? 0, reps)
        let nextTarget = max(2, targetReps)
        let item = GestureHabitRecord(
            templateId: templateId,
            practicedReps: nextReps,
            targetReps: nextTarget,
            completedRealWalkthrough: (prev?.completedRealWalkthrough ?? false) || (isReal && nextReps >= nextTarget),
            lastPracticedISO: ISO8601DateFormatter().string(from: Date()),
            remindedOnce: prev?.remindedOnce ?? false
        )
        records[key] = item
        save()
    }

    func markRemindedOnce(templateId: String) {
        let key = templateId.lowercased()
        guard var existing = records[key] else { return }
        existing.remindedOnce = true
        records[key] = existing
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let doc = try? JSONDecoder().decode(GestureHabitsDocument.self, from: data) else {
            return
        }
        records = Dictionary(doc.records.map { ($0.templateId.lowercased(), $0) }) { $0.practicedReps >= $1.practicedReps ? $0 : $1 }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let doc = GestureHabitsDocument(records: records.values.sorted { $0.templateId < $1.templateId })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(doc) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

// MARK: - Open-DATA Gesture Catalog Loader

@MainActor
final class GesturePoolCatalog: ObservableObject {
    static let shared = GesturePoolCatalog()

    static let canonicalToolPath = "tools/share-cursors-between-people-and-computers/read-data/gesture-template-pool.json"

    @Published private(set) var packs: [GesturePoolPack] = []
    @Published private(set) var templates: [GesturePoolTemplate] = []
    @Published var problem: String?

    let xdiveDir: URL
    private let canonicalDataProvider: () -> Data?

    init(
        xdiveDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive"),
        canonicalDataProvider: (() -> Data?)? = nil
    ) {
        self.xdiveDir = xdiveDir
        self.canonicalDataProvider = canonicalDataProvider ?? {
            OpenToolDataLocator.discoverJSON(relativePath: GesturePoolCatalog.canonicalToolPath)
        }
        reload()
    }

    var packsDir: URL { xdiveDir.appendingPathComponent("gesture-packs", isDirectory: true) }
    var userPoolURL: URL { xdiveDir.appendingPathComponent("gesture-pool.json") }
    var customSoundsURL: URL { xdiveDir.appendingPathComponent("sound-gestures.json") }

    /// Dynamically derived filter lenses from the loaded open DATA (ZERO closed enums).
    var availableModalities: [String] {
        var seen: Set<String> = []
        var ordered: [String] = ["all"]
        for t in templates {
            let norm = t.modality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty, seen.insert(norm).inserted {
                ordered.append(norm)
            }
        }
        return ordered
    }

    func reload() {
        var mergedPacks: [GesturePoolPack] = []
        var mergedTemplates: [GesturePoolTemplate] = []

        func merge(_ doc: GesturePoolDocument) {
            for p in doc.packs {
                mergedPacks.removeAll { $0.id.caseInsensitiveCompare(p.id) == .orderedSame }
                mergedPacks.append(p)
            }
            for t in doc.templates {
                mergedTemplates.removeAll { $0.id.caseInsensitiveCompare(t.id) == .orderedSame }
                mergedTemplates.append(t)
            }
        }

        // 1. Canonical shipped catalog (discovered on disk, else embedded fallback)
        if let raw = canonicalDataProvider(),
           let doc = try? JSONDecoder().decode(GesturePoolDocument.self, from: raw),
           !doc.templates.isEmpty {
            merge(doc)
        } else {
            merge(Self.embeddedFallbackCatalog)
        }

        // 2. Drop-in community / AI / marketplace packs in `~/.xdive/gesture-packs/*.json`
        if let files = try? FileManager.default.contentsOfDirectory(at: packsDir, includingPropertiesForKeys: nil) {
            for file in files.filter({ $0.pathExtension.lowercased() == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if let raw = try? Data(contentsOf: file),
                   let doc = try? JSONDecoder().decode(GesturePoolDocument.self, from: raw) {
                    merge(doc)
                }
            }
        }

        // 3. Optional user overlay `~/.xdive/gesture-pool.json`
        if let raw = try? Data(contentsOf: userPoolURL),
           let doc = try? JSONDecoder().decode(GesturePoolDocument.self, from: raw) {
            merge(doc)
        }

        // 4. User-recorded 3-take custom sounds from `~/.xdive/sound-gestures.json`
        struct CustomSoundsDoc: Decodable {
            struct Entry: Decodable { let id: String, label, description, action: String? }
            let templates: [Entry]
        }
        if let raw = try? Data(contentsOf: customSoundsURL),
           let custom = try? JSONDecoder().decode(CustomSoundsDoc.self, from: raw),
           !custom.templates.isEmpty {
            if !mergedPacks.contains(where: { $0.id == "your-recordings" }) {
                mergedPacks.append(GesturePoolPack(
                    id: "your-recordings",
                    title: "Your recorded sounds",
                    summary: "Custom sounds you taught xdive in 3 takes.",
                    origin: "custom"
                ))
            }
            for entry in custom.templates {
                let tpl = GesturePoolTemplate(
                    id: entry.id,
                    title: (entry.label ?? "").isEmpty ? entry.id.replacingOccurrences(of: "_", with: " ").capitalized : entry.label!,
                    cue: "Your recorded 3-take sound",
                    useFor: (entry.description ?? "").isEmpty ? "A custom sound you taught xdive yourself." : entry.description!,
                    modality: "sound",
                    detectorRef: "sound:\(entry.id)",
                    defaultAction: entry.action ?? "",
                    canApprove: true,
                    recommendedReps: 2,
                    stageScene: "ripple_pond",
                    symbol: "waveform.badge.mic",
                    packId: "your-recordings",
                    origin: "custom",
                    tags: ["custom", "recorded"]
                )
                mergedTemplates.removeAll { $0.id.caseInsensitiveCompare(tpl.id) == .orderedSame }
                mergedTemplates.append(tpl)
            }
        }

        packs = mergedPacks
        templates = mergedTemplates
    }

    /// Installs any open-DATA JSON pack file directly into `~/.xdive/gesture-packs/` and reloads.
    @discardableResult
    func installPackFile(at sourceURL: URL) -> GesturePoolDocument? {
        do {
            let data = try Data(contentsOf: sourceURL)
            let doc = try JSONDecoder().decode(GesturePoolDocument.self, from: data)
            guard !doc.templates.isEmpty else {
                problem = "That pack has no gestures inside it."
                return nil
            }
            try FileManager.default.createDirectory(at: packsDir, withIntermediateDirectories: true)
            let rawStem = doc.packs.first?.id ?? sourceURL.deletingPathExtension().lastPathComponent
            let cleanStem = rawStem.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
            let fileName = (cleanStem.isEmpty ? "custom_pack" : cleanStem) + ".json"
            let dest = packsDir.appendingPathComponent(fileName)
            try data.write(to: dest, options: .atomic)
            problem = nil
            reload()
            return doc
        } catch {
            problem = "Couldn't read that gesture pack. Check that it is valid JSON."
            return nil
        }
    }

    static let embeddedFallbackCatalog = GesturePoolDocument(
        packs: [
            GesturePoolPack(id: "whistles-and-calls", title: "Whistles & calls", summary: "Rising, falling, and two-note whistles.", origin: "built_in"),
            GesturePoolPack(id: "snaps-and-taps", title: "Snaps, knocks & hush", summary: "Desk knocks, claps, snaps, and shhh.", origin: "built_in"),
            GesturePoolPack(id: "hands-in-air", title: "Hands in view", summary: "Pinch, open palm, tap, point, and flick.", origin: "built_in"),
            GesturePoolPack(id: "eyes-and-head", title: "Eyes & head", summary: "Blinks, winks, nods, and head shakes.", origin: "built_in"),
        ],
        templates: [
            GesturePoolTemplate(id: "whistle_up", title: "Whistle up", cue: "Short whistle gliding up", useFor: "Open quick message without touching the keyboard.", modality: "sound", detectorRef: "sound:whistle_up", defaultAction: "coordinator.focus", canApprove: true, recommendedReps: 2, stageScene: "pitch_ribbon_up", symbol: "wind", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "whistle_down", title: "Whistle down", cue: "Short whistle gliding down", useFor: "Tuck xdive neatly back into the menu bar when you want a clear screen.", modality: "sound", detectorRef: "sound:whistle_down", defaultAction: "dock", canApprove: true, recommendedReps: 2, stageScene: "pitch_ribbon_down", symbol: "arrow.down.right", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "two_note_whistle", title: "Two-note call", cue: "Two short whistled notes", useFor: "Pull up every screen your AIs are showing in one glance.", modality: "sound", detectorRef: "sound:two_note_whistle", defaultAction: "show_everyone", canApprove: true, recommendedReps: 2, stageScene: "pitch_ribbon_two", symbol: "music.note", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "desk_knock", title: "Desk knock", cue: "Two crisp knocks on wood", useFor: "Wake live listening or mute it again with a knock on your desk.", modality: "sound", detectorRef: "sound:desk_knock", defaultAction: "talk.toggle", canApprove: true, recommendedReps: 2, stageScene: "desk_bell", symbol: "hand.tap", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "shhh", title: "Shhh", cue: "Soft sustained shhh", useFor: "Quiet every speaking AI in the room immediately when someone walks in.", modality: "sound", detectorRef: "sound:shhh", defaultAction: "audio.mute_all", canApprove: true, recommendedReps: 2, stageScene: "curtain_hush", symbol: "speaker.slash", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "triple_clap", title: "Triple clap", cue: "Three sharp claps", useFor: "Emergency stop that halts hands, motion, and active speech right away.", modality: "sound", detectorRef: "sound:triple_clap", defaultAction: "control.emergency_stop", canApprove: true, recommendedReps: 2, stageScene: "desk_bell", symbol: "hands.clap", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "double_snap", title: "Double snap", cue: "Two crisp finger snaps", useFor: "Flip live listening or open quick message with two quick snaps.", modality: "sound", detectorRef: "sound:double_snap", defaultAction: "toggle_live", canApprove: false, recommendedReps: 2, stageScene: "ripple_pond", symbol: "sparkles", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "pinch", title: "Pinch", cue: "Touch thumb and index finger together", useFor: "Approve a pending question or grab an active cursor from across the desk.", modality: "hand_gesture", detectorRef: "hand:pinch", defaultAction: "approve_pending", canApprove: true, recommendedReps: 2, stageScene: "hand_spark", symbol: "hand.pinch", packId: "hands-in-air"),
            GesturePoolTemplate(id: "open_palm", title: "Open palm", cue: "Hold your open hand up toward the camera", useFor: "Pause your microphone cleanly whenever someone starts talking to you.", modality: "hand_gesture", detectorRef: "hand:open_palm", defaultAction: "pause_mic", canApprove: true, recommendedReps: 2, stageScene: "hand_spark", symbol: "hand.raised", packId: "hands-in-air"),
            GesturePoolTemplate(id: "wrist_flick", title: "Wrist flick", cue: "Quick horizontal flick of your wrist", useFor: "Wave away a question or dismiss a suggestion without reaching for the mouse.", modality: "hand_gesture", detectorRef: "hand:wrist_flick", defaultAction: "dismiss_pending", canApprove: true, recommendedReps: 2, stageScene: "hand_spark", symbol: "hand.wave", packId: "hands-in-air"),
            GesturePoolTemplate(id: "double_blink", title: "Double blink", cue: "Two deliberate quick blinks", useFor: "Double-click right where your eyes rest on screen.", modality: "eye", detectorRef: "eye:double_blink", defaultAction: "pointer.double_click_at_gaze", canApprove: true, recommendedReps: 2, stageScene: "iris_halo", symbol: "eyes", packId: "eyes-and-head"),
            GesturePoolTemplate(id: "head_nod_yes", title: "Head nod", cue: "Two natural nods yes", useFor: "Confirm a question hands-free when your hands are busy.", modality: "head", detectorRef: "head:head_nod_yes", defaultAction: "approve_pending", canApprove: true, recommendedReps: 2, stageScene: "compass_beam", symbol: "person.wave.2", packId: "eyes-and-head"),
        ]
    )
}

// MARK: - Live Walkthrough Sensor Event Bus (Intercepts Safely During Practice)

@MainActor
final class GestureWalkthroughEventBus {
    static let shared = GestureWalkthroughEventBus()

    /// While non-nil, live gesture detections route to the active Do-It-Twice walkthrough
    /// instead of firing real destructive desktop actions or approvals.
    var activeHandler: ((_ modality: String, _ key: String, _ label: String?) -> Bool)?

    /// Returns true if the walkthrough consumed this detection in safe practice mode.
    func intercept(modality: String, key: String, label: String? = nil) -> Bool {
        activeHandler?(modality, key, label) ?? false
    }
}

// MARK: - Interactive Do-It-Twice Walkthrough State Machine (lesson:L247)

enum GestureWalkthroughPhase: Equatable, Sendable {
    case browsing
    case practicing(rep: Int, target: Int, feedback: String?)
    case completed(realReps: Int)
    case recordingCustom
}

@MainActor
final class GestureWalkthroughSession: ObservableObject {
    typealias AskService = ([String: Any]) async throws -> [String: Any]

    @Published var selectedModality: String = "all"
    @Published var selectedTemplateID: String = ""
    @Published var selectedAction: String = ""
    @Published var phase: GestureWalkthroughPhase = .browsing
    @Published var liveSignalLevel: Double = 0
    @Published var ripplePulseToken: Int = 0
    @Published var permissionBlocked: String? = nil // "mic" | "camera"
    @Published var statusMessage: String? = nil

    let catalog: GesturePoolCatalog
    let habits: GestureHabitStore
    let triggers: ProfileTriggersStore
    let gazeStore: MultimodalGazeGesturesStore
    let soundLesson: SoundLesson

    private let askService: AskService
    private let listenMic: SoundLesson.Listen
    private let requestMicAccess: () async -> Bool
    private var stopMic: (() -> Void)?
    private var micTask: Task<Void, Never>?
    private var isHeadlessStatic: Bool

    init(
        catalog: GesturePoolCatalog? = nil,
        habits: GestureHabitStore? = nil,
        triggers: ProfileTriggersStore,
        gazeStore: MultimodalGazeGesturesStore? = nil,
        soundLesson: SoundLesson,
        askService: @escaping AskService,
        listenMic: @escaping SoundLesson.Listen,
        requestMicAccess: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        initialTemplateID: String? = nil,
        initialPhase: GestureWalkthroughPhase = .browsing,
        isHeadlessStatic: Bool = false
    ) {
        let resolvedCatalog = catalog ?? .shared
        let resolvedHabits = habits ?? .shared
        let resolvedGaze = gazeStore ?? .shared
        self.catalog = resolvedCatalog
        self.habits = resolvedHabits
        self.triggers = triggers
        self.gazeStore = resolvedGaze
        self.soundLesson = soundLesson
        self.askService = askService
        self.listenMic = listenMic
        self.requestMicAccess = requestMicAccess
        self.isHeadlessStatic = isHeadlessStatic

        let initial = initialTemplateID.flatMap { id in resolvedCatalog.templates.first { $0.id == id } } ?? resolvedCatalog.templates.first
        if let initial {
            self.selectedTemplateID = initial.id
            self.selectedAction = currentBoundAction(for: initial) ?? initial.defaultAction
        }
        self.phase = initialPhase
    }

    var filteredTemplates: [GesturePoolTemplate] {
        if selectedModality == "all" { return catalog.templates }
        return catalog.templates.filter { $0.modality.caseInsensitiveCompare(selectedModality) == .orderedSame }
    }

    var selectedTemplate: GesturePoolTemplate? {
        catalog.templates.first { $0.id == selectedTemplateID } ?? filteredTemplates.first ?? catalog.templates.first
    }

    func selectModality(_ modality: String) {
        stopPractice()
        selectedModality = modality
        if let current = selectedTemplate,
           modality == "all" || current.modality.caseInsensitiveCompare(modality) == .orderedSame {
            return
        }
        if let first = filteredTemplates.first {
            selectTemplate(first)
        }
    }

    func selectTemplate(_ template: GesturePoolTemplate) {
        stopPractice()
        selectedTemplateID = template.id
        selectedAction = currentBoundAction(for: template) ?? template.defaultAction
        permissionBlocked = nil
        statusMessage = nil
        phase = .browsing
    }

    func currentBoundAction(for template: GesturePoolTemplate) -> String? {
        if template.isEyeOrHead {
            if let det = gazeStore.detectors.first(where: { $0.id.caseInsensitiveCompare(template.matchKey) == .orderedSame }), det.enabled {
                return det.action
            }
            return nil
        }
        if let row = triggers.rows.first(where: {
            $0.enabled
            && $0.modality.caseInsensitiveCompare(template.modality) == .orderedSame
            && $0.match_key.caseInsensitiveCompare(template.matchKey) == .orderedSame
        }) {
            return row.operation
        }
        return nil
    }

    func isBound(_ template: GesturePoolTemplate) -> Bool {
        guard let op = currentBoundAction(for: template), !op.isEmpty else { return false }
        if template.isHand { return gazeStore.handGesturesEnabled }
        if template.isEyeOrHead { return gazeStore.gazeState.gazeEnabled }
        return true
    }

    var activeRepCount: Int {
        switch phase {
        case .browsing, .recordingCustom: return 0
        case .practicing(let rep, _, _): return rep
        case .completed(let reps): return max(2, reps)
        }
    }

    var targetRepCount: Int {
        selectedTemplate?.recommendedReps ?? 2
    }

    /// Starts the interactive Do-It-Twice practice session on the live stage.
    func startPractice() {
        guard let tpl = selectedTemplate else { return }
        stopPractice()
        permissionBlocked = nil
        statusMessage = nil
        let target = max(2, tpl.recommendedReps)
        phase = .practicing(rep: 0, target: target, feedback: nil)

        // Hook live walkthrough event bus so camera/sound events safely advance practice
        // without firing real desktop actions.
        GestureWalkthroughEventBus.shared.activeHandler = { [weak self] modality, key, label in
            guard let self else { return false }
            return self.handleObservedDetection(modality: modality, key: key, label: label, isReal: true)
        }

        guard !isHeadlessStatic else { return }

        if tpl.isSound {
            micTask = Task { [weak self] in
                await self?.listenForSoundPractice(target: tpl)
            }
        } else if tpl.isHand || tpl.isEyeOrHead {
            let status = gazeStore.visionTracker.permission()
            if status == .denied || status == .restricted {
                permissionBlocked = "camera"
                phase = .practicing(rep: 0, target: target, feedback: "Allow camera access in System Settings to try this live.")
                return
            }
            if tpl.isHand && !gazeStore.handGesturesEnabled {
                gazeStore.setHandGesturesEnabled(true)
            }
            if tpl.isEyeOrHead && !gazeStore.gazeState.gazeEnabled {
                gazeStore.setGazeEnabled(true)
            }
        }
    }

    func stopPractice() {
        micTask?.cancel()
        micTask = nil
        stopMic?()
        stopMic = nil
        soundLesson.stop()
        liveSignalLevel = 0
        GestureWalkthroughEventBus.shared.activeHandler = nil
        if case .practicing = phase {
            phase = .browsing
        } else if case .recordingCustom = phase {
            phase = .browsing
        }
    }

    /// Handles one real (or simulated preview) detection during `.practicing`.
    /// Returns true if consumed by the walkthrough.
    @discardableResult
    func handleObservedDetection(modality: String, key: String, label: String?, isReal: Bool) -> Bool {
        guard case .practicing(let rep, let target, _) = phase,
              let tpl = selectedTemplate else {
            return false
        }
        let keyMatches = key.caseInsensitiveCompare(tpl.matchKey) == .orderedSame
            || key.caseInsensitiveCompare(tpl.id) == .orderedSame
        guard keyMatches else {
            let fallback = key.replacingOccurrences(of: "_", with: " ")
            let heardName = (label?.isEmpty == false ? label! : (fallback.prefix(1).uppercased() + fallback.dropFirst()))
            phase = .practicing(rep: rep, target: target, feedback: "Heard \(heardName). Try \(tpl.title) instead.")
            return true
        }

        let nextRep = rep + 1
        ripplePulseToken += 1
        if nextRep >= target {
            stopPractice()
            bindSelectedGesture(markMasteredReps: nextRep, isReal: isReal)
            phase = .completed(realReps: nextRep)
            let verb = GestureActionCopy.verbPhrase(for: effectiveAction(for: tpl))
            statusMessage = isReal
                ? "Saved. \(tpl.title) anytime to \(verb)."
                : "\(tpl.title) is on. Try it live once when your mic or camera is free."
        } else {
            // Exact lesson:L247 step 3: after Rep 1 succeeds, prompt Rep 2 with less scaffolding.
            phase = .practicing(rep: nextRep, target: target, feedback: "Got it. One more time, your own way.")
        }
        return true
    }

    /// Safe silent-room / accessibility preview of one rep (honestly tracked as preview vs real).
    func simulateOnePracticeRep() {
        guard let tpl = selectedTemplate else { return }
        if case .browsing = phase {
            phase = .practicing(rep: 0, target: max(2, tpl.recommendedReps), feedback: nil)
        }
        _ = handleObservedDetection(modality: tpl.modality, key: tpl.matchKey, label: tpl.title, isReal: false)
    }

    /// One-click skip for experienced users (lesson:L247: "Whoever can do it already walks past, with one press").
    func turnOnWithoutPractice() {
        guard let tpl = selectedTemplate else { return }
        stopPractice()
        bindSelectedGesture(markMasteredReps: 0, isReal: false)
        statusMessage = "\(tpl.title) is on: \(GestureActionCopy.verbPhrase(for: effectiveAction(for: tpl)))."
        phase = .browsing
    }

    func turnOffSelected() {
        guard let tpl = selectedTemplate else { return }
        stopPractice()
        if tpl.isEyeOrHead {
            gazeStore.toggleDetector(id: tpl.matchKey, enabled: false)
        } else {
            let matching = triggers.bindings.filter {
                $0.modality.caseInsensitiveCompare(tpl.modality) == .orderedSame
                && $0.match_key.caseInsensitiveCompare(tpl.matchKey) == .orderedSame
            }
            for row in matching {
                _ = triggers.remove(id: row.id)
            }
            if tpl.isSound, !tpl.defaultAction.isEmpty {
                let disabled = ProfileTriggerBinding(
                    id: "sound-\(tpl.id)",
                    label: tpl.title,
                    modality: "sound",
                    match_key: tpl.matchKey,
                    operation: effectiveAction(for: tpl),
                    enabled: false,
                    custom: false
                )
                _ = triggers.keep(disabled)
            }
        }
        statusMessage = "\(tpl.title) is off."
        phase = .browsing
    }

    func startCustomSoundRecording() {
        stopPractice()
        phase = .recordingCustom
    }

    func finishCustomSoundRecording(newSoundID: String) {
        catalog.reload()
        triggers.readSounds()
        if let created = catalog.templates.first(where: { $0.id == newSoundID }) {
            selectTemplate(created)
            habits.recordPracticeCompletion(templateId: created.id, reps: 3, targetReps: 2, isReal: true)
            phase = .completed(realReps: 3)
            statusMessage = "\(created.title) learned in 3 takes and ready to use."
        } else {
            phase = .browsing
        }
    }

    func effectiveAction(for template: GesturePoolTemplate) -> String {
        let chosen = selectedAction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty {
            if !template.canApprove && TriggerAction.name(of: chosen) == TriggerAction.name(of: "approve_pending") {
                return template.defaultAction.isEmpty ? "toggle_live" : template.defaultAction
            }
            return chosen
        }
        return template.defaultAction.isEmpty ? "toggle_live" : template.defaultAction
    }

    private func bindSelectedGesture(markMasteredReps reps: Int, isReal: Bool) {
        guard let tpl = selectedTemplate else { return }
        let op = effectiveAction(for: tpl)
        selectedAction = op

        if tpl.isEyeOrHead {
            if !gazeStore.gazeState.gazeEnabled {
                gazeStore.setGazeEnabled(true)
            }
            gazeStore.toggleDetector(id: tpl.matchKey, enabled: true)
        } else {
            let binding = ProfileTriggerBinding(
                id: "pool-\(tpl.modality)-\(tpl.id)",
                label: tpl.title,
                modality: tpl.modality,
                match_key: tpl.matchKey,
                operation: op,
                enabled: true,
                custom: tpl.origin != "built_in"
            )
            _ = triggers.keep(binding)
            if tpl.isHand && !gazeStore.handGesturesEnabled {
                gazeStore.setHandGesturesEnabled(true)
            }
        }

        if reps > 0 {
            habits.recordPracticeCompletion(templateId: tpl.id, reps: reps, targetReps: tpl.recommendedReps, isReal: isReal)
        }
    }

    private func listenForSoundPractice(target: GesturePoolTemplate) async {
        guard await requestMicAccess() else {
            guard !Task.isCancelled else { return }
            permissionBlocked = "mic"
            phase = .practicing(rep: 0, target: max(2, target.recommendedReps), feedback: "Allow microphone access in System Settings to try sound gestures.")
            return
        }
        guard !Task.isCancelled else { return }

        let (clips, continuation) = AsyncThrowingStream.makeStream(of: [Int16].self, throwing: Error.self)
        var cutter = SoundCut()
        stopMic = listenMic(
            { [weak self] chunk in
                let rms = Self.chunkRMS(chunk)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveSignalLevel = min(1.0, max(self.liveSignalLevel * 0.72, rms * 5.2))
                }
                if let burst = cutter.hear(chunk) {
                    continuation.yield(burst)
                }
            },
            { error in
                continuation.finish(throwing: error)
            }
        )
        defer {
            stopMic?()
            stopMic = nil
            liveSignalLevel = 0
        }

        do {
            for try await burst in clips {
                guard !Task.isCancelled else { return }
                let b64 = burst.withUnsafeBytes { Data($0) }.base64EncodedString()
                let reply = try? await askService([
                    "op": "sound_gesture_practice_match",
                    "pcm16_b64": b64,
                    "sample_rate": SoundCut.rate,
                    "target_id": target.matchKey,
                ])
                guard !Task.isCancelled else { return }
                if let matched = reply?["matched"] as? Bool, matched,
                   let matchedID = reply?["template_id"] as? String {
                    let label = reply?["label"] as? String
                    _ = handleObservedDetection(modality: "sound", key: matchedID, label: label, isReal: true)
                    if case .completed = phase { return }
                } else if case .practicing(let rep, let goal, _) = phase {
                    phase = .practicing(rep: rep, target: goal, feedback: "Heard a sound. Try \(target.cue.lowercased()).")
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            statusMessage = "Couldn't read from the microphone. Try again."
        }
    }

    private nonisolated static func chunkRMS(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sumSq = samples.reduce(0.0) { acc, s in
            let v = Double(s) / Double(Int16.max)
            return acc + v * v
        }
        return (sumSq / Double(samples.count)).squareRoot()
    }
}

// MARK: - Living Gesture Studio & Interactive Walkthrough View (Harmonized Light & Dark, Zero Card Wall)

struct GesturePoolStudioView: View {
    @ObservedObject var session: GestureWalkthroughSession
    @ObservedObject var catalog: GesturePoolCatalog
    @ObservedObject var habits: GestureHabitStore
    @ObservedObject var soundLesson: SoundLesson
    let onClose: () -> Void

    @ViewState private var customSoundName = ""
    @ViewState private var showingImporter = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.profileShotStatic) private var isStatic

    init(session: GestureWalkthroughSession, onClose: @escaping () -> Void) {
        self.session = session
        self.catalog = session.catalog
        self.habits = session.habits
        self.soundLesson = session.soundLesson
        self.onClose = onClose
    }

    private var isDark: Bool { colorScheme == .dark }

    /// Warm gold accent calibrated for strong contrast on both Warm Paper (light) and Warm Obsidian (dark).
    private var stageAccent: Color {
        isDark ? Color(red: 0.94, green: 0.77, blue: 0.36) : Color(red: 0.73, green: 0.48, blue: 0.09)
    }

    private var stagePrimaryInk: Color {
        isDark ? Color(red: 0.97, green: 0.95, blue: 0.91) : Color(red: 0.13, green: 0.11, blue: 0.09)
    }

    private var stageSecondaryInk: Color {
        isDark ? Color(red: 0.78, green: 0.75, blue: 0.70) : Color(red: 0.36, green: 0.33, blue: 0.28)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s16) {
            headerBar
            modalityLensStrip
            if let tpl = session.selectedTemplate {
                livingSignalStage(for: tpl)
            }
            horizontalGestureDial
            if let problem = catalog.problem ?? soundLesson.problem {
                NoticeLine(problem, symbol: "exclamationmark.triangle", isProblem: true, close: { catalog.problem = nil })
            }
        }
        .padding(Theme.Space.s20)
        .frame(width: 660)
        .background(P.surface)
        .onDisappear { session.stopPractice() }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let installed = catalog.installPackFile(at: url),
                   let first = installed.templates.first {
                    session.selectModality("all")
                    session.selectTemplate(first)
                    session.statusMessage = "Added \(installed.templates.count) gestures."
                }
            }
        }
    }

    // MARK: Top Bar

    private var headerBar: some View {
        HStack(spacing: Theme.Space.s8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Gestures")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(P.ink)
                Text("Pick one, do it twice, and it stays yours.")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            }
            Spacer(minLength: 8)
            ScreenLookTactileButton(
                title: "Import pack",
                symbol: "square.and.arrow.down",
                variant: .secondary,
                accessibilityLabelText: "Add a gesture pack JSON file"
            ) {
                showingImporter = true
            }
            ScreenLookTactileButton(
                title: "Record sound",
                symbol: "mic",
                variant: .secondary,
                accessibilityLabelText: "Teach xdive a new sound of your own in 3 takes"
            ) {
                customSoundName = ""
                session.startCustomSoundRecording()
            }
            ScreenLookTactileButton(title: "Done", variant: .secondary, action: onClose)
                .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: Dynamic Open-DATA Modality Lens Strip (Zero Closed Enum)

    private var modalityLensStrip: some View {
        let strip = HStack(spacing: Theme.Space.s6) {
            ForEach(catalog.availableModalities, id: \.self) { mod in
                let active = session.selectedModality.caseInsensitiveCompare(mod) == .orderedSame
                Button {
                    withAnimation(reduceMotion ? .none : Theme.Motion.snappy) {
                        session.selectModality(mod)
                    }
                } label: {
                    Text(GesturePoolTemplate.modalityLabel(mod))
                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? P.ink : P.ink2)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(active ? P.glassWell : Color.clear)
                        )
                        .overlay(
                            Capsule().strokeBorder(active ? P.glassBorder : Color.clear, lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Filter gestures: \(GesturePoolTemplate.modalityLabel(mod))")
            }
        }
        return Group {
            if isStatic {
                strip
            } else {
                ScrollView(.horizontal, showsIndicators: false) { strip }
            }
        }
    }

    // MARK: Hero Live Gesture-Physics Stage (Harmonized Warm Paper Light / Warm Obsidian Dark)

    private func livingSignalStage(for template: GesturePoolTemplate) -> some View {
        let isPracticing: Bool = {
            if case .practicing = session.phase { return true }
            return false
        }()
        let isCompleted: Bool = {
            if case .completed = session.phase { return true }
            return false
        }()
        let isRecording: Bool = {
            if case .recordingCustom = session.phase { return true }
            return false
        }()

        let stageGradientColors: [Color] = isDark
            ? [
                Color(red: 0.115, green: 0.105, blue: 0.098),
                Color(red: 0.072, green: 0.066, blue: 0.062),
            ]
            : [
                Color(red: 0.965, green: 0.945, blue: 0.908),
                Color(red: 0.922, green: 0.892, blue: 0.840),
            ]

        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                LinearGradient(
                    colors: stageGradientColors,
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Live gesture-physics visualizer matching the active modality
                SignalStageSceneCanvas(
                    scene: isRecording ? "ripple_pond" : template.stageScene,
                    symbol: isRecording ? "waveform.badge.mic" : template.symbol,
                    litCount: isRecording ? (soundLesson.heard ?? 0) : session.activeRepCount,
                    targetCount: isRecording ? SoundLesson.times : session.targetRepCount,
                    isListening: isPracticing || soundLesson.heard != nil,
                    signalLevel: session.liveSignalLevel,
                    pulseToken: session.ripplePulseToken,
                    isDark: isDark,
                    reduceMotion: reduceMotion || isStatic
                )

                // Top status pill + tactile Rep Lock Marks
                HStack(alignment: .center) {
                    stageTopBadge(template: template, isPracticing: isPracticing, isCompleted: isCompleted, isRecording: isRecording)
                    Spacer()
                    practiceRepLockCluster(
                        lit: isRecording ? (soundLesson.heard ?? 0) : session.activeRepCount,
                        total: isRecording ? SoundLesson.times : session.targetRepCount,
                        listening: isPracticing || soundLesson.heard != nil
                    )
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)

                // Bottom-left living title & plain guidance
                VStack(alignment: .leading, spacing: 4) {
                    Spacer()
                    if isRecording {
                        Text(soundLesson.heard == nil ? "Teach xdive a new sound" : "Listening for take \((soundLesson.heard ?? 0) + 1) of \(SoundLesson.times)")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(stagePrimaryInk)
                        Text(soundLesson.heard == nil ? "Name it, press Record, and make the sound 3 times." : "Make the same sound clearly once more.")
                            .font(.system(size: 13))
                            .foregroundStyle(stageSecondaryInk)
                    } else {
                        Text(template.title)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(stagePrimaryInk)
                        Text(stageGuidanceLine(for: template))
                            .font(.system(size: 13, weight: isPracticing || isCompleted ? .medium : .regular))
                            .foregroundStyle(isCompleted ? stageAccent : stageSecondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
            .frame(height: 220)
            .clipped()

            // Subtle divider separating the live canvas from the action shelf
            Rectangle()
                .fill(isDark ? Color.white.opacity(0.08) : Color(red: 0.78, green: 0.73, blue: 0.65).opacity(0.45))
                .frame(height: 0.75)

            // Bottom Control Shelf (Plain-English Binding + One Main Action)
            VStack(alignment: .leading, spacing: Theme.Space.s12) {
                if isRecording {
                    customSoundRecorderControls
                } else {
                    if let blocked = session.permissionBlocked {
                        HStack(spacing: Theme.Space.s8) {
                            Image(systemName: blocked == "mic" ? "mic.slash" : "video.slash")
                                .foregroundStyle(P.cutaway)
                            Text(blocked == "mic" ? "Microphone access is off for xdive." : "Camera access is off for xdive.")
                                .font(T.caption)
                                .foregroundStyle(P.ink2)
                            Spacer()
                            ScreenLookTactileButton(title: "Open Settings", variant: .secondary) {
                                PermissionsModel.open(blocked == "mic" ? "Privacy_Microphone" : "Privacy_Camera")
                            }
                        }
                    }

                    HStack(spacing: Theme.Space.s8) {
                        Text("When you do this")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(P.ink2)

                        ScreenLookDropdown(
                            selection: Binding(
                                get: { session.selectedAction },
                                set: { session.selectedAction = $0 }
                            ),
                            options: GestureActionCopy.options(now: session.selectedAction, canAllow: template.canApprove),
                            placeholder: "Choose what happens",
                            minWidth: 200,
                            maxWidth: 248,
                            popoverMinWidth: 264,
                            accessibilityLabel: "What happens when you do \(template.title)"
                        )

                        Spacer(minLength: 8)

                        if isPracticing {
                            ScreenLookTactileButton(
                                title: "Test once",
                                variant: .secondary,
                                accessibilityLabelText: "Preview one step without your microphone or camera"
                            ) {
                                session.simulateOnePracticeRep()
                            }
                            ScreenLookTactileButton(title: "Stop", variant: .secondary) {
                                session.stopPractice()
                            }
                        } else if isCompleted {
                            ScreenLookTactileButton(title: "Practice again", variant: .secondary) {
                                session.startPractice()
                            }
                            ScreenLookTactileButton(title: "Try next", variant: .primary) {
                                selectNextUnmastered(after: template)
                            }
                        } else {
                            if session.isBound(template) {
                                ScreenLookTactileButton(title: "Turn off", variant: .secondary) {
                                    session.turnOffSelected()
                                }
                            } else {
                                ScreenLookTactileButton(
                                    title: "Just turn it on",
                                    variant: .secondary,
                                    accessibilityLabelText: "Turn this gesture on right away without practicing"
                                ) {
                                    session.turnOnWithoutPractice()
                                }
                            }
                            ScreenLookTactileButton(
                                title: habits.isMastered(template.id) ? "Practice again" : "Try it twice",
                                symbol: "play.fill",
                                variant: .primary,
                                accessibilityLabelText: "Perform \(template.title) twice so xdive confirms it"
                            ) {
                                session.startPractice()
                            }
                        }
                    }

                    if let note = session.statusMessage, !note.isEmpty {
                        Text(note)
                            .font(T.caption)
                            .foregroundStyle(P.ink2)
                    } else if !template.canApprove {
                        Text("This sound never approves risky actions, because a key press can sound the same.")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(isDark ? P.glassWell.opacity(0.65) : Color(red: 0.985, green: 0.975, blue: 0.955))
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(isDark ? P.glassBorder : Color(red: 0.80, green: 0.75, blue: 0.67).opacity(0.75), lineWidth: 0.75)
        )
    }

    private func stageTopBadge(template: GesturePoolTemplate, isPracticing: Bool, isCompleted: Bool, isRecording: Bool) -> some View {
        let label: String = {
            if isRecording { return "New sound · 3 takes" }
            if isCompleted { return "Saved · ready to use" }
            if isPracticing {
                let rep = session.activeRepCount
                return rep == 0 ? "Listening · step 1 of \(session.targetRepCount)" : "Listening · step \(rep + 1) of \(session.targetRepCount)"
            }
            if habits.isMastered(template.id) { return "\(GesturePoolTemplate.modalityLabel(template.modality)) · Practiced" }
            if session.isBound(template) { return "\(GesturePoolTemplate.modalityLabel(template.modality)) · On" }
            return GesturePoolTemplate.modalityLabel(template.modality)
        }()

        let badgeFill = isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.72)
        let badgeStroke = isDark ? Color.white.opacity(0.12) : Color(red: 0.76, green: 0.71, blue: 0.63).opacity(0.55)
        let badgeInk = isDark ? Color(red: 0.92, green: 0.89, blue: 0.84) : Color(red: 0.24, green: 0.21, blue: 0.17)

        return HStack(spacing: 6) {
            if isCompleted || habits.isMastered(template.id) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(stageAccent)
            } else if isPracticing || isRecording {
                Circle()
                    .fill(stageAccent)
                    .frame(width: 7, height: 7)
            }
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(badgeInk)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(badgeFill))
        .overlay(Capsule().strokeBorder(badgeStroke, lineWidth: 0.6))
    }

    private func practiceRepLockCluster(lit: Int, total: Int, listening: Bool) -> some View {
        let clusterFill = isDark ? Color.black.opacity(0.32) : Color.white.opacity(0.68)
        let clusterStroke = isDark ? Color.white.opacity(0.10) : Color(red: 0.76, green: 0.71, blue: 0.63).opacity(0.55)

        return HStack(spacing: 8) {
            ForEach(0..<max(2, total), id: \.self) { idx in
                let isLit = idx < lit
                let isCurrent = listening && idx == lit
                ZStack {
                    if isLit {
                        Circle()
                            .fill(stageAccent)
                            .frame(width: 18, height: 18)
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(isDark ? Color(red: 0.11, green: 0.09, blue: 0.07) : Color.white)
                    } else {
                        Circle()
                            .fill(isCurrent ? stageAccent.opacity(0.18) : Color.clear)
                            .frame(width: 18, height: 18)
                            .overlay(
                                Circle().strokeBorder(
                                    isCurrent ? stageAccent.opacity(0.75) : (isDark ? Color.white.opacity(0.24) : Color(red: 0.45, green: 0.40, blue: 0.33).opacity(0.38)),
                                    lineWidth: isCurrent ? 1.3 : 1.0
                                )
                            )
                    }
                }
                .accessibilityLabel(isLit ? "Practice step \(idx + 1) done" : "Practice step \(idx + 1) waiting")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(clusterFill))
        .overlay(Capsule().strokeBorder(clusterStroke, lineWidth: 0.6))
    }

    private func stageGuidanceLine(for template: GesturePoolTemplate) -> String {
        switch session.phase {
        case .browsing:
            return template.useFor.isEmpty ? template.cue : template.useFor
        case .practicing(let rep, _, let feedback):
            if let feedback, !feedback.isEmpty { return feedback }
            return rep == 0
                ? "Do it once now: \(template.cue.lowercased())."
                : "One more time, your own way."
        case .completed:
            let verb = GestureActionCopy.verbPhrase(for: session.effectiveAction(for: template))
            return "Saved. \(template.title) anytime to \(verb)."
        case .recordingCustom:
            return "Make the same sound 3 times so xdive learns it."
        }
    }

    private var customSoundRecorderControls: some View {
        HStack(spacing: Theme.Space.s8) {
            if let heard = soundLesson.heard {
                Text(heard == 0 ? "Make your sound \(SoundLesson.times) times" : "\(SoundLesson.times - heard) more to go")
                    .font(T.body)
                    .foregroundStyle(P.ink)
                Spacer()
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    session.stopPractice()
                }
            } else {
                ScreenLookTextField(placeholder: "Name your sound (e.g. Pen click)", text: $customSoundName) {
                    startRecordingCustomSound()
                }
                ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                    session.stopPractice()
                }
                ScreenLookTactileButton(title: "Record 3 takes", symbol: "mic.fill", variant: .primary) {
                    startRecordingCustomSound()
                }
                .disabledWhen(customSoundName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func startRecordingCustomSound() {
        let name = customSoundName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        Task {
            if let newID = await soundLesson.learn(name) {
                session.finishCustomSoundRecording(newSoundID: newID)
                customSoundName = ""
            }
        }
    }

    private func selectNextUnmastered(after current: GesturePoolTemplate) {
        let list = session.filteredTemplates
        guard !list.isEmpty else { return }
        if let idx = list.firstIndex(where: { $0.id == current.id }) {
            let tail = list[(idx + 1)...] + list[..<idx]
            if let next = tail.first(where: { !habits.isMastered($0.id) }) ?? tail.first {
                session.selectTemplate(next)
                return
            }
        }
        session.phase = .browsing
    }

    // MARK: Bottom Single-Row Horizontal Gesture Strip (Clean Scroll Peek & Unified Indicators)

    private var stripHeading: String {
        if session.selectedModality.caseInsensitiveCompare("all") == .orderedSame {
            return "All gestures"
        }
        return "\(GesturePoolTemplate.modalityLabel(session.selectedModality)) gestures"
    }

    private var horizontalGestureDial: some View {
        let visibleTemplates = session.filteredTemplates
        let hasMoreToScroll = visibleTemplates.count > 5

        return VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack {
                Text(stripHeading)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                Spacer()
                HStack(spacing: 5) {
                    Text("\(visibleTemplates.count) ready · \(habits.masteredCount) practiced")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                    if hasMoreToScroll {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(P.ink3.opacity(0.75))
                            .accessibilityHidden(true)
                    }
                }
            }

            let dialRow = HStack(spacing: Theme.Space.s8) {
                ForEach(isStatic ? Array(visibleTemplates.prefix(6)) : visibleTemplates) { tpl in
                    gestureMedallion(tpl)
                }
            }
            .padding(.vertical, 2)
            .padding(.trailing, hasMoreToScroll ? 28 : 0)

            Color.clear
                .frame(height: 76)
                .overlay(alignment: .leading) {
                    if isStatic {
                        dialRow
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            dialRow
                        }
                    }
                }
                .clipped()
                .overlay(alignment: .trailing) {
                    // Soft right-edge scroll fade so the 6th medallion peeks cleanly without expanding the window
                    if hasMoreToScroll {
                        LinearGradient(
                            colors: [P.surface.opacity(0), P.surface.opacity(0.90), P.surface],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 48)
                        .allowsHitTesting(false)
                    }
                }
        }
    }

    private func gestureMedallion(_ tpl: GesturePoolTemplate) -> some View {
        let selected = session.selectedTemplate?.id == tpl.id
        let mastered = habits.isMastered(tpl.id)
        let bound = session.isBound(tpl)

        return Button {
            withAnimation(reduceMotion ? .none : Theme.Motion.snappy) {
                session.selectTemplate(tpl)
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 4) {
                    Image(systemName: tpl.symbol)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(selected ? stageAccent : P.ink2)
                    Spacer(minLength: 4)
                    if mastered {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(stageAccent)
                            .accessibilityLabel("Practiced")
                    } else if bound {
                        Text("On")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(P.ink3)
                    }
                }
                Text(tpl.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Text(GesturePoolTemplate.modalityLabel(tpl.modality))
                    .font(.system(size: 10.5))
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(width: 112, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                    .fill(selected ? P.glassWell : P.glassWell.opacity(isDark ? 0.36 : 0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                    .strokeBorder(
                        selected ? stageAccent.opacity(0.82) : P.glassBorder.opacity(0.65),
                        lineWidth: selected ? 1.3 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tpl.title), \(GesturePoolTemplate.modalityLabel(tpl.modality))")
    }
}

// MARK: - Live Gesture-Physics Visualizer Canvas (Zero Houses/Windows — Pure Acoustic & Motion Physics)

private struct SignalStageSceneCanvas: View {
    let scene: String
    let symbol: String
    let litCount: Int
    let targetCount: Int
    let isListening: Bool
    let signalLevel: Double
    let pulseToken: Int
    let isDark: Bool
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let cx = w * 0.5
            let cy = h * 0.44
            let progress = min(1.0, Double(litCount) / Double(max(1, targetCount)))
            let energy = isListening ? max(0.24, signalLevel) : (0.12 + progress * 0.42)
            let accent = isDark
                ? Color(red: 0.95, green: 0.77, blue: 0.35)
                : Color(red: 0.76, green: 0.50, blue: 0.10)
            let secondary = isDark
                ? Color(red: 0.95, green: 0.91, blue: 0.84)
                : Color(red: 0.34, green: 0.29, blue: 0.22)

            ZStack {
                // Soft ambient studio light wash driven by live signal & rep progress
                RadialGradient(
                    colors: [
                        accent.opacity((isDark ? 0.10 : 0.08) + progress * (isDark ? 0.20 : 0.14) + energy * 0.10),
                        accent.opacity((isDark ? 0.03 : 0.02) + progress * 0.05),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.42),
                    startRadius: 10,
                    endRadius: max(w, h) * 0.58
                )

                Canvas { ctx, size in
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.44)

                    switch scene {
                    case "pitch_ribbon_up", "pitch_ribbon_down", "pitch_ribbon_two", "pitch_ribbon_steady", "window_lamp":
                        drawPitchRibbon(
                            ctx: &ctx,
                            size: size,
                            scene: scene,
                            accent: accent,
                            secondary: secondary,
                            progress: progress,
                            energy: energy
                        )

                    case "desk_bell", "ripple_pond":
                        // Tactile concentric acoustic shockwave rings + radial harmonic ticks
                        let tickCount = 24
                        for i in 0..<tickCount {
                            let angle = (Double(i) / Double(tickCount)) * .pi * 2.0
                            let innerR = 30.0 + energy * 8.0
                            let amp = (i % 3 == 0 ? 10.0 : 5.0) + energy * 10.0
                            var tick = Path()
                            tick.move(to: CGPoint(x: center.x + cos(angle) * innerR, y: center.y + sin(angle) * innerR))
                            tick.addLine(to: CGPoint(x: center.x + cos(angle) * (innerR + amp), y: center.y + sin(angle) * (innerR + amp)))
                            ctx.stroke(tick, with: .color(accent.opacity(0.18 + progress * 0.28)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                        }
                        for ring in 1...4 {
                            let baseR = CGFloat(ring) * 26.0 + CGFloat(energy) * 16.0
                            let rect = CGRect(x: center.x - baseR, y: center.y - baseR, width: baseR * 2, height: baseR * 2)
                            let opacity = max(0.08, (0.38 - Double(ring) * 0.07) + progress * 0.16)
                            ctx.stroke(Path(ellipseIn: rect), with: .color(accent.opacity(opacity)), lineWidth: ring == 1 ? 1.8 : 1.0)
                        }

                    case "curtain_hush":
                        // Acoustic noise-floor wave that physically flattens into serene calm
                        let amp = (1.0 - progress * 0.78) * (16.0 + energy * 16.0)
                        var wave = Path()
                        let steps = 48
                        for i in 0...steps {
                            let frac = Double(i) / Double(steps)
                            let x = size.width * (0.10 + frac * 0.80)
                            let env = sin(frac * .pi)
                            let y = center.y + sin(frac * .pi * 6.0) * amp * env
                            if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                            else { wave.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        ctx.stroke(wave, with: .color(accent.opacity(0.55 + progress * 0.30)), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                    case "iris_halo":
                        // Twin precision eye gaze apertures
                        for dx in [-44.0, 44.0] {
                            let p = CGPoint(x: center.x + dx, y: center.y)
                            let outer = CGRect(x: p.x - 24, y: p.y - 15, width: 48, height: 30)
                            let inner = CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)
                            ctx.stroke(Path(ellipseIn: outer), with: .color(secondary.opacity(0.32 + progress * 0.35)), lineWidth: 1.4)
                            ctx.fill(Path(ellipseIn: inner), with: .color(accent.opacity(0.35 + progress * 0.50)))
                        }

                    default:
                        // Hand spark & compass beam: tactile kinetic arc + horizon
                        for ring in 1...3 {
                            let r = CGFloat(ring) * 30.0 + CGFloat(energy) * 12.0
                            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                            ctx.stroke(Path(ellipseIn: rect), with: .color(secondary.opacity(0.14 + progress * 0.14)), lineWidth: 1.1)
                        }
                        var horizon = Path()
                        horizon.move(to: CGPoint(x: center.x - 90, y: center.y))
                        horizon.addLine(to: CGPoint(x: center.x + 90, y: center.y))
                        ctx.stroke(horizon, with: .color(accent.opacity(0.30 + progress * 0.38)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    }
                }

                // Crisp central symbol medallion for non-ribbon scenes
                if !scene.hasPrefix("pitch_ribbon") && scene != "window_lamp" && scene != "iris_halo" {
                    Image(systemName: symbol)
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(litCount >= targetCount ? accent : secondary.opacity(0.85))
                        .position(x: cx, y: cy)
                }
            }
            .animation(reduceMotion ? .none : .easeOut(duration: 0.22), value: litCount)
            .animation(reduceMotion ? .none : .easeOut(duration: 0.15), value: signalLevel)
        }
    }

    /// Draws the tactile live acoustic pitch ribbon + frequency horizon + two physical rep lock marks.
    private func drawPitchRibbon(
        ctx: inout GraphicsContext,
        size: CGSize,
        scene: String,
        accent: Color,
        secondary: Color,
        progress: Double,
        energy: Double
    ) {
        let leftX = size.width * 0.08
        let rightX = size.width * 0.92
        let midY = size.height * 0.44

        // 1. Subtle calibrated studio frequency grid ticks (gives scale & instrument feel)
        let barCount = 31
        for i in 0..<barCount {
            let frac = Double(i) / Double(barCount - 1)
            let x = leftX + (rightX - leftX) * frac
            let centerWeight = sin(frac * .pi)
            let curveY = pitchCurveY(scene: scene, t: frac, midY: midY, energy: energy)
            let barHalfH = (6.0 + centerWeight * 18.0 * (0.45 + energy * 0.9)) * (i % 2 == 0 ? 1.0 : 0.62)
            var bar = Path()
            bar.move(to: CGPoint(x: x, y: curveY - barHalfH))
            bar.addLine(to: CGPoint(x: x, y: curveY + barHalfH))
            let barOpacity = (isDark ? 0.10 : 0.12) + centerWeight * (0.10 + energy * 0.18)
            ctx.stroke(bar, with: .color(accent.opacity(barOpacity)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
        }

        // 2. Soft horizontal baseline reference hairline
        var baseline = Path()
        baseline.move(to: CGPoint(x: leftX, y: midY + 26))
        baseline.addLine(to: CGPoint(x: rightX, y: midY + 26))
        ctx.stroke(baseline, with: .color(secondary.opacity(isDark ? 0.12 : 0.14)), lineWidth: 0.75)

        // 3. Soft translucent ribbon envelope band around the primary pitch glide
        let samples = 64
        var ribbonFill = Path()
        var upperLine = Path()
        var primaryLine = Path()
        for i in 0...samples {
            let t = Double(i) / Double(samples)
            let x = leftX + (rightX - leftX) * t
            let y = pitchCurveY(scene: scene, t: t, midY: midY, energy: energy)
            let spread = sin(t * .pi) * (8.0 + energy * 11.0)
            if i == 0 {
                ribbonFill.move(to: CGPoint(x: x, y: y - spread))
                upperLine.move(to: CGPoint(x: x, y: y - spread * 0.55))
                primaryLine.move(to: CGPoint(x: x, y: y))
            } else {
                ribbonFill.addLine(to: CGPoint(x: x, y: y - spread))
                upperLine.addLine(to: CGPoint(x: x, y: y - spread * 0.55))
                primaryLine.addLine(to: CGPoint(x: x, y: y))
            }
        }
        for i in stride(from: samples, through: 0, by: -1) {
            let t = Double(i) / Double(samples)
            let x = leftX + (rightX - leftX) * t
            let y = pitchCurveY(scene: scene, t: t, midY: midY, energy: energy)
            let spread = sin(t * .pi) * (8.0 + energy * 11.0)
            ribbonFill.addLine(to: CGPoint(x: x, y: y + spread))
        }
        ribbonFill.closeSubpath()

        ctx.fill(
            ribbonFill,
            with: .linearGradient(
                Gradient(colors: [
                    accent.opacity(0.04),
                    accent.opacity((isDark ? 0.22 : 0.18) + progress * 0.14),
                    accent.opacity(0.04),
                ]),
                startPoint: CGPoint(x: leftX, y: midY),
                endPoint: CGPoint(x: rightX, y: midY)
            )
        )
        ctx.stroke(upperLine, with: .color(accent.opacity(0.32 + energy * 0.24)), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        ctx.stroke(primaryLine, with: .color(accent.opacity(0.68 + progress * 0.28)), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

        // 4. Two physical tactile Rep Lock Nodes positioned cleanly on the pitch curve
        let nodeFracs: [Double] = [0.36, 0.68]
        for (idx, frac) in nodeFracs.enumerated() {
            let nx = leftX + (rightX - leftX) * frac
            let ny = pitchCurveY(scene: scene, t: frac, midY: midY, energy: energy)
            let pos = CGPoint(x: nx, y: ny)
            let locked = idx < litCount
            let activeTarget = isListening && idx == litCount

            if locked || activeTarget {
                let glowR: CGFloat = locked ? 34 : 24
                let glowRect = CGRect(x: nx - glowR, y: ny - glowR, width: glowR * 2, height: glowR * 2)
                let grad = Gradient(stops: [
                    .init(color: accent.opacity(locked ? (isDark ? 0.36 : 0.28) : 0.18), location: 0.0),
                    .init(color: .clear, location: 1.0),
                ])
                ctx.fill(Path(ellipseIn: glowRect), with: .radialGradient(grad, center: pos, startRadius: 2, endRadius: glowR))
            }

            let nodeR: CGFloat = locked ? 11.5 : 8.5
            let nodeRect = CGRect(x: nx - nodeR, y: ny - nodeR, width: nodeR * 2, height: nodeR * 2)
            if locked {
                ctx.fill(Path(ellipseIn: nodeRect), with: .color(accent))
                // Crisp centered checkmark inside the locked studio rep node
                var check = Path()
                check.move(to: CGPoint(x: nx - 4.2, y: ny + 0.3))
                check.addLine(to: CGPoint(x: nx - 1.1, y: ny + 3.4))
                check.addLine(to: CGPoint(x: nx + 4.5, y: ny - 3.2))
                ctx.stroke(
                    check,
                    with: .color(isDark ? Color(red: 0.10, green: 0.09, blue: 0.07) : Color.white),
                    style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                )
            } else {
                let wellFill = isDark ? Color(red: 0.11, green: 0.10, blue: 0.09) : Color(red: 0.96, green: 0.94, blue: 0.90)
                ctx.fill(Path(ellipseIn: nodeRect), with: .color(wellFill))
                ctx.stroke(
                    Path(ellipseIn: nodeRect),
                    with: .color(activeTarget ? accent.opacity(0.90) : secondary.opacity(0.32)),
                    lineWidth: activeTarget ? 1.8 : 1.25
                )
            }
        }
    }

    private func pitchCurveY(scene: String, t: Double, midY: CGFloat, energy: Double) -> CGFloat {
        let lift = CGFloat(24.0 + energy * 10.0)
        switch scene {
        case "pitch_ribbon_down":
            let glide = -1.0 + 2.0 * (1.0 / (1.0 + exp(-6.0 * (t - 0.5))))
            return midY + CGFloat(glide) * lift
        case "pitch_ribbon_two":
            let step = t < 0.48 ? 0.55 : -0.65
            let pulse = sin(t * .pi * 4.0) * 0.15
            return midY + CGFloat(step + pulse) * lift
        case "pitch_ribbon_steady":
            return midY + CGFloat(sin(t * .pi * 5.0) * 0.18) * lift
        default:
            // Upward-gliding whistle (pitch rises cleanly left -> right)
            let glide = 1.0 - 2.0 * (1.0 / (1.0 + exp(-5.6 * (t - 0.5))))
            return midY + CGFloat(glide) * lift
        }
    }
}
