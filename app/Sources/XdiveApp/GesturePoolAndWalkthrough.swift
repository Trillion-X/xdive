// Open-DATA Gesture Template Pool, Tactile Signal Stage, Interactive Do-It-Twice
// Walkthrough (lesson:L247), and Guilt-Free Habit Store for xDive.
//
// - 100% open JSON DATA (`trillion.gesture-pool.v1` + `~/.xdive/gesture-packs/*.json`
//   + `~/.xdive/gesture-pool.json` + `~/.xdive/sound-gestures.json`) — ZERO closed enums!
// - Any unseen modality (`watch`, `stem`, `bci`, custom pack) renders, binds, and runs
//   through the exact same Do-It-Twice Signal Stage with zero Swift changes.
// - Never fires real destructive side effects or risky approvals while practicing.

import AppKit
import AVFoundation
import Combine
import ScreenLookMacChrome
import SwiftUI
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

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
        case "silent_speech": return "Silent speech"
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
        records = Dictionary(uniqueKeysWithValues: doc.records.map { ($0.templateId.lowercased(), $0) })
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

// MARK: - Open-DATA Gesture Pool Catalog Loader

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
            GesturePoolTemplate(id: "whistle_up", title: "Whistle up", cue: "Short whistle gliding up", useFor: "Bring the message box straight to you without touching the keyboard.", modality: "sound", detectorRef: "sound:whistle_up", defaultAction: "coordinator.focus", canApprove: true, recommendedReps: 2, stageScene: "window_lamp", symbol: "wind", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "whistle_down", title: "Whistle down", cue: "Short whistle gliding down", useFor: "Tuck xdive neatly back into the menu bar when you want a clear screen.", modality: "sound", detectorRef: "sound:whistle_down", defaultAction: "dock", canApprove: true, recommendedReps: 2, stageScene: "window_lamp", symbol: "arrow.down.right", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "two_note_whistle", title: "Two-note call", cue: "Two short whistled notes", useFor: "Pull up every screen your AIs are showing in one glance.", modality: "sound", detectorRef: "sound:two_note_whistle", defaultAction: "show_everyone", canApprove: true, recommendedReps: 2, stageScene: "window_lamp", symbol: "music.note", packId: "whistles-and-calls"),
            GesturePoolTemplate(id: "desk_knock", title: "Desk knock", cue: "Two crisp knocks on wood", useFor: "Wake live listening or mute it again with a knock on your desk.", modality: "sound", detectorRef: "sound:desk_knock", defaultAction: "talk.toggle", canApprove: true, recommendedReps: 2, stageScene: "desk_bell", symbol: "hand.tap", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "shhh", title: "Shhh", cue: "Soft sustained shhh", useFor: "Quiet every speaking AI in the room immediately when someone walks in.", modality: "sound", detectorRef: "sound:shhh", defaultAction: "audio.mute_all", canApprove: true, recommendedReps: 2, stageScene: "curtain_hush", symbol: "speaker.slash", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "triple_clap", title: "Triple clap", cue: "Three sharp claps", useFor: "Emergency stop that halts hands, motion, and active speech right away.", modality: "sound", detectorRef: "sound:triple_clap", defaultAction: "control.emergency_stop", canApprove: true, recommendedReps: 2, stageScene: "desk_bell", symbol: "hands.clap", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "double_snap", title: "Double snap", cue: "Two crisp finger snaps", useFor: "Flip live listening or open the typing box with two quick snaps.", modality: "sound", detectorRef: "sound:double_snap", defaultAction: "toggle_live", canApprove: false, recommendedReps: 2, stageScene: "ripple_pond", symbol: "sparkles", packId: "snaps-and-taps"),
            GesturePoolTemplate(id: "pinch", title: "Pinch", cue: "Touch thumb and index finger together", useFor: "Say yes to a pending question or grab an active cursor from across the desk.", modality: "hand_gesture", detectorRef: "hand:pinch", defaultAction: "approve_pending", canApprove: true, recommendedReps: 2, stageScene: "hand_spark", symbol: "hand.pinch", packId: "hands-in-air"),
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
    typealias AskDaemon = ([String: Any]) async throws -> [String: Any]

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

    private let askDaemon: AskDaemon
    private let listenMic: SoundLesson.Listen
    private let requestMicAccess: () async -> Bool
    private var stopMic: (() -> Void)?
    private var micTask: Task<Void, Never>?
    private var isHeadlessStatic: Bool

    init(
        catalog: GesturePoolCatalog = .shared,
        habits: GestureHabitStore = .shared,
        triggers: ProfileTriggersStore,
        gazeStore: MultimodalGazeGesturesStore = .shared,
        soundLesson: SoundLesson,
        askDaemon: @escaping AskDaemon,
        listenMic: @escaping SoundLesson.Listen,
        requestMicAccess: @escaping () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) },
        initialTemplateID: String? = nil,
        initialPhase: GestureWalkthroughPhase = .browsing,
        isHeadlessStatic: Bool = false
    ) {
        self.catalog = catalog
        self.habits = habits
        self.triggers = triggers
        self.gazeStore = gazeStore
        self.soundLesson = soundLesson
        self.askDaemon = askDaemon
        self.listenMic = listenMic
        self.requestMicAccess = requestMicAccess
        self.isHeadlessStatic = isHeadlessStatic

        let initial = initialTemplateID.flatMap { id in catalog.templates.first { $0.id == id } } ?? catalog.templates.first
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
            statusMessage = isReal
                ? "\(tpl.title) is ready and bound to \(TriggerAction.name(of: effectiveAction(for: tpl)))."
                : "\(tpl.title) is turned on. Try it live once when your mic or camera is free."
        } else {
            // Exact lesson:L247 step 3: after Rep 1 succeeds, prompt Rep 2 with less scaffolding!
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
        statusMessage = "\(tpl.title) is on: \(TriggerAction.name(of: effectiveAction(for: tpl)))."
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
            // If it's a built-in sound with a default action, save an explicit disabled override so it stays quiet.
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
            // Immediately offer Do-It-Twice habit confirmation or mark ready since 3 takes already proved it!
            habits.recordPracticeCompletion(templateId: created.id, reps: 3, targetReps: 2, isReal: true)
            phase = .completed(realReps: 3)
            statusMessage = "\(created.title) learned in 3 takes and added to your pool."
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
                let reply = try? await askDaemon([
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

// MARK: - Living Gesture Studio & Interactive Walkthrough View (Zero Card Wall!)

struct GesturePoolStudioView: View {
    @ObservedObject var session: GestureWalkthroughSession
    @ObservedObject var catalog: GesturePoolCatalog
    @ObservedObject var habits: GestureHabitStore
    @ObservedObject var soundLesson: SoundLesson
    let onClose: () -> Void

    @ViewState private var customSoundName = ""
    @ViewState private var showingImporter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.profileShotStatic) private var isStatic

    init(session: GestureWalkthroughSession, onClose: @escaping () -> Void) {
        self.session = session
        self.catalog = session.catalog
        self.habits = session.habits
        self.soundLesson = session.soundLesson
        self.onClose = onClose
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
                    session.statusMessage = "Added \(installed.templates.count) gestures to your pool."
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
                accessibilityLabelText: "Add a gesture pack JSON file to your pool"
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

    // MARK: Hero Living Signal Stage (Dark Warm Acoustic Studio Surface)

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

        return VStack(alignment: .leading, spacing: 0) {
            // Top Living Stage Visual Canvas
            ZStack(alignment: .topLeading) {
                // Warm Obsidian Studio backdrop — gives light and sound a real physical room
                LinearGradient(
                    colors: [
                        Color(red: 0.11, green: 0.10, blue: 0.095),
                        Color(red: 0.065, green: 0.06, blue: 0.058),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Gesture-specific living ambient scene
                SignalStageSceneCanvas(
                    scene: isRecording ? "ripple_pond" : template.stageScene,
                    symbol: isRecording ? "waveform.badge.mic" : template.symbol,
                    litCount: isRecording ? (soundLesson.heard ?? 0) : session.activeRepCount,
                    targetCount: isRecording ? SoundLesson.times : session.targetRepCount,
                    isListening: isPracticing || soundLesson.heard != nil,
                    signalLevel: session.liveSignalLevel,
                    pulseToken: session.ripplePulseToken,
                    reduceMotion: reduceMotion || isStatic
                )

                // Top status badge + Brass Practice Lamps
                HStack(alignment: .center) {
                    stageTopBadge(template: template, isPracticing: isPracticing, isCompleted: isCompleted, isRecording: isRecording)
                    Spacer()
                    practiceLampCluster(
                        lit: isRecording ? (soundLesson.heard ?? 0) : session.activeRepCount,
                        total: isRecording ? SoundLesson.times : session.targetRepCount,
                        listening: isPracticing || soundLesson.heard != nil
                    )
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)

                // Bottom-left living prompt overlaid softly on the dark vignette floor
                VStack(alignment: .leading, spacing: 4) {
                    Spacer()
                    if isRecording {
                        Text(soundLesson.heard == nil ? "Teach xdive a new sound" : "Listening for take \((soundLesson.heard ?? 0) + 1) of \(SoundLesson.times)")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color(red: 0.97, green: 0.95, blue: 0.91))
                        Text(soundLesson.heard == nil ? "Name it, press Record, and make the sound 3 times." : "Make the same sound clearly once more.")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(red: 0.80, green: 0.77, blue: 0.71))
                    } else {
                        Text(template.title)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Color(red: 0.97, green: 0.95, blue: 0.91))
                        Text(stageGuidanceLine(for: template))
                            .font(.system(size: 13, weight: isPracticing ? .medium : .regular))
                            .foregroundStyle(isCompleted ? Color(red: 0.95, green: 0.81, blue: 0.45) : Color(red: 0.82, green: 0.79, blue: 0.74))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
            .frame(height: 224)
            .clipped()

            // Bottom Control Shelf of the Stage (Plain-English Binding + One Main Action)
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
                            options: TriggerAction.options(now: session.selectedAction, canAllow: template.canApprove),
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
            .background(P.glassWell.opacity(0.65))
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(P.glassBorder, lineWidth: 0.75)
        )
    }

    private func stageTopBadge(template: GesturePoolTemplate, isPracticing: Bool, isCompleted: Bool, isRecording: Bool) -> some View {
        let label: String = {
            if isRecording { return "New sound · 3 takes" }
            if isCompleted { return "Ready · yours to use" }
            if isPracticing {
                let rep = session.activeRepCount
                return rep == 0 ? "Listening · step 1 of \(session.targetRepCount)" : "Listening · step \(rep + 1) of \(session.targetRepCount)"
            }
            if habits.isMastered(template.id) { return "\(GesturePoolTemplate.modalityLabel(template.modality)) · Practiced" }
            if session.isBound(template) { return "\(GesturePoolTemplate.modalityLabel(template.modality)) · On" }
            return GesturePoolTemplate.modalityLabel(template.modality)
        }()

        let dotColor: Color = isCompleted || habits.isMastered(template.id)
            ? Color(red: 0.94, green: 0.76, blue: 0.35)
            : (isPracticing || isRecording ? Color(red: 0.98, green: 0.45, blue: 0.32) : Color.white.opacity(0.45))

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.90, green: 0.87, blue: 0.82))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
    }

    private func practiceLampCluster(lit: Int, total: Int, listening: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<max(2, total), id: \.self) { idx in
                let isLit = idx < lit
                let isCurrent = listening && idx == lit
                ZStack {
                    Circle()
                        .fill(isLit ? Color(red: 0.95, green: 0.77, blue: 0.36).opacity(0.28) : Color.clear)
                        .frame(width: 22, height: 22)
                    Circle()
                        .fill(
                            isLit
                                ? Color(red: 0.96, green: 0.80, blue: 0.40)
                                : (isCurrent ? Color.white.opacity(0.32) : Color.white.opacity(0.12))
                        )
                        .frame(width: 11, height: 11)
                        .overlay(
                            Circle().strokeBorder(
                                isLit ? Color(red: 1.0, green: 0.92, blue: 0.68) : Color.white.opacity(0.24),
                                lineWidth: 0.75
                            )
                        )
                }
                .accessibilityLabel(isLit ? "Practice step \(idx + 1) done" : "Practice step \(idx + 1) waiting")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.35)))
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
            return "You did it twice. Now it’s wired to \(TriggerAction.name(of: session.effectiveAction(for: template)))."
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

    // MARK: Bottom Single-Row Horizontal Gesture Dial (Zero Vertical Card Wall!)

    private var horizontalGestureDial: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack {
                Text("Gesture pool")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink3)
                Spacer()
                Text("\(session.filteredTemplates.count) ready · \(habits.masteredCount) practiced")
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
            }

            let dialRow = HStack(spacing: Theme.Space.s8) {
                ForEach(isStatic ? Array(session.filteredTemplates.prefix(5)) : session.filteredTemplates) { tpl in
                    gestureMedallion(tpl)
                }
            }
            .padding(.vertical, 2)

            if isStatic {
                dialRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    dialRow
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
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: tpl.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selected ? Color(red: 0.94, green: 0.75, blue: 0.34) : P.ink2)
                    Spacer(minLength: 4)
                    if mastered {
                        Circle()
                            .fill(Color(red: 0.94, green: 0.75, blue: 0.34))
                            .frame(width: 6, height: 6)
                    } else if bound {
                        Circle()
                            .fill(P.canopy)
                            .frame(width: 6, height: 6)
                    }
                }
                Text(tpl.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Text(GesturePoolTemplate.modalityLabel(tpl.modality))
                    .font(.system(size: 10.5))
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 124, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                    .fill(selected ? P.glassWell : P.glassWell.opacity(0.38))
            )
            .overlay(
                RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                    .strokeBorder(
                        selected ? Color(red: 0.94, green: 0.75, blue: 0.34).opacity(0.75) : P.glassBorder.opacity(0.6),
                        lineWidth: selected ? 1.25 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tpl.title), \(GesturePoolTemplate.modalityLabel(tpl.modality))")
    }
}

// MARK: - Living Sensory Scene Canvas (Responds Physically to Each Gesture & Rep)

private struct SignalStageSceneCanvas: View {
    let scene: String
    let symbol: String
    let litCount: Int
    let targetCount: Int
    let isListening: Bool
    let signalLevel: Double
    let pulseToken: Int
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let cx = w * 0.5
            let cy = h * 0.46
            let warmth = min(1.0, Double(litCount) / Double(max(1, targetCount)))
            let energy = isListening ? max(0.18, signalLevel) : (warmth * 0.55)

            ZStack {
                // Soft ambient studio light bloom driven by rep completion + live signal
                RadialGradient(
                    colors: [
                        Color(red: 0.96, green: 0.76, blue: 0.34).opacity(0.08 + warmth * 0.24 + energy * 0.14),
                        Color(red: 0.92, green: 0.48, blue: 0.22).opacity(0.04 + warmth * 0.08),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.44),
                    startRadius: 8,
                    endRadius: max(w, h) * 0.58
                )

                // Scene-specific living sensory geometry
                Canvas { ctx, size in
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.46)
                    let gold = Color(red: 0.96, green: 0.79, blue: 0.38)
                    let warmWhite = Color(red: 0.96, green: 0.93, blue: 0.87)

                    switch scene {
                    case "window_lamp":
                        // Twilight valley horizon + two architectural house windows that ignite on Rep 1 and Rep 2
                        var ridge = Path()
                        ridge.move(to: CGPoint(x: 0, y: size.height * 0.72))
                        ridge.addQuadCurve(
                            to: CGPoint(x: size.width, y: size.height * 0.68),
                            control: CGPoint(x: size.width * 0.46, y: size.height * 0.52)
                        )
                        ridge.addLine(to: CGPoint(x: size.width, y: size.height))
                        ridge.addLine(to: CGPoint(x: 0, y: size.height))
                        ridge.closeSubpath()
                        ctx.fill(ridge, with: .color(Color.black.opacity(0.38)))

                        let winPositions = [CGPoint(x: size.width * 0.37, y: size.height * 0.43), CGPoint(x: size.width * 0.63, y: size.height * 0.39)]
                        for (idx, pos) in winPositions.enumerated() {
                            let lit = idx < litCount
                            let houseRect = CGRect(x: pos.x - 28, y: pos.y - 26, width: 56, height: 74)
                            var house = Path()
                            house.move(to: CGPoint(x: houseRect.minX - 4, y: houseRect.minY + 8))
                            house.addLine(to: CGPoint(x: houseRect.midX, y: houseRect.minY - 12))
                            house.addLine(to: CGPoint(x: houseRect.maxX + 4, y: houseRect.minY + 8))
                            house.addLine(to: CGPoint(x: houseRect.maxX, y: houseRect.maxY))
                            house.addLine(to: CGPoint(x: houseRect.minX, y: houseRect.maxY))
                            house.closeSubpath()
                            ctx.fill(house, with: .color(Color.black.opacity(0.42)))
                            ctx.stroke(house, with: .color(Color.white.opacity(lit ? 0.14 : 0.07)), lineWidth: 0.75)

                            let rect = CGRect(x: pos.x - 14, y: pos.y - 14, width: 28, height: 34)
                            let pane = Path(roundedRect: rect, cornerRadius: 4)
                            if lit {
                                let glowRadius: CGFloat = 68
                                let glowRect = CGRect(x: pos.x - glowRadius, y: pos.y - glowRadius, width: glowRadius * 2, height: glowRadius * 2)
                                let grad = Gradient(stops: [
                                    .init(color: gold.opacity(0.42), location: 0.0),
                                    .init(color: gold.opacity(0.14), location: 0.45),
                                    .init(color: .clear, location: 1.0),
                                ])
                                ctx.fill(
                                    Path(ellipseIn: glowRect),
                                    with: .radialGradient(grad, center: pos, startRadius: 4, endRadius: glowRadius)
                                )
                            }
                            ctx.fill(pane, with: .color(lit ? gold.opacity(0.94) : Color.white.opacity(0.08)))
                            ctx.stroke(pane, with: .color(lit ? warmWhite.opacity(0.90) : Color.white.opacity(0.18)), lineWidth: 1)
                            // Mullion cross
                            var cross = Path()
                            cross.move(to: CGPoint(x: rect.midX, y: rect.minY))
                            cross.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
                            cross.move(to: CGPoint(x: rect.minX, y: rect.midY))
                            cross.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                            ctx.stroke(cross, with: .color(Color.black.opacity(lit ? 0.30 : 0.45)), lineWidth: 1)
                        }
                        // Whistle glide wave between the two windows
                        var arc = Path()
                        arc.move(to: CGPoint(x: size.width * 0.22, y: size.height * 0.56))
                        arc.addCurve(
                            to: CGPoint(x: size.width * 0.78, y: size.height * (0.34 - energy * 0.08)),
                            control1: CGPoint(x: size.width * 0.40, y: size.height * 0.52),
                            control2: CGPoint(x: size.width * 0.58, y: size.height * 0.28)
                        )
                        ctx.stroke(arc, with: .color(gold.opacity(0.22 + energy * 0.55)), style: StrokeStyle(lineWidth: 2, lineCap: .round))

                    case "desk_bell", "ripple_pond":
                        // Concentric acoustic ripples expanding cleanly to the stage edge
                        for ring in 1...4 {
                            let baseR = CGFloat(ring) * 28.0 + CGFloat(energy) * 18.0
                            let rect = CGRect(x: center.x - baseR, y: center.y - baseR, width: baseR * 2, height: baseR * 2)
                            let opacity = max(0.06, (0.36 - Double(ring) * 0.07) + warmth * 0.16)
                            ctx.stroke(Path(ellipseIn: rect), with: .color(gold.opacity(opacity)), lineWidth: ring == 1 ? 1.5 : 1.0)
                        }

                    case "curtain_hush":
                        // Soft studio lantern that dims into warm ember calm when hushed
                        let r: CGFloat = 34 + CGFloat(1.0 - warmth) * 14
                        let glow = CGRect(x: center.x - r * 1.6, y: center.y - r * 1.6, width: r * 3.2, height: r * 3.2)
                        ctx.fill(Path(ellipseIn: glow), with: .color(gold.opacity(0.18 * (1.0 - warmth * 0.5))))
                        let core = CGRect(x: center.x - r * 0.55, y: center.y - r * 0.55, width: r * 1.1, height: r * 1.1)
                        ctx.stroke(Path(ellipseIn: core), with: .color(warmWhite.opacity(0.35 + warmth * 0.35)), lineWidth: 1.2)

                    case "iris_halo":
                        // Twin warm eye aperture rings
                        for dx in [-44.0, 44.0] {
                            let p = CGPoint(x: center.x + dx, y: center.y)
                            let outer = CGRect(x: p.x - 24, y: p.y - 16, width: 48, height: 32)
                            let inner = CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
                            ctx.stroke(Path(ellipseIn: outer), with: .color(warmWhite.opacity(0.32 + warmth * 0.45)), lineWidth: 1.25)
                            ctx.fill(Path(ellipseIn: inner), with: .color(gold.opacity(0.28 + warmth * 0.58)))
                        }

                    default:
                        // Hand spark & compass beam: balanced kinetic arc
                        for ring in 1...3 {
                            let r = CGFloat(ring) * 32.0 + CGFloat(energy) * 12.0
                            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                            ctx.stroke(Path(ellipseIn: rect), with: .color(warmWhite.opacity(0.14 + warmth * 0.14)), lineWidth: 1)
                        }
                        var horizon = Path()
                        horizon.move(to: CGPoint(x: center.x - 86, y: center.y))
                        horizon.addLine(to: CGPoint(x: center.x + 86, y: center.y))
                        ctx.stroke(horizon, with: .color(gold.opacity(0.25 + warmth * 0.35)), lineWidth: 1)
                    }
                }

                // Crisp central symbol medallion
                if scene != "window_lamp" && scene != "iris_halo" {
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(litCount >= targetCount ? Color(red: 0.96, green: 0.80, blue: 0.40) : Color(red: 0.95, green: 0.92, blue: 0.87).opacity(0.88))
                        .position(x: cx, y: cy)
                }
            }
            .animation(reduceMotion ? .none : .easeOut(duration: 0.22), value: litCount)
            .animation(reduceMotion ? .none : .easeOut(duration: 0.15), value: signalLevel)
        }
    }
}
