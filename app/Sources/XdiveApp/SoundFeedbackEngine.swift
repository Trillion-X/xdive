import AppKit
import Combine
import Foundation
import ScreenLookMacChrome
import XdiveCore

// The project's sound settings. What a sound sounds like, how it is made, faded and played is the shared
// `SoundPlayer` (ScreenLookMacChrome). This file holds only XDive's rows: its events and when each may sound, its
// folders, its saved settings, its numbers, and the calls into the shared player.

// MARK: - Event and Rule Identifiers

/// An event that can make a sound. The ids are open strings from the shared catalog's `sound_cue_events`.
struct SoundCueEventID: RawRepresentable, Hashable, Identifiable, Codable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }
    init(_ rawValue: String) { self.rawValue = rawValue }
    init(stringLiteral value: String) { self.rawValue = value }

    var id: String { rawValue }

    static let coordinatorReply = SoundCueEventID("coordinator.reply")
    static let coordinatorThinking = SoundCueEventID("coordinator.thinking")
    static let decisionNeedsYou = SoundCueEventID("decision.needs_you")
    static let agentFinished = SoundCueEventID("agent.finished")
    static let agentError = SoundCueEventID("agent.error")
    static let voiceSent = SoundCueEventID("voice.sent")
    static let drawingBrush = SoundCueEventID("drawing.brush")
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

    static var allCases: [SoundCueEventID] { SoundCueRows.shared.events.map { SoundCueEventID($0.id) } }

    var descriptor: SoundCueEventDescriptor { SoundCueRows.event(rawValue) }
    var label: String { descriptor.label }
    var description: String { descriptor.description }
    var symbol: String { descriptor.symbol }
    var initialOverrideRule: SoundCuePlayRuleID? { descriptor.initialOverrideRule }
}

/// Source-compatibility alias so untouched callers referencing `SoundCueEvent` use `SoundCueEventID`.
typealias SoundCueEvent = SoundCueEventID

/// A play rule id from the shared catalog's `context_play_rules`.
struct SoundCuePlayRuleID: RawRepresentable, Hashable, Identifiable, Codable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }
    init(_ rawValue: String) { self.rawValue = rawValue }
    init(stringLiteral value: String) { self.rawValue = value }

    var id: String { rawValue }

    static let whenChatClosed = SoundCuePlayRuleID("when_chat_closed")
    static let whenChatOpen = SoundCuePlayRuleID("when_chat_open")
    static let always = SoundCuePlayRuleID("always")
    static let off = SoundCuePlayRuleID("off")

    static var allCases: [SoundCuePlayRuleID] { SoundCueRows.shared.rules.map { SoundCuePlayRuleID($0.id) } }

    var descriptor: SoundCuePlayRuleDescriptor { SoundCueRows.rule(rawValue) }
    var label: String { descriptor.label }
    var shortLabel: String { descriptor.shortLabel }
    var subtitle: String { descriptor.description }
    var symbol: String { descriptor.symbol }
    var predicate: String { descriptor.predicate }
}

/// Source-compatibility alias so untouched callers referencing `SoundCuePlayRule` use `SoundCuePlayRuleID`.
typealias SoundCuePlayRule = SoundCuePlayRuleID

/// An event's rule: inherit the global rule, or an explicit one.
struct SoundCueEventRuleSelection: Hashable, Sendable {
    let explicitRule: SoundCuePlayRuleID?

    static let inheritGlobal = SoundCueEventRuleSelection(explicitRule: nil)

    static func explicit(_ rule: SoundCuePlayRuleID) -> SoundCueEventRuleSelection {
        SoundCueEventRuleSelection(explicitRule: rule)
    }
}

/// What the screen shows right now, as the words the catalog's rules use: "chat expanded", "app active",
/// "do not disturb". The shared player decides from these words.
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

    /// True when Coordinator chat is open: inline in the popover, or in the Desk window.
    var isChatOpen: Bool { (popoverIsOpen && coordinatorChatExpanded) || deskWindowVisible }

    var openStates: Set<String> {
        var states: Set<String> = []
        if isChatOpen { states.insert("chat expanded") }
        if appIsActive { states.insert("app active") }
        if dndActive { states.insert("do not disturb") }
        return states
    }
}

// MARK: - Rows (descriptors the screen shows)

struct SoundCueEventDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let symbol: String
    let defaultRuleID: String
    let inheritGlobal: Bool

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

/// One selectable sound pack: built in, `custom` (files in ~/.xdive/sounds), `silent`, or the person's own folder.
struct SoundCuePackDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let isSilent: Bool
    let isBuiltIn: Bool
    let pitchShift: Double
    let directoryURL: URL?
}

/// A chime the person can choose. Its id is the shared catalog's preset uri (`chime:soft-marimba`).
struct ChimePresetDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
}

/// A sound file the person can pick: in their folder or a pack folder.
struct DiscoveredSoundFile: Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let source: String
}

/// The project's rows, read from the shared catalog: the events that can make a sound and the rules that say when.
enum SoundCueRows {
    private struct Root: Decodable {
        let sound_cue_events: [Event]
        let context_play_rules: [Rule]
    }

    private struct Event: Decodable {
        let id: String
        let label: String?
        let description: String?
        let symbol: String?
        let default_rule: String?
        let inherit_global: Bool?
    }

    private struct Rule: Decodable {
        let id: String
        let label: String?
        let short_label: String?
        let description: String?
        let symbol: String?
        let plain_predicate: String?
    }

    static let shared: (events: [SoundCueEventDescriptor], rules: [SoundCuePlayRuleDescriptor]) = load(catalogURL)
    /// The sound list in the installed app, or in the checkout.
    static let catalogURL = XdiveDataRegistry.find("tools/capture-and-play-live-audio/read-data/sound-design-catalog.json")

    static func load(_ url: URL?) -> (events: [SoundCueEventDescriptor], rules: [SoundCuePlayRuleDescriptor]) {
        guard let url, let data = try? Data(contentsOf: url), let root = try? JSONDecoder().decode(Root.self, from: data) else {
            return ([], [])
        }
        let events = root.sound_cue_events.map { row -> SoundCueEventDescriptor in
            let defaultRule = row.default_rule ?? "when_chat_closed"
            return SoundCueEventDescriptor(
                id: row.id,
                label: row.label ?? row.id,
                description: row.description ?? "",
                symbol: row.symbol ?? "speaker.wave.2",
                defaultRuleID: defaultRule,
                inheritGlobal: row.inherit_global ?? (defaultRule == "when_chat_closed")
            )
        }
        let rules = root.context_play_rules.map { row in
            SoundCuePlayRuleDescriptor(
                id: row.id,
                label: row.label ?? row.id,
                shortLabel: row.short_label ?? row.label ?? row.id,
                description: row.description ?? "",
                symbol: row.symbol ?? "speaker.wave.2",
                predicate: row.plain_predicate ?? "false"
            )
        }
        return (events, rules)
    }

    static func event(_ id: String) -> SoundCueEventDescriptor {
        shared.events.first { $0.id == id } ?? SoundCueEventDescriptor(
            id: id, label: id, description: "", symbol: "waveform",
            defaultRuleID: "when_chat_closed", inheritGlobal: true
        )
    }

    static func rule(_ id: String) -> SoundCuePlayRuleDescriptor {
        shared.rules.first { $0.id == id } ?? SoundCuePlayRuleDescriptor(
            id: id, label: id, shortLabel: id, description: "", symbol: "slider.horizontal.3", predicate: "false"
        )
    }
}

// MARK: - The Engine

/// The project's sound settings and the calls into the shared player. Its numbers: a default volume of 0.72, previews
/// never quieter than 0.18 (event) or 0.25 (rule), and a straight loudness curve.
@MainActor
final class SoundFeedbackEngine: ObservableObject {
    static let shared = SoundFeedbackEngine()

    nonisolated static let defaultPackID = "crisp-glass"
    nonisolated static let customPackID = "custom"
    nonisolated static let silentPackID = "silent"

    static let defaultVolume = 0.72
    static let eventPreviewFloor = 0.18
    static let rulePreviewFloor = 0.25
    /// The chime set this app plays: the shared catalog's `chime_presets`.
    static let chimeSet = "voice"

    private enum Keys {
        static let enabled = "soundCues.enabled"
        static let packID = "soundCues.packID"
        static let volume = "soundCues.volume"
        static let globalPlayRule = "soundCues.globalPlayRule"
        static let eventRules = "soundCues.eventRuleOverrides"
        static let customFiles = "soundCues.customEventFiles"
        static let brushSeeded = "soundCues.brushSeeded"
        static let defaultsSeeded = "soundCues.defaultsSeededV1"
        static let headphonesOnly = "soundCues.headphonesOnly"
        static let snoozedUntil = "soundCues.snoozedUntil"
        static let outputUID = "soundCues.outputDeviceUID"
    }

    private let defaults: UserDefaults
    let userSoundsDir: URL
    let userPacksDir: URL
    /// The shared player. It makes and plays every sound.
    let player: SoundPlayer
    private var cancellables = Set<AnyCancellable>()

    /// When on, a sound is answered, not played: `lastAnswer` says what it would play. Tests use it, so they make no sound.
    var checkOnly = false
    private(set) var lastAnswer: SoundAnswer?

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Keys.enabled) }
    }

    @Published var packID: String {
        didSet { defaults.set(packID, forKey: Keys.packID) }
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
        didSet { defaults.set(eventRuleOverrides.mapValues(\.rawValue), forKey: Keys.eventRules) }
    }

    @Published var customEventFiles: [String: String] {
        didSet { defaults.set(customEventFiles, forKey: Keys.customFiles) }
    }

    /// Plays only while the speaker is headphones.
    @Published var headphonesOnly: Bool {
        didSet { defaults.set(headphonesOnly, forKey: Keys.headphonesOnly) }
    }

    /// Sounds are held until this time. Nil when not snoozed.
    @Published var snoozedUntil: Date? {
        didSet { defaults.set(snoozedUntil, forKey: Keys.snoozedUntil) }
    }

    @Published private(set) var availablePacks: [SoundCuePackDescriptor] = []
    /// The events that have a file of their own in the person's folder. Read with the packs, never while a screen draws.
    @Published private(set) var eventsWithAFile: Set<String> = []
    @Published private(set) var catalogEvents: [SoundCueEventDescriptor] = []
    @Published private(set) var catalogPlayRules: [SoundCuePlayRuleDescriptor] = []
    @Published var context: SoundCueContext = SoundCueContext()

    init(
        defaults: UserDefaults = .standard,
        userSoundsDir: URL? = nil,
        catalogURL: URL? = nil
    ) {
        self.defaults = defaults
        let soundsRoot = userSoundsDir ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/sounds")
        self.userSoundsDir = soundsRoot
        self.userPacksDir = soundsRoot.appendingPathComponent("packs")

        let catalog = catalogURL ?? SoundCueRows.catalogURL
        player = SoundPlayer(settings: SoundPlayerSettings(
            places: SoundPlaces(root: soundsRoot, customFolder: soundsRoot, packsFolder: soundsRoot.appendingPathComponent("packs"), scans: []),
            chimeSet: Self.chimeSet,
            fallbackFileName: "",
            catalogURL: catalog,
            previewFloorEvent: Self.eventPreviewFloor,
            previewFloorRule: Self.rulePreviewFloor,
            loudnessCurve: 1.0,
            outputLevel: 1.0
        ))
        let rows = SoundCueRows.load(catalog)
        catalogEvents = rows.events
        catalogPlayRules = rows.rules

        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        packID = defaults.string(forKey: Keys.packID) ?? Self.defaultPackID
        volume = max(0.0, min(1.0, defaults.object(forKey: Keys.volume) as? Double ?? Self.defaultVolume))
        globalPlayRule = defaults.string(forKey: Keys.globalPlayRule)
            .flatMap { $0.isEmpty ? nil : SoundCuePlayRuleID(rawValue: $0) } ?? .whenChatClosed
        headphonesOnly = defaults.bool(forKey: Keys.headphonesOnly)
        snoozedUntil = defaults.object(forKey: Keys.snoozedUntil) as? Date

        if let rawRules = defaults.dictionary(forKey: Keys.eventRules) as? [String: String] {
            eventRuleOverrides = rawRules.filter { !$0.value.isEmpty }.mapValues { SoundCuePlayRuleID(rawValue: $0) }
        } else if !defaults.bool(forKey: Keys.defaultsSeeded) {
            var seeded: [String: SoundCuePlayRuleID] = [:]
            for event in rows.events {
                if let initial = event.initialOverrideRule { seeded[event.id] = initial }
            }
            eventRuleOverrides = seeded
            defaults.set(seeded.mapValues(\.rawValue), forKey: Keys.eventRules)
            defaults.set(true, forKey: Keys.defaultsSeeded)
        } else {
            eventRuleOverrides = [:]
        }
        customEventFiles = (defaults.dictionary(forKey: Keys.customFiles) as? [String: String]) ?? [:]
        // An older installation already chose its rules. Add only the new one, once.
        let brush = SoundCueEventID.drawingBrush.rawValue
        if !defaults.bool(forKey: Keys.brushSeeded), let row = rows.events.first(where: { $0.id == brush }) {
            if eventRuleOverrides[brush] == nil { eventRuleOverrides[brush] = row.initialOverrideRule }
            defaults.set(eventRuleOverrides.mapValues(\.rawValue), forKey: Keys.eventRules)
            defaults.set(true, forKey: Keys.brushSeeded)
        }

        // The player's own changes (its output device list) show on the screen too.
        player.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        if let uid = defaults.string(forKey: Keys.outputUID), !uid.isEmpty {
            player.selectOutputDevice(uid: uid)
        }
        refreshAvailablePacks()
    }

    // MARK: Rules and Events

    func effectiveRule(for event: SoundCueEventID) -> SoundCuePlayRuleID {
        eventRuleOverrides[event.rawValue] ?? globalPlayRule
    }

    func ruleSelection(for event: SoundCueEventID) -> SoundCueEventRuleSelection {
        if let explicit = eventRuleOverrides[event.rawValue] { return .explicit(explicit) }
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

    /// True when the person has set this event's sound, its rule, or a file in their folder.
    func hasCustomOverride(for event: SoundCueEventID) -> Bool {
        if let path = customEventFiles[event.rawValue], !path.isEmpty { return true }
        if eventsWithAFile.contains(event.rawValue) { return true }
        return eventRuleOverrides[event.rawValue] != catalogEventDescriptor(for: event).initialOverrideRule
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
        catalogEvents.first { $0.id == event.rawValue } ?? SoundCueRows.event(event.rawValue)
    }

    /// The name of the file an event plays from: the person's own file if they chose one.
    func sourceLabel(for event: SoundCueEventID) -> String? {
        customEventFiles[event.rawValue].map { "Custom: \(URL(fileURLWithPath: $0).lastPathComponent)" }
    }

    // MARK: Packs, Chimes and Files

    /// Reads the person's folder again and recomputes the packs: the catalog's built-in packs, then `custom`, `silent`,
    /// and their own pack folders.
    func refreshAvailablePacks() {
        let catalogPacks = player.catalog.packs
        var packs = catalogPacks.filter { !$0.silent }.map { pack in
            SoundCuePackDescriptor(id: pack.id, label: pack.label, description: pack.description, isSilent: false,
                                   isBuiltIn: true, pitchShift: pack.pitchShift, directoryURL: nil)
        }
        packs.append(SoundCuePackDescriptor(id: Self.customPackID, label: "Custom", description: "Uses files dropped in ~/.xdive/sounds/",
                                            isSilent: false, isBuiltIn: true, pitchShift: 1.0, directoryURL: userSoundsDir))
        let silent = catalogPacks.first { $0.id == Self.silentPackID }
        packs.append(SoundCuePackDescriptor(id: Self.silentPackID, label: silent?.label ?? "Silent",
                                            description: silent?.description ?? "No sounds",
                                            isSilent: true, isBuiltIn: true, pitchShift: 1.0, directoryURL: nil))
        let dirs = (try? FileManager.default.contentsOfDirectory(at: userPacksDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for dir in dirs.filter({ (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true })
            .sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let folder = dir.lastPathComponent
            let manifestData = try? Data(contentsOf: dir.appendingPathComponent("pack.json"))
            let manifest = manifestData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            packs.append(SoundCuePackDescriptor(
                id: "user:\(folder)",
                label: (manifest?["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? folder,
                description: (manifest?["description"] as? String) ?? "Custom pack in ~/.xdive/sounds/packs/\(folder)",
                isSilent: false, isBuiltIn: false, pitchShift: 1.0, directoryURL: dir
            ))
        }
        availablePacks = packs
        eventsWithAFile = Set(catalogEvents.map(\.id).filter { id in
            SoundFiles.find(stems: SoundFiles.candidateStems(for: id), in: userSoundsDir, kinds: player.catalog.fileKinds) != nil
        })
    }

    /// The chimes the person can choose from the shared catalog.
    var chimePresets: [ChimePresetDescriptor] {
        (player.catalog.set(Self.chimeSet)?.presets ?? []).map {
            ChimePresetDescriptor(id: $0.uri, label: $0.label, description: $0.description)
        }
    }

    /// The sound files in the person's folder and their packs, for the sound library.
    var localSoundFiles: [DiscoveredSoundFile] {
        player.discoverAllSounds().filter { $0.category == "custom" || $0.category == "pack" }.compactMap { item in
            guard let path = item.filePath else { return nil }
            return DiscoveredSoundFile(name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                                       path: path, source: item.description ?? "")
        }
    }

    /// The shared catalog's uri of the chime a saved name means (an alias such as `glass_soft` included), or nil.
    func chimeURI(forSavedName name: String) -> String? {
        player.catalog.set(Self.chimeSet).flatMap { player.catalog.presetURI(for: name, in: $0) }
    }

    func openUserSoundsFolder() {
        try? FileManager.default.createDirectory(at: userPacksDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(userSoundsDir)
    }

    // MARK: Snooze and Output

    func snooze(for interval: TimeInterval) {
        snoozedUntil = Date().addingTimeInterval(interval)
    }

    func clearSnooze() {
        snoozedUntil = nil
    }

    /// The speaker the sounds go to, by its id. Empty means the system's default.
    var outputDeviceUID: String { player.selectedDeviceUID }

    func selectOutput(uid: String) {
        player.selectOutputDevice(uid: uid)
        defaults.set(uid, forKey: Keys.outputUID)
    }

    // MARK: Playing

    /// Plays an event's sound when its rule allows it. A chime rule replaces the sound. Returns true when it played.
    @discardableResult
    func trigger(_ event: SoundCueEventID, chime: ChimeRuleItem? = nil, contextOverride: SoundCueContext? = nil, actorGain: Double = 1.0) -> Bool {
        send(request(for: event, chime: chime, contextOverride: contextOverride, actorGain: actorGain))
    }

    private func request(for event: SoundCueEventID, chime: ChimeRuleItem? = nil,
                         contextOverride: SoundCueContext? = nil, actorGain: Double = 1,
                         headphonesOnly: Bool? = nil) -> SoundRequest {
        let scaled = max(0.0, min(1.0, volume * actorGain))
        let master = abs(scaled - volume) > 0.005 ? scaled : volume
        let uri = chime.map { $0.enabled ? soundURI(for: $0) : "silent" } ?? customFileURI(for: event) ?? ""
        return SoundRequest(
            eventId: event.rawValue,
            uri: uri,
            volume: 1.0,
            masterVolume: master,
            masterEnabled: enabled,
            packId: playerPackID,
            rule: effectiveRule(for: event).rawValue,
            openStates: (contextOverride ?? context).openStates,
            snoozedUntil: snoozedUntil,
            headphonesOnly: headphonesOnly ?? self.headphonesOnly,
            now: Date()
        )
    }

    /// WebKit plays through the Mac's default output, even if chimes go to another device.
    func brushLoudness(held: Bool, listening: Bool, live: Bool, headphones: Bool, quiet: Bool? = nil) -> Double {
        guard !held, !live, headphones || !(listening || headphonesOnly) else { return 0 }
        var current = context
        if let quiet { current.dndActive = quiet }
        return player.answer(request(for: .drawingBrush, contextOverride: current, headphonesOnly: false)).played ? volume : 0
    }

    /// A change in Settings, the talk key or the output reaches even a line already under way.
    func followBrush(held: Published<Bool>.Publisher, listening: Published<Bool>.Publisher,
                     live: Published<Bool>.Publisher, inRoom: Published<Bool>.Publisher, schedules: ChimesAndSchedulesStore,
                     now: @escaping () -> Date = Date.init, send: @escaping (Double) -> Void) -> AnyCancellable {
        func changes<T>(_ value: Published<T>.Publisher) -> AnyPublisher<Void, Never> {
            value.dropFirst().map { _ in () }.eraseToAnyPublisher()
        }
        let awake = $snoozedUntil.map { until -> AnyPublisher<Void, Never> in
            guard let until, until > Date() else { return Empty<Void, Never>().eraseToAnyPublisher() }
            return Just(()).delay(for: .seconds(until.timeIntervalSinceNow), scheduler: DispatchQueue.main).eraseToAnyPublisher()
        }.switchToLatest()
        // Wake only at the next start or end. Recheck the clock after sleep or a change of time zone.
        let boundary = PassthroughSubject<Void, Never>()
        let clock = NotificationCenter.default
        let hours = Publishers.MergeMany([
            changes(schedules.$schedules), boundary.eraseToAnyPublisher(),
            clock.publisher(for: .NSSystemClockDidChange).map { _ in () }.eraseToAnyPublisher(),
            clock.publisher(for: .NSSystemTimeZoneDidChange).map { _ in () }.eraseToAnyPublisher(),
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).map { _ in () }.eraseToAnyPublisher(),
        ]).prepend(()).receive(on: DispatchQueue.main)
        let alarm = hours.map { _ -> AnyPublisher<Void, Never> in
            let date = now()
            let times = schedules.schedules.filter { $0.enabled && $0.asksForQuiet }.flatMap { [$0.start_hhmm, $0.end_hhmm] }
            let next = times.compactMap(AvailabilityScheduleWindow.minutes).compactMap { minute in
                Calendar.current.nextDate(after: date, matching: DateComponents(hour: minute / 60, minute: minute % 60), matchingPolicy: .nextTime)
            }.min()
            guard let next else { return Empty<Void, Never>().eraseToAnyPublisher() }
            return Just(()).delay(for: .seconds(next.timeIntervalSince(date)), scheduler: DispatchQueue.main).eraseToAnyPublisher()
        }.switchToLatest().sink { boundary.send(()) }
        let settings = Publishers.MergeMany([
            changes($enabled), changes($volume), changes($packID), changes($globalPlayRule),
            changes($eventRuleOverrides), changes($customEventFiles), changes($headphonesOnly),
            changes($snoozedUntil), changes($context), changes(player.$outputDevices),
            changes(player.$selectedDeviceUID), awake.eraseToAnyPublisher(), hours.eraseToAnyPublisher(),
        ]).prepend(())
        let voice = live.combineLatest(inRoom) { $0 || $1 }
        let watch = Publishers.CombineLatest4(held, listening, voice, settings)
            .receive(on: DispatchQueue.main)
            .map { [weak self] held, listening, live, _ -> Double in
                guard let self else { return 0 }
                let headphones = self.player.outputDevices.first(where: \.isDefault)
                    .map { SoundRoute.isHeadphones(transport: $0.transport) } ?? false
                return self.brushLoudness(held: held, listening: listening, live: live, headphones: headphones, quiet: schedules.isQuiet(at: now()))
            }
            .removeDuplicates()
            .sink(receiveValue: send)
        return AnyCancellable {
            alarm.cancel()
            watch.cancel()
        }
    }

    /// Plays an event named by its id (open strings, as the service sends them).
    @discardableResult
    func trigger(eventID: String, contextOverride: SoundCueContext? = nil) -> Bool {
        trigger(SoundCueEventID(eventID), contextOverride: contextOverride)
    }

    /// Previews an event's sound from Settings, whatever its rule says. Never quieter than the event floor.
    @discardableResult
    func preview(_ event: SoundCueEventID) -> Bool {
        let masterVolume = max(Self.eventPreviewFloor, volume)
        if checkOnly {
            lastAnswer = player.answerPreview(eventId: event.rawValue, uri: customFileURI(for: event) ?? "", volume: 1.0, masterVolume: masterVolume, packId: playerPackID)
            return lastAnswer?.played ?? false
        }
        return player.previewEvent(event.rawValue, uri: customFileURI(for: event) ?? "", volume: 1.0, masterVolume: masterVolume, packId: playerPackID).played
    }

    /// Previews a chime from Settings. Never quieter than the rule floor.
    @discardableResult
    func preview(rule chime: ChimeRuleItem) -> Bool {
        let uri = soundURI(for: chime)
        let masterVolume = max(Self.rulePreviewFloor, volume)
        if checkOnly {
            lastAnswer = player.answerPreview(eventId: "", uri: uri, volume: 1.0, masterVolume: masterVolume, packId: nil)
            return lastAnswer?.played ?? false
        }
        return player.previewSound(uri: uri, volume: 1.0, masterVolume: masterVolume).played
    }

    private func send(_ request: SoundRequest) -> Bool {
        if checkOnly {
            lastAnswer = player.answer(request)
            return lastAnswer?.played ?? false
        }
        return player.play(request).played
    }

    /// The pack the shared player is asked for: `custom` plays the built-in pack's files and the person's drop-ins.
    private var playerPackID: String {
        if packID == Self.customPackID { return Self.defaultPackID }
        if packID.hasPrefix("user:") { return String(packID.dropFirst(5)) }
        return packID
    }

    private func customFileURI(for event: SoundCueEventID) -> String? {
        if let path = customEventFiles[event.rawValue], FileManager.default.fileExists(atPath: path) { return path }
        // All packs share the same real stroke.
        return event == .drawingBrush ? "pack:\(Self.defaultPackID)/drawing.brush.wav" : nil
    }

    /// The uri the shared player plays for a chime: its file while that exists, else its preset, else the first preset.
    private func soundURI(for chime: ChimeRuleItem) -> String {
        guard chime.sound_mode != "silent" else { return "silent" }
        let path = chime.sound_asset.hasPrefix("file://") ? (URL(string: chime.sound_asset)?.path ?? "") : chime.sound_asset
        if path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) { return path }
        guard let set = player.catalog.set(Self.chimeSet) else { return "silent" }
        return player.catalog.presetURI(for: chime.sound_asset, in: set) ?? set.presets.first?.uri ?? "silent"
    }
}
