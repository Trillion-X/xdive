import struct SwiftUI.AnyView
import struct SwiftUI.EmptyView
import AppKit
import AVFoundation
import Combine
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import Security

/// One message in the Coordinator chat thread shared between the inline Mac menu-bar popover
/// chat and the optional detached Coordinator Desk window.
struct CoordinatorChatMessage: Identifiable, Equatable, Sendable {
    let id: String
    let isUser: Bool
    let senderName: String
    var text: String
    var partial: Bool
    var modality: String
    let timestamp: Date
    var speakerId: String? = nil
    var speakerName: String? = nil
    var speakerVerified: Bool = false
    var persistedEventID: String? = nil
    var turnID: String? = nil
    var stayedQuiet: Bool = false
}

typealias RoomChatMessage = CoordinatorChatMessage

/// Live activity phase of the Coordinator surfaced inside the inline popover chat AND header row.
enum CoordinatorWorkingState: Equatable, Sendable {
    case idle
    case thinking(label: String, startedAt: Date)
    case working(step: String, startedAt: Date)
    case timedOut(lastPrompt: String)

    var isActive: Bool {
        switch self {
        case .thinking, .working: return true
        case .idle, .timedOut: return false
        }
    }

    var displayLabel: String {
        switch self {
        case .idle: return ""
        case .thinking(let label, _): return label
        case .working(let step, _): return step
        case .timedOut: return "No follow-up received"
        }
    }

    var startedAt: Date? {
        switch self {
        case .thinking(_, let startedAt), .working(_, let startedAt): return startedAt
        case .idle, .timedOut: return nil
        }
    }
}

/// Deterministic deduplication helper preventing identical Coordinator/User chat bubbles
/// (from `POST /api/desk/send`, WebSocket events, `say` + `live.transcript`, and `/v1/desk/events` polling)
/// from ever rendering twice.
enum CoordinatorMessageDeduplicator {
    static let windowSeconds: TimeInterval = 6.0
    /// Generous session tail window for `GET /v1/desk/events` hydration replays (e.g. reopening
    /// the popover 60+ seconds or hours later when the server assigned a different `event.id` or clock drifted).
    static let hydrationWindowSeconds: TimeInterval = 86_400.0

    static func normalizedText(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    /// Parses RFC 3339 / ISO-8601 timestamps emitted by `xdive-service` — supporting both
    /// fractional seconds (microseconds from `now_iso_utc()`) and whole seconds.
    static func parseServiceTimestamp(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: trimmed) {
            return parsed
        }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: trimmed)
    }

    /// Strips hidden `<think>...</think>` blocks from streamed LLM text deltas before display.
    static func stripHiddenThinking(_ raw: String) -> String {
        var text = raw
        while let openRange = text.range(of: "<think>", options: .caseInsensitive) {
            if let closeRange = text.range(of: "</think>", options: .caseInsensitive, range: openRange.upperBound..<text.endIndex) {
                text.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
            } else {
                // Unclosed thinking tag mid-stream: hide trailing thinking tail until `</think>` arrives.
                text.removeSubrange(openRange.lowerBound..<text.endIndex)
                break
            }
        }
        return text
    }

    /// Returns the index in `messages` of an existing bubble that represents the same turn
    /// by exact `id` / `persistedEventID`, active assistant `turnID`, `(isUser, normalizedText)`
    /// within the applicable window, or a trailing partial bubble upgraded by a finalized message.
    static func matchingIndex(
        for incoming: CoordinatorChatMessage,
        in messages: [CoordinatorChatMessage],
        windowSeconds: TimeInterval = CoordinatorMessageDeduplicator.windowSeconds,
        isHydrationReplay: Bool = false,
        excludingIndices: Set<Int> = []
    ) -> Int? {
        // 1. Exact ID or reconciled persisted server event ID match (prefer newest on live turns).
        for idx in messages.indices.reversed() {
            if excludingIndices.contains(idx) { continue }
            let existing = messages[idx]
            if existing.id == incoming.id {
                return idx
            }
            if let persisted = existing.persistedEventID, !persisted.isEmpty,
               (persisted == incoming.id || persisted == incoming.persistedEventID) {
                return idx
            }
            if let incomingPersisted = incoming.persistedEventID, !incomingPersisted.isEmpty,
               existing.id == incomingPersisted {
                return idx
            }
        }

        // 2. Active assistant streaming turn ID match (`text.delta` -> `turn.completed`).
        if !incoming.isUser, let incomingTurnID = incoming.turnID, !incomingTurnID.isEmpty {
            let latestUserIdx = isHydrationReplay ? nil : messages.lastIndex(where: { $0.isUser })
            for idx in messages.indices.reversed() {
                if excludingIndices.contains(idx) { continue }
                if let latestUserIdx, idx < latestUserIdx { break }
                let existing = messages[idx]
                if !existing.isUser && existing.turnID == incomingTurnID {
                    return idx
                }
            }
        }

        let incomingNorm = normalizedText(incoming.text)
        guard !incomingNorm.isEmpty else { return nil }

        let effectiveWindow = isHydrationReplay ? max(windowSeconds, hydrationWindowSeconds) : windowSeconds

        // For live (non-hydration) messages, never match/collapse a new turn into an earlier
        // bubble from BEFORE the latest message of the opposite role (prevents backwards order!).
        let floorIndex: Int = {
            guard !isHydrationReplay else { return 0 }
            if let lastOpposite = messages.lastIndex(where: { $0.isUser != incoming.isUser }) {
                return lastOpposite + 1
            }
            return 0
        }()

        // 3. Role + normalized text or partial-prefix match within window.
        for idx in messages.indices.reversed() {
            if idx < floorIndex { break }
            if excludingIndices.contains(idx) { continue }
            let existing = messages[idx]
            guard existing.isUser == incoming.isUser else { continue }
            let delta = abs(existing.timestamp.timeIntervalSince(incoming.timestamp))
            if delta <= effectiveWindow {
                let existingNorm = normalizedText(existing.text)
                if existingNorm == incomingNorm {
                    return idx
                }
                if existing.partial && (incomingNorm.hasPrefix(existingNorm) || existingNorm.hasPrefix(incomingNorm)) {
                    return idx
                }
                if !isHydrationReplay,
                   !existing.isUser,
                   existing.partial,
                   delta <= 60.0,
                   idx == messages.indices.last,
                   (existing.turnID == nil || incoming.turnID == nil || existing.turnID == incoming.turnID) {
                    return idx
                }
            }
        }
        return nil
    }

    /// Returns true if `existingID` still sits strictly AFTER the latest user message in `messages`
    /// (so continuing an active assistant voice turn can never overwrite a bubble above the user prompt).
    static func canContinueAssistantBubble(eventID: String, in messages: [CoordinatorChatMessage]) -> Bool {
        guard let existingIdx = messages.lastIndex(where: { $0.id == eventID || $0.persistedEventID == eventID }) else {
            return true
        }
        if let latestUserIdx = messages.lastIndex(where: { $0.isUser }), existingIdx < latestUserIdx {
            return false
        }
        return true
    }

    /// Finds the safe exact ID match index, respecting live turn boundaries so a live assistant message
    /// never overwrites an old assistant bubble located before the latest user message.
    static func isStaleAssistantMatch(idx: Int, incomingIsUser: Bool, isHydrationReplay: Bool, in messages: [CoordinatorChatMessage]) -> Bool {
        guard !isHydrationReplay, !incomingIsUser else { return false }
        guard let latestUserIdx = messages.lastIndex(where: { $0.isUser }) else { return false }
        return idx < latestUserIdx
    }
}

/// One executed line and its six clocks (ms), for the popover and History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // confirmation wait inside Act
    var totalMs: Double { [see, send, think, act, app, check].compactMap { $0 }.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    /// A UUID the app assigns when it first sees the task. Older history.json
    /// records kept the brain's task id here; they still load.
    var id: String
    /// "<brain session>/<task id>": the brain numbers tasks from 1 in every
    /// session, so the raw task id is not unique. Nil in older records.
    var run: String?
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var duration: Double { (ended ?? Date()).timeIntervalSince(started) }
    var landed: Bool { state == "done" }
}

/// A request waiting for the brain. A string literal is a typed request.
struct PendingText: Equatable, ExpressibleByStringLiteral {
    var text: String
    init(text: String) { self.text = text }
    init(stringLiteral value: String) { self.init(text: value) }
}

/// History bookkeeping: brain events land on the record of their own run.
enum TaskBook {
    static func run(session: String?, task: String) -> String { "\(session ?? "")/\(task)" }

    /// Applies a task update; a task first seen gets a new record (fresh
    /// UUID, start time and mode) even when an older run had the same task id.
    static func update(_ t: TaskUpdated, session: String?, mode: String, in tasks: inout [TaskRecord], now: Date = Date()) {
        let key = run(session: session, task: t.task_id)
        if let i = tasks.firstIndex(where: { $0.run == key }) {
            tasks[i].state = t.state
            tasks[i].title = t.title
            if let n = t.notes { tasks[i].notes = n }
            if t.state == "done" || t.state == "stopped" { tasks[i].ended = tasks[i].ended ?? now }
        } else {
            let ended: Date? = t.state == "done" || t.state == "stopped" ? now : nil
            tasks.insert(TaskRecord(id: UUID().uuidString, run: key, title: t.title, state: t.state, started: now, ended: ended,
                                    mode: mode, notes: t.notes ?? []), at: 0)
        }
        tasks = retainingHistory(tasks, session: session)
    }

    /// Keep the newest 200 finished records and this session's unfinished
    /// runs. An unfinished record of an earlier session (the app or the brain
    /// quit mid-task) never finishes, so it counts toward the 200 like a
    /// finished one instead of staying forever.
    static func retainingHistory(_ tasks: [TaskRecord], session: String?) -> [TaskRecord] {
        let prefix = run(session: session, task: "")
        var kept = 0
        return tasks.filter { task in
            if task.state == "active" || task.state == "queued", task.run?.hasPrefix(prefix) ?? false { return true }
            kept += 1
            return kept <= 200
        }
    }

    /// The active task of this session (never a stale record from history).
    static func activeIndex(session: String?, in tasks: [TaskRecord]) -> Int? {
        let prefix = run(session: session, task: "")
        return tasks.firstIndex { $0.state == "active" && ($0.run?.hasPrefix(prefix) ?? false) }
    }

    /// Records a finished command as a step of the active task, matching
    /// command ids within that record only.
    static func record(_ step: Step, session: String?, in tasks: inout [TaskRecord]) {
        guard let i = activeIndex(session: session, in: tasks) else { return }
        if let j = tasks[i].steps.firstIndex(where: { $0.id == step.id }) { tasks[i].steps[j] = step } else { tasks[i].steps.append(step) }
    }

    /// The step a clock report belongs to: command ids restart with each
    /// brain session, so only this session's records are searched.
    static func stepIndex(cmd: String, session: String?, in tasks: [TaskRecord]) -> (Int, Int)? {
        let prefix = run(session: session, task: "")
        for i in tasks.indices where tasks[i].run?.hasPrefix(prefix) ?? false {
            if let j = tasks[i].steps.firstIndex(where: { $0.id == cmd }) { return (i, j) }
        }
        return nil
    }
}

enum ConnectionStatus: Equatable { case off, connecting, connected, unreachable(String) }

/// App-wide macOS window appearance preference persisted in UserDefaults.
enum AppAppearanceMode: String, CaseIterable, Hashable, Sendable {
    case system
    case light
    case dark

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// True for AppKit's system-owned menu bar windows (`NSStatusBarWindow`), which must
    /// always follow the real macOS system menu bar appearance — never the app's Light/Dark setting.
    static func isSystemStatusBarWindow(_ window: NSWindow) -> Bool {
        NSStringFromClass(type(of: window)).contains("StatusBar")
    }

    func applyToApp() {
        let target = nsAppearance
        let apply = {
            // Keep NSApp.appearance nil so NSStatusBar.system always renders the menu bar icon
            // in the real macOS system appearance (auto-adapting to wallpaper & system theme).
            NSApp?.appearance = nil
            for window in NSApp?.windows ?? [] {
                if Self.isSystemStatusBarWindow(window) {
                    window.appearance = nil
                } else {
                    window.appearance = target
                }
            }
        }
        guard Thread.isMainThread else {
            DispatchQueue.main.async(execute: apply)
            return
        }
        apply()
    }
}

/// Strict 4-state voice capture modality. While Live is on, the service says which of its two kinds it is.
enum VoiceCaptureMode: Equatable, Sendable {
    case idle
    /// Live with AIs that listen and speak at the same time.
    case liveDuplex
    /// Live with AIs that get a whole thought and answer afterwards.
    case turnTalk
    case turnDictate

    var isLive: Bool { self == .liveDuplex || self == .turnTalk }
}

/// Completed single-turn dictation event emitted when `dictation.final` arrives (or dictation finishes offline).
struct DictationFinalEvent: Equatable, Sendable {
    let id: UUID
    let text: String
    let autoSend: Bool
}

/// Deterministic client-side hands-free auto-endpoint tracker.
/// Gives the service's Silero VAD (`800–950 ms`) first chance to endpoint via `input.audio.ended`,
/// and guarantees automatic `input.audio.end` flush after `pauseBudget` (`1.15 s`) of silence
/// whenever speech occurred without service endpointing — preventing Live/Hands-Free turns from
/// ever stalling silently after the user finishes talking.
struct HandsFreeEndpointTracker: Equatable, Sendable {
    var speechThreshold: Double
    var silenceThreshold: Double
    var minSpeechDuration: TimeInterval
    var pauseBudget: TimeInterval

    private(set) var speechStartedAt: TimeInterval?
    private(set) var hasArmedSpeech: Bool = false
    private(set) var silenceStartedAt: TimeInterval?

    init(
        speechThreshold: Double = 0.055,
        silenceThreshold: Double = LivingSignalTokens.silenceThreshold,
        minSpeechDuration: TimeInterval = 0.12,
        pauseBudget: TimeInterval = 1.15
    ) {
        self.speechThreshold = speechThreshold
        self.silenceThreshold = silenceThreshold
        self.minSpeechDuration = minSpeechDuration
        self.pauseBudget = pauseBudget
    }

    var hasPendingSpeech: Bool { hasArmedSpeech }

    mutating func reset() {
        speechStartedAt = nil
        hasArmedSpeech = false
        silenceStartedAt = nil
    }

    /// Disarms the current utterance when the service already endpointed it (`input.audio.ended`
    /// or final user `live.transcript`), preventing any duplicate `input.audio.end` flush.
    mutating func noteServiceEndpointed() {
        reset()
    }

    /// Feeds one live perceptual mic level sample (`0...1`) at monotonic uptime `now`.
    /// Returns `true` exactly once when an armed spoken utterance pauses for `pauseBudget`.
    @discardableResult
    mutating func sample(level: Double, now: TimeInterval) -> Bool {
        let lv = level.isFinite ? max(0.0, min(1.0, level)) : 0.0
        if lv >= speechThreshold {
            silenceStartedAt = nil
            if speechStartedAt == nil {
                speechStartedAt = now
            }
            if let started = speechStartedAt, now - started >= minSpeechDuration {
                hasArmedSpeech = true
            }
            return false
        }
        if lv < silenceThreshold {
            guard hasArmedSpeech else {
                speechStartedAt = nil
                silenceStartedAt = nil
                return false
            }
            if silenceStartedAt == nil {
                silenceStartedAt = now
                return false
            }
            if let silentSince = silenceStartedAt, now - silentSince >= pauseBudget {
                reset()
                return true
            }
            return false
        }
        // In the hysteresis band `[silenceThreshold, speechThreshold)`:
        // keep armed state intact and honor any already-running silence timer.
        return tick(now: now)
    }

    /// Watchdog tick advancing an active post-speech silence timer even if no new level arrived.
    @discardableResult
    mutating func tick(now: TimeInterval) -> Bool {
        guard hasArmedSpeech, let silentSince = silenceStartedAt else { return false }
        if now - silentSince >= pauseBudget {
            reset()
            return true
        }
        return false
    }
}

/// The brain uses Listening between tasks even when the client microphone is closed.
struct MenuBarActivity {
    let label: BuddyState
    let microphoneOpen: Bool

    var displayLabel: BuddyState {
        guard label == .idle || label == .listening else { return label }
        return microphoneOpen ? .listening : .idle
    }

    var isActive: Bool {
        microphoneOpen || label == .thinking || label == .working || label == .waiting
    }
}

/// App-wide state. Settings persist in UserDefaults, history in Application
/// Support, API keys in the Keychain (never in files).
final class AppState: ObservableObject {
    /// Where settings persist. `--self-test` swaps in a throwaway suite before
    /// `shared` is first touched, so a test never changes the user's settings.
    /// Only the app's entry points set it. Tests pass their own store to
    /// `init(store:)` instead: tests run in parallel, and one that swapped this
    /// global changed the settings another test's AppState read.
    static var store = UserDefaults.standard
    static var memoryDirectory = MemoryStore.defaultDirectory
    @MainActor static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))
    let memory: MemoryStore
    private var liveAdapter: String?
    private var requestedLive: (id: String, dictate: Bool, valid: () -> Bool)?
    private var requestedDraft: String?

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if mode.postsInput {
                defaults.removeObject(forKey: Self.toldModeIsHeldKey)
                overlay.model.clearNotice(id: Self.modeHeldNoticeID)
            }
            if mode != oldValue, let active = session {
                active.close()
                session = nil
                status = .off
                // Connected AIs and an open Live mic can't open the new session themselves.
                connect()
            }
        }
    }
    private static let toldModeIsHeldKey = "toldModeIsHeld"
    private static let modeHeldNoticeID = "mode-held"
    private static let modeHeldNoticeText = "Your AIs can't click or type right now."
    /// An AI was held back by Preview or Guide. The person hears it once, until they pick another mode.
    @MainActor func modeHeld(by actor: String? = nil) {
        guard !mode.postsInput, !defaults.bool(forKey: Self.toldModeIsHeldKey) else { return }
        defaults.set(true, forKey: Self.toldModeIsHeldKey)
        let cleaned = actor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = cleaned.flatMap { $0.isEmpty || $0.lowercased() == "xdive" ? nil : $0 }
        let who = resolveNoticeActor(by: cleaned) ?? fallback
        overlay.model.tell(Self.modeHeldNoticeText, id: Self.modeHeldNoticeID, by: who, button: "Let them") { [weak self] in
            guard let self, !isReplayedInput() else { return }
            mode = .background
        }
    }

    /// Resolves one or more AI names (e.g. from `change.by`) to an AI here now; with several, picks the last one.
    @MainActor func resolveNoticeActor(by raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let present = hereByKey.map(\.actor)
        let pool = present.isEmpty ? actors : present
        func match(_ candidate: String) -> ActorSeen? {
            let wanted = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wanted.isEmpty else { return nil }
            let lower = wanted.lowercased()
            let matches = pool.filter { actor in
                actor.goes(by: wanted)
                    || actor.id.lowercased() == lower
                    || actor.name.lowercased() == lower
                    || ActiveActors.shortName(for: actor.name).lowercased() == lower
            }
            return matches.first(where: { actor in overlay.cursors.shown.contains { overlay.cursors.goes($0, by: actor.id) } }) ?? matches.first
        }
        if let direct = match(raw) { return direct.id }
        let pieces = raw
            .replacingOccurrences(of: ", and ", with: "\n")
            .replacingOccurrences(of: " and ", with: "\n")
            .replacingOccurrences(of: ",", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for piece in pieces.reversed() {
            if let found = match(piece) { return found.id }
        }
        return nil
    }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Ask before sending, deleting, paying or entering credentials (default
    /// on). Off: xdive asks only before quitting an app or closing a window
    /// or tab. Sent to the brain in session.create.
    @Published var confirmRisky: Bool { didSet { defaults.set(confirmRisky, forKey: "confirmRisky"); captureChanged(oldValue != confirmRisky) } }
    /// Seconds a question stays. Long enough to see it, read it and get to the mouse.
    static let countdownRange = 5...45
    @Published var countdown: Int {
        didSet {
            let clamped = min(Self.countdownRange.upperBound, max(Self.countdownRange.lowerBound, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "questionSeconds")
            session?.confirmCountdown = Double(countdown)
        }
    }
    @Published var appearanceMode: AppAppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: "appearanceMode")
            applyCurrentScreenLook()
        }
    }
    /// Selected canonical Screen Look preset ID (persisted in UserDefaults; decoded from
    /// bundled `screen-look-presets.json`). Switching updates Popover, Settings,
    /// and embedded Screen Layer / Desk WebViews instantaneously.
    @Published var screenLookID: String {
        didSet {
            let resolved = Theme.selectLook(screenLookID, notify: false)
            if resolved.id != screenLookID {
                screenLookID = resolved.id
                return
            }
            defaults.set(screenLookID, forKey: "screenLookID")
            applyCurrentScreenLook()
        }
    }
    /// Monotonic tick bumped on every Screen Look or Light/Dark switch so SwiftUI surfaces
    /// re-evaluate dynamic `Theme.Palette` tokens in-place without resetting navigation/scroll.
    @Published var screenLookRevision: Int = 0

    /// True when the active appearance resolves to dark mode (explicit Dark or macOS system dark).
    var effectiveIsDark: Bool {
        switch appearanceMode {
        case .dark: return true
        case .light: return false
        case .system:
            let app = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
            return Theme.isDark(app)
        }
    }

    /// Applies the persisted `appearanceMode` + `screenLookID` across AppKit windows,
    /// SwiftUI views (`screenLookRevision`), and embedded WKWebViews (`overlay.screenLayer`).
    func applyCurrentScreenLook() {
        let resolved = Theme.selectLook(screenLookID, notify: false)
        appearanceMode.applyToApp()
        let isDark = effectiveIsDark
        let webPayload = Theme.webThemePayload(for: resolved.id, isDark: isDark)
        overlay.screenLayer.setTheme(webPayload)
        let refresh = { [weak self] in
            guard let self else { return }
            self.screenLookRevision &+= 1
            for window in NSApp?.windows ?? [] where !AppAppearanceMode.isSystemStatusBarWindow(window) {
                window.contentView.map(Theme.redrawInCurrentLook)
                window.invalidateShadow()
            }
            NotificationCenter.default.post(
                name: Theme.lookDidChangeNotification,
                object: nil,
                userInfo: [
                    "lookID": resolved.id,
                    "isDark": isDark,
                    "webTheme": webPayload,
                ]
            )
        }
        if Thread.isMainThread {
            refresh()
        } else {
            DispatchQueue.main.async(execute: refresh)
        }
    }
    /// Controls whether the floating voice orb / companion pill is shown on screen.
    /// Hidden by default (`false`); all companion code stays intact and activates immediately when toggled ON.
    @Published var showFloatingVoiceOrb: Bool {
        didSet {
            defaults.set(showFloatingVoiceOrb, forKey: "showFloatingVoiceOrb")
            overlay.model.visible = showFloatingVoiceOrb
        }
    }
    /// The person switched listening off (paused, muted, or stopped it with the shortcut). Saved, so a talk mode
    /// that always listens stays closed after a restart, a reconnect or a wake, until they switch it on.
    @Published private(set) var listeningOff: Bool { didSet { defaults.set(listeningOff, forKey: "listeningOff"); forgetTurnedOff() } }
    /// Source-compatible alias for `showFloatingVoiceOrb`.
    var showBuddy: Bool {
        get { showFloatingVoiceOrb }
        set { showFloatingVoiceOrb = newValue }
    }
    /// A small card says who joined. The bell lists them either way.
    @Published var showsWhoJoins: Bool { didSet { defaults.set(showsWhoJoins, forKey: "showsWhoJoins") } }
    @Published var followCursor: Bool { didSet { defaults.set(followCursor, forKey: "followCursor"); overlay.model.followPointer = followCursor } }
    @Published var speed: Double {
        didSet {
            defaults.set(speed, forKey: "speed")
            session?.config.settleMs = settleMs
        }
    }
    /// Careful lets a window or page open before the next step; Fast doesn't wait.
    var settleMs: Int { speed < 0.25 ? 800 : speed > 0.75 ? 0 : 150 }
    static let showsScreensInCapturesKey = "showsScreensInCaptures"
    @Published var showsScreensInCaptures: Bool {
        didSet { defaults.set(showsScreensInCaptures, forKey: Self.showsScreensInCapturesKey) }
    }
    @Published var letModelSeeXdive: Bool {
        didSet {
            guard syncWindowPolicy else { return defaults.set(letModelSeeXdive, forKey: "seeXdive") }
            WindowPolicyStore.shared.letOwnAIsSee(Self.ownBundleID, letModelSeeXdive)
        }
    }
    private static let ownBundleID = Bundle.main.bundleIdentifier ?? "ai.xdive.app"
    private let syncWindowPolicy: Bool
    /// Screen Layer (Settings > "General and colors"): the model may draw marks on screen, sees
    /// the Screen Layer in full-screen frames (on by default), and the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet {
            defaults.set(drawingOn, forKey: "drawingOn")
            overlay.screenLayer.isPaused = !drawingOn
            if !drawingOn { MainActor.assumeIsolated { overlay.marks.clearAll() } }
        }
    }
    @Published var drawingsVisible: Bool {
        didSet {
            defaults.set(drawingsVisible, forKey: "drawingsVisible")
            overlay.screenLayer.setVisibleToModel(drawingsVisible)
            captureChanged(oldValue != drawingsVisible)
        }
    }
    @Published var cursorSpeed: Theme.Buddy.Speed {
        didSet { defaults.set(cursorSpeed.rawValue, forKey: "cursorSpeed"); Theme.Buddy.speed = cursorSpeed }
    }
    @Published var pointerStyle: PointerStyle {
        didSet {
            guard pointerStyle != oldValue else { return }
            pointerStyle.save(to: defaults)
            overlay.setPointerStyle(pointerStyle)
        }
    }
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// What happens by itself when xdive opens. Whoever set it up before, in any version, goes straight to work after an update: no film, no sound, no dark.
    /// They see it when they ask for it (`showMeRound`).
    enum Start: Equatable { case firstMinute(from: String?), work }
    var start: Start { onboarded ? .work : .firstMinute(from: firstMinuteBeat) }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only `privateApp`'s windows.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    @Published var privateApp: String { didSet { defaults.set(privateApp, forKey: "privateApp"); captureChanged(oldValue != privateApp && captureMode == .app) } }
    /// The companies the user accepted in the disclosure (what xdive
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet {
            defaults.set(consent.stored, forKey: "disclosureRecipients")
            letScreenBeSeen(consent.accepted != nil)
        }
    }
    /// Told whenever the person says yes, and at the start whether they had. The app's own state opens the eyes of every part with it.
    var letScreenBeSeen: (Bool) -> Void
    /// Live was asked for before the person agreed: agreeing turns it on.
    @Published var wantsLive = false
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(recipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Asks the person for it (set by the app delegate).
    var showDisclosure: () -> Void = {}
    /// The AI that wants to see the screen for what they asked it, while they're asked whether it may.
    private(set) var wantsToLook: String?
    /// How often they had written to an AI when they said "Later".
    private var writtenAtLater = -1
    /// The companies they said "Later" to. xdive doesn't come back to them by itself, only when somebody wants something that needs it.
    private(set) var putOff: Set<String> {
        get { Set(defaults.stringArray(forKey: "disclosureLater") ?? []) }
        set { defaults.set(newValue.isEmpty ? nil : newValue.sorted(), forKey: "disclosureLater") }
    }

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// xdive makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line in the popover when the daily check found a release.
    @Published var updateNote: String?
    /// The popover's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    /// "Only my voice" speaker-ID lock in Always-On Live mode (synced with brain `voice_gate_set`).
    @Published var voiceGateEnabled: Bool { didSet { defaults.set(voiceGateEnabled, forKey: "voiceGateEnabled") } }
    /// Display name of the active personal profile (Settings > "Your name, voice and face").
    @Published var activeProfileName: String { didSet { defaults.set(activeProfileName, forKey: "activeProfileName") } }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice & Footer Audio Mixer). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate") } }
    /// Separate microphone mute state (mutes YOUR mic input only — never mutes AI voice or sound effects).
    @Published var isMicMuted: Bool = false { didSet { forgetTurnedOff() } }
    /// Global AI voice playback mute (persisted in `defaults`, independent of mic mute and sound effects).
    @Published var voiceMuted: Bool {
        didSet {
            defaults.set(voiceMuted, forKey: "audio.voiceMuted")
            if voiceMuted { stopSpeakingNow() }
            speechChanged()
            syncVoiceVolume()
        }
    }
    /// Global AI voice playback volume `0.0...1.0` (persisted in `defaults`, synced to service & Kokoro `:8179`).
    @Published var voiceVolume: Double {
        didSet {
            let clamped = max(0.0, min(1.0, voiceVolume.isFinite ? voiceVolume : 1.0))
            if abs(clamped - voiceVolume) > 0.0001 {
                voiceVolume = clamped
                return
            }
            defaults.set(clamped, forKey: "audio.voiceVolume")
            if clamped <= 0.001 { stopSpeakingNow() }
            speechChanged()
            syncVoiceVolume()
        }
    }

    var effectiveVoiceGain: Double {
        voiceMuted ? 0.0 : voiceVolume
    }

    /// The Live model's voice plays only with Speak replies on (opt-in, off by
    /// default), never muted, and never in a quiet session.
    var liveVoice: Bool {
        voiceOn && !quietSessions && !voiceMuted && voiceVolume > 0.001 && !remotePlayerSelected
            && !isBehindTheLock
    }

    /// The running session hears of the new settings.
    func speechChanged() {
        session?.speakLive = voiceOn && !quietSessions
        if !liveVoice { session?.silenceLiveOutput() }
    }

    static let testReplyText = "Hi, I'm xdive. Hold the talk keys and tell me what to do."

    /// The service says one line in the picked voice. False when nobody could.
    func playSample() async -> Bool {
        let answer = try? await controlSocketSend(controlSocketPath, ["op": "say", "text": Self.testReplyText, "speaker_name": "xdive"], 30)
        return answer?["spoken"] as? Bool == true
    }

    /// Who hears, speaks and thinks, for every page that shows it.
    @MainActor lazy var voiceStack: VoiceStackStore = {
        let store = VoiceStackStore()
        store.ownerConnection = { [weak self] in self?.brain.ownerConnection(for: $0) }
        store.onGoesTo = { [weak self] in self?.hear(goesTo: $0) }
        store.onLiveChange = { [weak self] in self?.liveVoiceChanged(goesTo: $0) }
        store.onChangedByOther = { [weak self] in self?.voiceStackChangedByOther($0) }
        store.onVoices = { [weak self] in self?.voices = $0 }
        store.onThinker = { [weak self] in self?.overlay.model.clearNotice(id: Self.stuckNoticeID) }
        store.onForgottenKeys = { [weak self] accounts in
            guard let self else { return }
            for account in accounts where account.hasPrefix(BrainLaunch.serverKeys) {
                self.deleteSavedKey(account)
            }
            AppState.keyPresence.clear()
        }
        return store
    }()
    static let voiceChangeNoticeID = "voice-stack-change"
    static let substitutionPrefix = "voice-substitution:"
    var onPickVoice: ((String) -> Void)?

    @MainActor private func voiceSubstitution(_ change: VoiceSubstitution) {
        let id = Self.substitutionPrefix + change.key
        guard change.active else { return overlay.model.clearNotice(id: id) }
        let name = change.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let whose = name.isEmpty ? "One of your AIs' voices" : "\(name)'s voice"
        // No 'by' here. Even a visible cursor must leave this one in the bell.
        overlay.model.tell("\(whose) isn't here right now. You hear another one until it's back.",
                           id: id, button: "Pick another", close: "OK", isQuiet: true, dismissOnPress: false) { [weak self] in
            guard let self, !isReplayedInput() else { return }
            onPickVoice?(change.key)
        }
    }

    static let stuckNoticeID = "xdive-is-stuck"
    /// Brings Settings forward at one page. Set by the app delegate.
    var openSettings: (SettingsView.Pane) -> Void = { _ in }

    /// xDive can't answer until the person changes something. Its sentence stands on the screen with the button that leads there, whether the
    /// menu is open or not. The next answer takes it away, and so does another pick.
    @MainActor private func isStuck(_ words: String, until place: String?) {
        guard let pane = SettingsView.Pane.allCases.first(where: { $0.address == place }) else { return overlay.model.clearNotice(id: Self.stuckNoticeID) }
        overlay.model.tell(words, id: Self.stuckNoticeID, button: "Open Settings") { [weak self] in
            guard let self, !isReplayedInput() else { return }
            openSettings(pane)
        }
    }

    @MainActor func voiceStackChangedByOther(_ change: VoiceStackSnapshot.ExternalChange?) {
        guard let change else {
            overlay.model.clearNotice(id: Self.voiceChangeNoticeID)
            let goesOn = liveWaits && !live && disclosureAccepted
            liveWaitsSince = nil
            if goesOn { setLive(true) }
            return
        }
        let mark = change.mark
        let by = resolveNoticeActor(by: change.by)
        overlay.model.tell(
            change.text,
            details: change.details ?? [],
            id: Self.voiceChangeNoticeID,
            mark: mark,
            by: by,
            button: "Undo",
            close: "Keep",
            isQuiet: true
        ) { [weak self] takeBack in
            guard let self else { return nil }
            guard !self.isReplayedInput() else { return "Only you can answer this." }
            guard let problem = await self.voiceStack.answerExternalChange(takeBack: takeBack, mark: mark) else { return nil }
            return problem == Self.noService ? problem : (takeBack ? "Couldn't undo it. Try again." : "Couldn't save that. Try again.")
        }
    }
    /// A voice setting the service didn't take.
    @Published var voiceProblem: String?
    static let notSaved = "That wasn't saved. Make sure xdive is running."
    private let (speakSaves, rateSaves) = (SavesInOrder(), SavesInOrder())

    /// The first minute once more, and one of their tours (Settings > "General and colors"). Set by the app delegate.
    var showMeRound: () -> Void = {}
    var startTour: (Tour) -> Void = { _ in }

    /// Opens the Drawing & Layers toolbar (⌘⇧D). Set by the app delegate.
    var openDrawingAndLayersToolbar: () -> Void = {}

    /// Handles chrome/host trigger operations (`undock`, `dock`, `toggle_dock`, `show_everyone`, `view_surfaces`).
    var onChromeTrigger: ((String, [String: JSONValue]) -> Void)?

    /// Shows the menu, wherever it is shown now.
    var onOpenMenu: (() -> Void)?
    /// Opens the `1 / K / All` live actor surface viewer window for the given actors (empty = All).
    var onOpenSurfaceViewer: (([ActorSeen]) -> Void)?
    var onOpenSharedScreen: ((String) -> Void)?
    /// The sign of the screens stands in the menu now, among these panels, at this place on the screen.
    var onWallSign: ((ScreenLookHoverPopoverGroup, @escaping () -> CGRect) -> Void)?
    var onPeerMessageToast: ((String, String, String?, String?, String?, String?, String) -> Void)?
    /// Somebody came, for the first time ever or once more.
    var onJoined: ((ActorSeen, Bool) -> Void)?

    /// Strict 4-state modality separation: `.idle`, `.liveDuplex` (streaming peers only), `.turnTalk` (everybody), `.turnDictate` (lossless single-turn dictation).
    @Published var voiceCaptureMode: VoiceCaptureMode = .idle {
        didSet {
            if voiceCaptureMode != .turnDictate, let id = requestedDraft {
                requestedDraft = nil
                replyToLive(id, "stopped")
            }
        }
    }
    /// Live streaming preview for `.turnDictate` written straight into the composer draft (zero popover height bounce).
    @Published var dictationDraftText: String = ""
    /// Emitted once when a `.turnDictate` utterance finalizes (`dictation.final`), carrying `autoSend` intent.
    @Published var dictationFinalEvent: DictationFinalEvent? = nil
    private var dictationAutoSendRequested: Bool = false
    /// Service-minted `event_id` captured from the current `live.transcript` envelope before `s.events.liveTranscript` fires.
    private var pendingLiveTranscriptEventID: String? = nil
    /// Non-reflowing subtle overlay toast for `actor_open_in` clipboard/focus feedback.
    @Published var openInToast: String? = nil
    private var openInToastTask: Task<Void, Never>? = nil
    /// 5-second TTL cache for `installed_harnesses` per actor so hovering peer rows feels instant.
    private var harnessCache: [String: (fetchedAt: Date, items: [InstalledHarnessItem])] = [:]
    static let harnessCacheTTL: TimeInterval = 5.0

    /// Streaming replies and spoken clauses share one assistant bubble.
    private var activeVoiceAssistantEventID: String?
    private var activeVoiceAssistantText: String = ""

    /// Deterministic client-side hands-free auto-endpoint safety net (guarantees that speaking
    /// and pausing ~pauseBudget automatically sends `input.audio.end` even if service VAD misses).
    var handsFreeEndpointTracker = HandsFreeEndpointTracker()
    /// Injectable hook for unit-testing hands-free auto-endpoint dispatch without a live socket.
    var onHandsFreeAutoEndpoint: (() -> Void)?

    /// Live pending peer decisions auto-polled from `GET /api/decisions`.
    @Published var pendingDecisions: [CoordinatorDecisionItem] = [] { didSet { syncOverlayActors() } }
    @Published var respondingDecisionIDs: Set<String> = []
    /// Lightweight room transcript feed (user messages steered to peers + peer replies).
    @Published var coordinatorMessages: [CoordinatorChatMessage] = []
    /// True while voice was actively heard for the current utterance.
    @Published var heardVoiceActive: Bool = false
    @Published var lastHeardUtterance: String? = nil
    /// The panel can also be in the picture sent to an AI.
    @Published private var unfinishedWords = ""
    var liveVoicePartialText: String {
        get { overlay.model.hideForCapture ? "" : unfinishedWords }
        set { unfinishedWords = newValue }
    }
    /// Brief subtle confirmation when an utterance was heard and no peer spoke back.
    @Published var silentAckActive: Bool = false
    /// Last real dispatch error when steering a peer directly fails (e.g. peer disconnected).
    @Published var peerDispatchError: String? = nil
    /// Crisp 1-line delivery receipt after steering peers (e.g. "Sent to 11 peers" / "Sent to Freya").
    @Published var peerDispatchReceipt: String? = nil
    private var peerDispatchReceiptResetTask: Task<Void, Never>?
    /// The service is still loading what turns sound into words. What they say meanwhile arrives a little later.
    @Published private(set) var getsReadyToHear = false
    /// What hears them and what their AIs speak with. Whoever opens the microphone on a Mac that has neither gets both.
    let speech: SpeechModels
    /// Why nobody can hear them yet (`SpeechModels.soon`).
    @Published private(set) var hearsSoon: String?
    /// "Ada got it: " and the words, until the next ones come.
    @Published private(set) var whoGotIt: String?
    /// Whether xdive listened already when a click on an AI opened the microphone. Nil: no click opened it.
    private var listenedBeforeTheClick: Bool?
    /// Something was said since Live opened, so typing closes nothing any more.
    private var somethingWasSaid = false
    /// Live went off in the middle of a thought, and that thought is still on its way.
    private enum LastWords { case none, sent, ended, heard }
    private var lastWords = LastWords.none
    /// The line about a missing permission. It goes when the permission is there.
    private var permissionLine: String?
    /// An AI's press is never the person's choice to be heard. Replaced in tests.
    var isReplayedInput: () -> Bool = { InjectedInput.pressed() }
    static let turnedOff = "You turned the microphone off, so nobody hears you."
    static let noService = "xdive isn't answering."
    /// Open-DATA peer catalog fetched from `GET /api/peer-catalog`.
    /// Persistent open/tab state for the inline Add Peer launcher so clicking away never resets it.
    @Published var addPeerLauncherOpen: Bool = false
    @Published var addPeerSelectedTab: String = ""
    @Published var peerCatalog: PeerCatalogPayload? = nil
    /// Multi-room state fetched from `GET /api/rooms`.
    @Published var rooms: [RoomSummary] = []
    /// The menu shows the AIs of all rooms, not only of the one it is in.
    @Published var showsAllRooms = false
    /// The window and the Voices menu use the same room and order.
    var liveAgents: [ActorSeen] {
        let ids = Set(shownActors.map(\.id))
        return ActiveActors.strip(from: displayedActors.filter { ids.contains($0.id) }).visible
    }
    var showsAIs: Bool { !liveAgents.isEmpty }
    /// Who hears the next message, as it was chosen in the list of AIs.
    @Published private(set) var whoHears: WhoHears = .everybody
    /// The person's order, pins and groups of AIs.
    @MainActor private(set) lazy var aiList: AIList = {
        let list = AIList(store: defaults) { [weak self] request in
            guard let self else { throw CancellationError() }
            return try await controlSocketSend(controlSocketPath, request, 4.0)
        }
        list.onRefused = { [weak self] in self?.showOpenInToast($0) }
        list.onWhoHears = { [weak self] next in if self?.whoHears != next { self?.whoHears = next } }
        whoHearsWatch.append(list.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in MainActor.assumeIsolated { self?.showWhoHears() } })
        return list
    }()
    private var whoHearsWatch: [AnyCancellable] = []
    /// The microphone was opened with the pen, and closes with it.
    private var talksWithThePen = false
    /// They were heard already when they took the pen out, so putting it away closes nothing.
    private var talkedBeforeThePen = false
    /// The panel was closed while they dictated.
    /// They ended the dictating to read it first, and its words are on their way.
    @Published private(set) var waitsForWords = false
    private var dictations = 0
    private var leftDictating = false { didSet { boxHasIt = false } }
    /// A box out of sight has the words already.
    private var boxHasIt = false
    private var panelIsSeen: @MainActor () -> Bool = { true }
    private(set) var staysClosedAtThePen: Bool {
        get { defaults.bool(forKey: "staysClosedAtThePen") }
        set { defaults.set(newValue, forKey: "staysClosedAtThePen") }
    }
    /// Another program hears them, or nobody can say whether one does. Only asked while xdive doesn't. A test says it itself.
    lazy var microphoneIsTaken: () -> Bool = { [weak self] in
        let all = self?.microphones.inputDevices() ?? []
        return all.isEmpty || all.contains { MicrophoneUse.isOpen($0.id) != false }
    }
    @Published var activeRoomID: String = "main"
    private var silentAckResetTask: Task<Void, Never>?
    private var turnEmittedAssistantOutput: Bool = false
    /// Optional injectable HTTP transports for deterministic unit testing.
    var deskEventTransport: ((URLRequest) async throws -> (Data, URLResponse))?
    var coordinatorMessagesTransport: ((URLRequest) async throws -> (Data, URLResponse))?
    var peerTransport: ((URLRequest) async throws -> (Data, URLResponse))?
    /// Live popover visibility synced into `SoundCuePlayer` for context-aware sound gating.
    @Published var popoverIsOpen: Bool = false
    var sharingComputerSound = false
    /// Their microphone goes to everybody in a friend's room.
    @Published var isHeardInRoom = false
    @Published var coordinatorChatExpanded: Bool = false
    private var lastChimedAssistantNorm: String = ""
    private var lastChimedAssistantAt: Date = .distantPast
    private var previousActiveActorWork: [String: String] = [:]
    private var serviceActivityWSTask: URLSessionWebSocketTask?
    private var serviceActivityWSSession: URLSession?
    private var timesAskedWho: [String: Int] = [:]
    var hasCompletedInitialDecisionPoll: Bool = false
    /// Optional hook for unit testing sound cue dispatches cleanly without hardware audio.
    var onSoundCue: ((SoundCueEvent) -> Void)?
    /// Active verified speaker / owner profile identity synced from service voice-print & person profile DATA.
    @Published var activeSpeakerId: String? = nil
    @Published var activeSpeakerName: String? = nil {
        didSet { overlay.model.activeSpeakerName = activeSpeakerName }
    }
    @Published var activeSpeakerVerified: Bool = false {
        didSet { overlay.model.activeSpeakerVerified = activeSpeakerVerified }
    }
    /// Per-agent muted IDs persisted in `~/.xdive/muted-actors.json` and honored by `xdive-service`.
    @Published var mutedActorIDs: Set<String> = AppState.loadMutedActorIDs()
    /// User-resized menu-bar popover dimensions persisted in `defaults` (`nil` = default auto-sizing).
    static let popoverCustomWidthKey = "popoverCustomWidth"
    static let popoverCustomHeightKey = "popoverCustomHeight"
    @Published var popoverCustomWidth: CGFloat? = nil
    @Published var popoverCustomHeight: CGFloat? = nil
    var decisionsBaseURLOverride: URL?
    var decisionsTransport: ((URLRequest) async throws -> (Data, URLResponse))?
    var decisionPollIntervalSeconds: TimeInterval = 5.0
    var coordinatorDecisionPollTask: Task<Void, Never>?

    @Published var activeAttentionDevice = "mac"
    @Published private(set) var remotePlayerSelected = false
    @Published var activeAttentionSeq = 0
    @Published var attentionProblem: String?

    /// The service reports rendering separately from dispatch. This records no transcript.
    struct VoiceDelivery: Decodable {
        struct Audio: Decodable {
            struct Route: Decodable {
                let device_uid: String?
                let device_name: String?
                let is_virtual: Bool?
            }
            let output_route: Route?
            let partial: Bool
            let rendered_frames: UInt64
            let expected_frames: UInt64
            let error_code: String?
        }
        let state: String
        let audible: Bool
        let confidence: String
        let reason: String?
        let audio: Audio
    }
    @Published private(set) var lastVoiceDelivery: (id: String, receipt: VoiceDelivery)?

    /// Shown when only the owner can speak and the voice was not theirs.
    @Published var voiceGateNotice: String?
    private var speechExpiry: Task<Void, Never>?
    /// How long a spoken turn may wait for delivery before the screen says the AI is busy or not answering.
    var hearsAnswerTimeout: Duration = .seconds(5)
    private var deliveryWatchdog: Task<Void, Never>?
    private var pendingVoiceTurn: (words: String, speaker: LiveTranscript.Speaker?, face: String?, listenerID: String?)?
    private var hearsTrouble: (actorID: String, reach: BuddyModel.Hears.Reach)?

    /// DND / quiet-hour diverted Locket Drops inbox (`drop_list` / `drop_ack`).
    @Published var dropsInbox: [LocketDropItem] = []
    @Published var unreadDropsCount: Int = 0

    /// Live AI-conjured moment tour launch status (V80-3).
    /// The tours that show the person round.
    @MainActor private(set) lazy var tours = Tours { [weak self] in await self?.askService($0) }
    /// How many AIs the person's last message went to and how many went out, and how many things they put on the drawing layer.
    private(set) var written = (to: 0, times: 0), itemsDrawn = 0

    lazy var gazeClicks: EventPoster = reachesService ? CGEventPoster() : RecordingPoster()
    /// The stickers you picked yourself: they make no sound, you know that they are there.
    var pickedStickers: Set<String> = []

    /// ethös OAuth sign-in and short-lived room passes (credentials live in the Mac Keychain only).
    @MainActor lazy var ethosAuth: EthosAuthController = EthosAuthController(defaults: defaults)

    /// Live Screen Sharing (V80-22) and Phase S2 Isolated Actor Surface Streaming Hub.
    @MainActor lazy var surfaceShare: LiveSurfaceShareController = LiveSurfaceShareController(appState: self, ethosAuth: ethosAuth)
    @MainActor lazy var actorSurfaceHub: ActorSurfaceStreamHub = .shared
    @MainActor lazy var moments = Moments.of(self)

    /// Plan 2 thin open-DATA controllers (Party presence, Profile triggers, Chimes & schedules, Tool rules, Spatial chrome placement).
    @MainActor lazy var partyPresence: PartyPresenceController = PartyPresenceController { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }
    @MainActor lazy var profileTriggers = ProfileTriggersStore()
    let stopProfileRecording = PassthroughSubject<Void, Never>()
    @MainActor lazy var chimesAndSchedules = ChimesAndSchedulesStore()
    @MainActor lazy var toolRules = ToolRulesStore()
    lazy var surfacePlacementStore: SurfacePlacementStore = SurfacePlacementStore { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }

    /// Shortcuts, microphone and voices (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open || companion.wheel != oldValue.wheel {
                shortcutsChanged?()
            }
            if companion.talkMode != oldValue.talkMode { talkModeChanged(from: oldTalkMode(oldValue)) }
            if companion.agentVoices != oldValue.agentVoices { sendAgentVoices() }
        }
    }

    private func talkModeChanged(from old: TalkMode) {
        listeningOff = false
        if listening { stopListening() }
        // The brain's silence ending is set when its session opens; the new session opens the mic itself if it should.
        if talkMode.end_on_silence_ms != old.end_on_silence_ms || talkMode.addressed_only != old.addressed_only {
            connect()
        } else {
            startIfAlwaysListening()
        }
    }

    /// Every way to talk: the app's rows and the person's own (TalkModes).
    var talkModes = TalkModes.load(shipped: Bundle.main.url(forResource: "talk-modes", withExtension: "json"))
    /// The talk mode in use. The app always ships its rows, so one is there.
    var talkMode: TalkMode { oldTalkMode(companion) }
    private func oldTalkMode(_ c: CompanionSettings) -> TalkMode {
        TalkModes.chosen(c.talkMode, in: talkModes)
            ?? TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])
    }

    /// The talk shortcut or the connection did something: open or close the microphone as the talk mode says.
    func talk(_ event: TalkMode.Event) {
        var event = event
        if event == .keyDown {
            talkKeyHeld = true
            question = Question(number: question.number + 1, wasListening: listening, wasOff: listeningOff)
            MainActor.assumeIsolated { overlay.hand.hold() }
            if question.isRecorded { return }  // something is still circled, and you say it now
            // An open microphone closes when you let go: what you say until then may be about something you circle.
            question.closes = listening && talkMode.stops.contains(.keyDown)
            if question.closes { return }
        } else if event == .keyUp {
            talkKeyHeld = false
            if MainActor.assumeIsolated({ overlay.hand.letGo() }) { return askAboutCircled() }
            if question.closes { event = .keyDown }
            question.closes = false
        }
        switch TalkModes.action(event, mode: talkMode, listening: listening) {
        case .start: startListening()
        case .stop:
            if handsFree { listeningOff = true }
            stopListening()
        case .none: if event == .keyDown { stopSpeakingNow() }  // the talk shortcut still silences xdive
        }
    }

    /// The talk key was the beginning of a longer one, like the one that steps back. Then letting go of it switches nothing.
    func talkKeyWasForMore() { talkKeyHeld = false; question.closes = false }

    /// What you say while you circle something, and how you were heard before the key went down.
    private struct Question {
        var number = 0
        var wasListening = false, wasOff = false
        /// Letting go closes the microphone, unless you circled something.
        var closes = false
        /// It is recorded, and the service was asked for its words.
        var isRecorded = false, waits = false
        /// So long the service may take for the words, in seconds. After that you type them.
        static let answersWithin = 8.0
    }
    private var question = Question()

    /// Something is circled while you hold the key: you are heard until you let go, whatever your way to talk is. What you had
    /// begun to say belongs to it.
    private func hearQuestion() {
        guard !live, voiceCaptureMode != .turnDictate, !mic.isUnasked, checkReadiness(for: .spoken) == nil else { return }
        question.isRecorded = true
        guard listening else { return startTurnDictation() }
        voiceCaptureMode = .turnDictate
        sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("turn_dictate")]))
    }

    /// You let go. What you said comes back in words (`dictation.final`), and those go out with what you circled. If nobody could
    /// hear you, you type it.
    private func askAboutCircled() {
        let isHeard = question.isRecorded && listening && session != nil && status == .connected
        if question.isRecorded, listening {
            closeMicrophone()
            (voiceCaptureMode, dictationAutoSendRequested) = (.idle, false)
            if isHeard { endDictationAudio() } else { recovery.finish() }
        }
        listenAsBefore()
        guard isHeard else { return MainActor.assumeIsolated { overlay.askAboutCircled() } }
        let number = question.number
        question.waits = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Question.answersWithin) { [weak self] in
            if self?.question.number == number { self?.heardQuestion("") }
        }
    }

    private func heardQuestion(_ words: String) {
        guard question.waits else { return }
        question.waits = false
        if !listening { overlay.model.set(state: .idle) }
        MainActor.assumeIsolated { overlay.askAboutCircled(words) }
    }

    /// The key that means a question also switches always-listening. That was not what you wanted then.
    private func listenAsBefore() {
        (question.isRecorded, question.closes) = (false, false)
        guard handsFree else { return }
        listeningOff = question.wasOff
        if question.wasListening { startIfAlwaysListening() }
    }

    /// Who gets what you ask about something you circled: whom you name first, else the one you talk with, else who looks at it with you, else
    /// whom you last wrote to, else xdive itself when nobody is here. Somebody you never wrote to is only proposed (`isSure` is false).
    private func whoIsAsked(_ words: String) -> (actor: ActorSeen, isSure: Bool) {
        let here = ActiveActors.strip(from: actors).visible
        let last = MainActor.assumeIsolated { overlay.lookHere.who?.id } ?? defaults.string(forKey: Self.lastWrittenTo)
        let named = here.first { actor in
            let rest = words.range(of: ActiveActors.shortName(for: actor.name), options: [.anchored, .caseInsensitive]).map { words[$0.upperBound...] }
            return rest.map { $0.first?.isLetter != true } ?? false
        }
        let hearers = question.wasListening ? MainActor.assumeIsolated { chosenHearers } : []
        if let sure = named ?? (hearers.count == 1 ? hearers[0] : nil) ?? here.first(where: { $0.id == last }) { return (sure, true) }
        return here.first.map { ($0, false) } ?? (ActorSeen(id: Self.ownAgentName, name: Self.ownAgentName, voice: nil, working_on: nil, speaking: false), true)
    }
    private static let lastWrittenTo = "lastWrittenTo"

    /// The voices the brain's voice server speaks in (session.created `voices`); empty when the brain speaks nothing.
    @Published var voices: [VoiceChoice] = []
    /// Every actor row the brain reports (actors.updated), in the order sent: the Teammates list.
    @Published var actors: [ActorSeen] = [] {
        didSet {
            for notice in overlay.model.quietNotices where notice.id.hasPrefix(Self.substitutionPrefix) {
                let key = notice.id.dropFirst(Self.substitutionPrefix.count)
                if !actors.contains(where: { ($0.canonicalKey ?? $0.id) == key && $0.rests != true && !ActiveActors.isArchived($0) }) {
                    overlay.model.clearNotice(id: notice.id)
                }
            }
            AvatarStyleStore.shared.know(actors)
            syncOverlayActors()
        }
    }
    /// How the app talks to its service. Only the app's own state may: one built on other settings
    /// (a test) must never change the person's real rooms, voices or volume.
    var controlSocketSend: (_ socketPath: String, _ payload: [String: Any], _ timeoutSeconds: Double) async throws -> [String: Any] = BrainControlSocketClient.send

    private let reachesService: Bool

    var controlSocketPort: Int {
        if let port = brain.listeningPort { return port }
        if let port = URL(string: brainURL)?.port { return port }
        return 8765
    }

    var controlSocketPath: String {
        AIDesktops.defaultSettingsURL.deletingLastPathComponent()
            .appendingPathComponent("control-\(controlSocketPort).sock").path
    }

    private var currentWork: [AIAtWork] = []
    @Published private(set) var displayedActors: [ActorSeen] = []

    private func workChanged(_ rows: [AIAtWork]) {
        currentWork = rows
        syncOverlayActors()
        MainActor.assumeIsolated {
            overlay.cursors.hear(rows, now: BuddyModel.now)
            NoticeFeed.shared.aisAtWork(rows)
        }
    }

    private func syncOverlayActors() {
        let questions = Dictionary(pendingDecisions.compactMap { item in
            item.asker(in: actors).map { ($0.id, item) }
        }, uniquingKeysWith: { first, _ in first })
        let next = actors.map { actor in
            var shown = actor
            shown.activity = currentWork.first { $0.isWork(of: actor) }
            shown.question = questions[actor.id]?.displayQuestion
            shown.questionID = questions[actor.id]?.id
            return shown
        }
        if next != displayedActors { displayedActors = next }
        MainActor.assumeIsolated {
            overlay.cursors.know(displayedActors, connected: [])
            overlay.updateReceiver()
        }
    }
    /// xdive's own planner speaks under this name (the brain's PLANNER_NAME), so it has a voice of its own too.
    static let ownAgentName = "xdive"
    var ownVoice: String? { companion.agentVoices?[Self.ownAgentName] ?? voices.first { $0.default }?.id }
    func setVoice(_ voice: String, of agent: String) {
        var picks = companion.agentVoices ?? [:]
        picks[agent] = voice
        companion.agentVoices = picks
    }
    /// The voice the person chose for the one who is here. The service keeps it, also for what they say while no session is open.
    func setVoice(_ voice: String, of actor: ActorSeen) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if await setVoice(voice, from: nil, ofAI: actor.canonicalKey ?? actor.id) { setVoice(voice, of: actor.name) }
        }
    }
    /// `engine` is the one whose voices they saw, and the voice holds with that one. Nil is the one that speaks now. False: it wasn't kept.
    @MainActor
    @discardableResult
    func setVoice(_ voice: String, from engine: String?, ofAI key: String) async -> Bool {
        var pick = ["voice": voice]
        pick["engine"] = engine
        var isKept = await postPeerIdentity(key, pick)
        // The service can take longer than the app waits, and keep it all the same.
        if !isKept { isKept = Self.voice(await voiceNow(of: key), matches: voice) }
        if isKept { overlay.model.clearNotice(id: Self.substitutionPrefix + key) }
        NoticeFeed.shared.voiceWasSaved(isKept)
        return isKept
    }
    /// The service may put a record or engine prefix before the voice id.
    static func voice(_ stored: String?, matches id: String) -> Bool {
        guard let stored = stored?.lowercased(), !id.isEmpty else { return false }
        let id = id.lowercased()
        return stored == id || stored.hasSuffix(":" + id) || stored.hasSuffix("-" + id)
    }
    /// The voice an AI speaks with now, as the service says it.
    @MainActor
    private func voiceNow(of key: String) async -> String? {
        var request = URLRequest(url: ScreenLayerHostController.serviceURL().appendingPathComponent("api/actors"))
        request.timeoutInterval = 3
        guard let (data, _) = try? await performPeerHTTPRequest(request), let said = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = said["actors"] as? [[String: Any]] else { return nil }
        return Self.parseActors(from: rows).first { $0.id == key || $0.canonicalKey == key }?.voice
    }
    /// Behind a locked screen nobody can see who hears them, so nobody does. What listens all the time goes on with the unlocking.
    func screenLocked(_ isLocked: Bool) {
        MainActor.assumeIsolated { surfaceShare.guestControlScreenLocked(isLocked) }
        guard isLocked else {
            if lockEndedLive { sayNobodyHears() }
            lockEndedLive = false
            return microphoneMayWorkAgain()
        }
        MainActor.assumeIsolated { NoticeFeed.shared.hidePrivateReplies() }
        stopProfileRecording.send()
        if sharingComputerSound { MainActor.assumeIsolated { surfaceShare.stopComputerSound() } }
        if isHeardInRoom { MainActor.assumeIsolated { surfaceShare.stopTalking() } }
        MainActor.assumeIsolated { ActorHoverGlanceCard.stopHearing() }
        if live {
            endLive(notify: true)
            if handsFree { listeningOff = true }
            lockEndedLive = true
        } else if question.isRecorded {
            cancelListening()
        } else if voiceCaptureMode == .turnDictate {
            endDictatingWithThePanel()
        }
        stopListening(sounds: false)
    }
    /// The Mac goes to sleep, or a screen saver covers everything: macOS can't be asked about that.
    private var isCovered = false
    private var lockEndedLive = false
    /// For whatever opens a microphone. It asks macOS each time, because its news of a lock can come late or never.
    var isBehindTheLock: Bool { isCovered || macIsLocked() }

    var macIsLocked = { false }
    /// Whether macOS may turn the display off by itself.
    lazy var staysLit: (Bool) -> Void = { [weak self] on in
        self?.litUntil.map(ProcessInfo.processInfo.endActivity)
        self?.litUntil = on ? ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Somebody talks") : nil
    }
    private var litUntil: NSObjectProtocol?
    static let saverStarts = Notification.Name("com.apple.screensaver.didstart"), saverStops = Notification.Name("com.apple.screensaver.didstop")
    static func nobodySeesTheScreen(_ session: [String: Any]?) -> Bool {
        session?["CGSSessionScreenIsLocked"] as? Bool == true || session?["kCGSSessionOnConsoleKey"] as? Bool == false
    }

    @MainActor func closesTheMicrophoneWhileLocked(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
                                                   mac: NotificationCenter = DistributedNotificationCenter.default(),
                                                   macIsLocked: @escaping () -> Bool = { AppState.nobodySeesTheScreen(CGSessionCopyCurrentDictionary() as? [String: Any]) || CGDisplayIsAsleep(CGMainDisplayID()) != 0 }) {
        self.macIsLocked = macIsLocked
        for (center, name, isLocked) in [
            (mac, Notification.Name("com.apple.screenIsLocked"), true), (mac, Notification.Name("com.apple.screenIsUnlocked"), false),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, true), (workspace, NSWorkspace.sessionDidBecomeActiveNotification, false),
            // It may be locked by the time it wakes.
            (workspace, NSWorkspace.willSleepNotification, true), (workspace, NSWorkspace.didWakeNotification, nil),
            (workspace, NSWorkspace.screensDidSleepNotification, true), (workspace, NSWorkspace.screensDidWakeNotification, nil),
            (mac, Self.saverStarts, true), (mac, Self.saverStops, nil),
        ] as [(NotificationCenter, Notification.Name, Bool?)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.isCovered = isLocked == true && (self.isCovered || name == NSWorkspace.willSleepNotification || name == Self.saverStarts)
                self.screenLocked(isLocked ?? self.isBehindTheLock)
                // macOS may tell of the unlocking a moment before it is done.
                if isLocked != true {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        if let self, !self.isBehindTheLock { self.screenLocked(false) }
                    }
                }
            }
        }
        // Whoever talks doesn't touch the Mac. The display stays on as in a video call, so they go on seeing who hears them.
        whoHearsWatch.append($live.combineLatest($isMicMuted, $listeningOff, $isHeardInRoom).map { $0 && !$1 && !$2 || $3 }.removeDuplicates().sink { [weak self] in self?.staysLit($0) })
    }
    func sendAgentVoices() { session?.setVoices(companion.agentVoices ?? [:]) }

    private func startIfAlwaysListening() {
        if status == .connected, !listening, !listeningOff, !isBehindTheLock { talk(.connected) }
    }

    /// The Mac woke, its default microphone changed, or the open microphone stopped delivering sound: a talk mode
    /// that opens on `woke` opens the microphone again, so hands-free never stays closed without the person asking.
    func microphoneMayWorkAgain() {
        if status == .connected, !live, !listeningOff, !isBehindTheLock { talk(.woke) }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings shows it.
    @Published var openShortcutNote: String?
    /// The open shortcut, only when it works on this Mac.
    var workingOpenShortcut: Shortcut? { openShortcutNote == nil ? companion.open : nil }
    /// Set on the launch where a saved talk shortcut was moved off a macOS clash.
    @Published var talkMovedNote: String?
    /// The latest answer xdive gave in words (Copy / Insert).
    @Published var answer: String?
    @Published var answerNote: String?
    /// The card holds what went wrong (an error, a lost connection), not an
    /// answer: it says so and offers no Insert.
    @Published var answerIsProblem = false
    /// Tries the brain again by itself after the connection drops.
    let reconnectPolicy = ReconnectPolicy()
    /// The try in progress after a drop; 0 when connected or not recovering.
    private(set) var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    let loginItem: LaunchAtLogin
    @Published private(set) var launchAtLoginEnabled: Bool = false
    @Published private(set) var launchAtLoginNote: String? = nil

    func refreshLaunchAtLogin() {
        let nextOn = loginItem.isOn
        let nextNote = loginItem.note
        if launchAtLoginEnabled != nextOn { launchAtLoginEnabled = nextOn }
        if launchAtLoginNote != nextNote { launchAtLoginNote = nextNote }
    }

    @discardableResult
    func setLaunchAtLogin(_ on: Bool) -> Bool {
        let ok = loginItem.set(on)
        refreshLaunchAtLogin()
        return ok
    }
    let microphones: AudioInputListing
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published private(set) var talkKeyHeld = false
    private var brushSound: AnyCancellable?
    @Published var listening = false
    @Published var live = false
    @Published var liveDetail: String?
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// The beat the first minute stopped at (`FirstMinute.Beat`), so it goes on there: macOS closes the app for Screen Recording.
    var firstMinuteBeat: String? {
        get { defaults.string(forKey: "onboardingStep") }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }
    /// The first minute is on their screen. Where it stopped the last time says nothing about that.
    var isShownRound = false
    /// It has yet to ask them whether AIs may see their screen.
    var willAskToSee = false
    /// They have no AI yet and went to get their first one. xdive says when one is here.
    var waitsForFirstAI: Bool {
        get { defaults.bool(forKey: "waitsForFirstAI") }
        set { defaults.set(newValue, forKey: "waitsForFirstAI") }
    }
    /// The first minute, until the person agreed to what is sent: only the service runs (`serveOnly`).
    private(set) var servesOnly = false { didSet { if !servesOnly { answersAlone = false } } }
    /// It is there: it answered, and its line to this app holds.
    @Published private(set) var answersAlone = false
    /// An AI can come: the service is there. That says nothing about what may be seen or sent, which takes a session.
    var letsAIsIn: Bool { status == .connected || status == .off && (servesOnly ? answersAlone : brainIsRunning()) }

    let defaults: UserDefaults
    let overlay: OverlayController
    @Published var hasCustomFloatingPillOffset = false
    let brain = BrainProcess()
    /// Keychain read for the brain we start; `--self-test` reads nothing.
    /// Keys the Keychain lacks come from the person's key helper when one is set (KeyHelper).
    lazy var brainKeys: ([String]) -> [String: String] = { [defaults] accounts in
        KeyHelper.keys(for: accounts, keychain: KeychainStore.keys(for: accounts), helper: KeyHelper.load(from: defaults))
    }
    /// The account names saved in the Keychain (no values); `--self-test` lists none.
    var savedKeyAccounts: () -> [String] = { KeychainStore.accounts() }
    /// Deletes a removed server's key from the Keychain; replaced in tests and `--self-test`.
    var deleteSavedKey: (String) -> Void = { _ = KeychainStore.delete(account: $0) }
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// This app's own grants, read without prompting; replaced in tests.
    var readPermissions: () -> InputReadiness.Permissions = { PermissionsModel.current }
    /// The missing permission the card shows, and its next check.
    private var permissionShown: InputReadiness.Problem?
    private var permissionWatch: DispatchWorkItem?
    /// Runs the next permission check in a second; replaced in tests so it runs on demand.
    var schedulePermissionCheck: (DispatchWorkItem) -> Void = { work in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
    /// Writes what the app found for `xdive-client doctor`; replaced in tests so no file is written.
    var recordReadiness: (InputReadiness.Status) -> Void = { status in
        DispatchQueue.global(qos: .utility).async {
            InputReadiness.write(status)
        }
    }
    /// `--self-test` sessions: no screen capture (plain gray frames instead), no input tap, no Drop flight and no voice, so they
    /// ask for no permission, record nothing, draw nothing on screen and stay silent.
    @Published var quietSessions = false
    var pendingText: [PendingText] = []
    var session: ClientSession?
    let mic: any MicrophoneStreaming
    var audioSeq: UInt32 = 0
    /// The push-to-talk utterance kept until a brain has it (replayUtterance).
    let recovery = RecoveryAudio()
    /// Monotonic clock for the microphone arrival watchdog; replaced in tests.
    var audioClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Runs repeated audio arrival checks while capture is active; returns a
    /// cancel function. Replaced in tests so no timer runs.
    var startAudioWatch: (@escaping () -> Void) -> () -> Void = { tick in
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in tick() }
        return { timer.invalidate() }
    }
    private var audioWatch = MicrophoneAudioWatch()
    private let audioWatchLock = NSLock()
    private var stopAudioWatch: (() -> Void)?
    private var audioGeneration = 0
    @Published private var audioWarningShowing = false
    static let noAudioWarning = "No microphone audio"
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    @MainActor init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs(),
         mic: any MicrophoneStreaming = MicStreamer()) {
        self.defaults = store
        self.memory = memory
        speech = SpeechModels()
        self.reachesService = store === AppState.store
        if !reachesService { controlSocketSend = { _, _, _ in throw URLError(.cannotConnectToHost) } }
        self.overlay = OverlayController(model: BuddyModel(defaults: store))
        self.loginItem = loginItem
        self.launchAtLoginEnabled = loginItem.isOn
        self.launchAtLoginNote = loginItem.note
        self.microphones = microphones
        self.mic = mic
        if reachesService, let shared = mic as? MicStreamer {  // the running app, always made on the main thread
            MainActor.assumeIsolated { LosslessVoiceDictationController.lentInput = shared.dictationInput }
        }
        let d = store
        // Migrate untouched legacy ⌃Space defaults smoothly to ⌃⌥ on launch
        // (leaving custom user shortcuts alone). Sample and self-test settings
        // keep their isolated store.
        var talkMoved = false
        if d === UserDefaults.standard {
            let loaded = CompanionSettings.load(from: d, symbolicHotKeys: AppState.symbolicHotKeys,
                                                keyboardSources: AppState.keyboardSources)
            companion = loaded.settings
            talkMoved = loaded.moved
        } else {
            companion = CompanionSettings.load(from: d)
        }
        mode = InputMode(rawValue: d.string(forKey: "mode") ?? "") ?? .background
        brainURL = d.string(forKey: "brainURL") ?? Xdive.defaultBrainURL
        if let savedWidth = d.object(forKey: Self.popoverCustomWidthKey) as? NSNumber, savedWidth.doubleValue > 0 {
            popoverCustomWidth = PopoverView.clampedWidth(CGFloat(savedWidth.doubleValue))
        }
        if let savedHeight = d.object(forKey: Self.popoverCustomHeightKey) as? NSNumber, savedHeight.doubleValue > 0 {
            popoverCustomHeight = PopoverView.clampedHeight(CGFloat(savedHeight.doubleValue))
        }
        driveConsent = d.bool(forKey: "driveConsent")
        confirmRisky = d.object(forKey: "confirmRisky") as? Bool ?? true
        d.removeObject(forKey: "countdown")  // 1 to 10, from when it meant something else
        let storedCountdown = d.object(forKey: "questionSeconds") as? Int ?? 20
        countdown = min(Self.countdownRange.upperBound, max(Self.countdownRange.lowerBound, storedCountdown))
        appearanceMode = AppAppearanceMode(rawValue: d.string(forKey: "appearanceMode") ?? "") ?? .system
        let storedLook = d.string(forKey: "screenLookID") ?? ScreenLookCatalog.defaultLookID
        screenLookID = Theme.preset(id: storedLook)?.id ?? ScreenLookCatalog.defaultLookID
        showFloatingVoiceOrb = d.object(forKey: "showFloatingVoiceOrb") as? Bool ?? false
        listeningOff = d.bool(forKey: "listeningOff")
        showsWhoJoins = d.object(forKey: "showsWhoJoins") as? Bool ?? true
        followCursor = d.object(forKey: "followCursor") as? Bool ?? false
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        showsScreensInCaptures = d.bool(forKey: Self.showsScreensInCapturesKey)
        syncWindowPolicy = (d === UserDefaults.standard)
        if syncWindowPolicy { WindowPolicyStore.shared.takeOver("seeXdive", from: d, for: Self.ownBundleID) }
        letModelSeeXdive = syncWindowPolicy
            ? WindowPolicyStore.shared.maySee(target: WindowPolicyTarget(bundleID: Self.ownBundleID, app: "xDive"), actorScope: "owner_ai")
            : d.object(forKey: "seeXdive") as? Bool ?? d.bool(forKey: "seeOwnWindows")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        // Default pointer is always crisp standard cursor (never auto-show cartoon stretchy noodle arm).
        pointerStyle = .standard
        d.set(PointerStyle.standard.rawValue, forKey: PointerStyle.userDefaultsKey)
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApp = d.string(forKey: "privateApp") ?? ""
        consent = Disclosure.Consent()
        letScreenBeSeen = d === AppState.store ? ScreenConsent.set : { _ in }
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceGateEnabled = d.object(forKey: "voiceGateEnabled") as? Bool ?? true
        activeProfileName = d.string(forKey: "activeProfileName") ?? ""
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        voiceMuted = d.object(forKey: "audio.voiceMuted") as? Bool ?? false
        let savedVoiceVol = d.object(forKey: "audio.voiceVolume") as? Double ?? 1.0
        voiceVolume = max(0.0, min(1.0, savedVoiceVol))
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = HistoryStore.load()
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"))
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        letScreenBeSeen(consent.accepted != nil)
        if d === AppState.store {
            Task { @MainActor [weak self] in
                self?.wireMultimodalBridges()
            }
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.model.visible = showFloatingVoiceOrb
        overlay.model.followPointer = followCursor
        overlay.setPointerStyle(pointerStyle)
        let initialPreset = Theme.selectLook(screenLookID, notify: false)
        overlay.screenLayer.setTheme(Theme.webThemePayload(for: initialPreset.id, isDark: effectiveIsDark))
        overlay.screenLayer.setVisibleToModel(drawingsVisible)
        overlay.screenLayer.isPaused = !drawingOn
        if reachesService {
            brushSound = SoundFeedbackEngine.shared.followBrush(
                held: overlay.hand.$isHeld, listening: $listening, live: $live, inRoom: $isHeardInRoom, schedules: chimesAndSchedules
            ) {
                [weak layer = overlay.screenLayer] share in layer?.setLoudness(share)
            }
            AvatarStyleStore.shared.keepCharacter = { [weak self] actor, character in
                Task { @MainActor [weak self] in self?.setCharacter(of: actor, to: character) }
            }
        }
        ActorAudioPreferencesStore.shared.onActorAudioChanged = { [weak self] actor, levels in
            Task { @MainActor [weak self] in
                self?.applyActorAudioLevels(levels, for: actor)
            }
        }
        overlay.screenLayer.onBridgeEvent = { [weak self] type, payload in
            guard let self else { return }
            if type == "item:put" { itemsDrawn += 1 }
            if type == "decision:respond" {
                guard let card = payload["item_id"] as? String, let choice = payload["choice_id"] as? String else { return }
                let modality = payload["modality"] as? String ?? "click"
                Task { @MainActor [weak self] in
                    await self?.respondToDecision(id: card, choice: choice, modality: modality, onCard: true)
                    await self?.refreshPendingDecisions()
                }
            } else if type == "worker:focus",
                      let actorID = payload["actor_id"] as? String,
                      !actorID.isEmpty {
                let matched = self.actors.first(where: {
                    $0.id.caseInsensitiveCompare(actorID) == .orderedSame
                        || $0.name.caseInsensitiveCompare(actorID) == .orderedSame
                })
                self.onOpenSurfaceViewer?(matched.map { [$0] } ?? self.actors)
            } else if type == "pointer:style",
                      let rawStyle = payload["style"] as? String,
                      let parsed = PointerStyle(rawValue: rawStyle) {
                Task { @MainActor [weak self] in
                    guard let self, self.pointerStyle != parsed else { return }
                    self.pointerStyle = parsed
                }
            } else if type == "sticker:placed" || type == "item:put",
                      let item = payload["item"] as? [String: Any],
                      let kind = (item["kind"] as? String)?.lowercased(),
                      kind == "sticker" || kind == "gif" || kind == "meme",
                      !self.pickedStickers.contains(item["id"] as? String ?? "") {
                self.triggerSoundCue(.stickerPlaced)
            }
        }
        hasCustomFloatingPillOffset = overlay.model.hasCustomFloatingPillOffset
        overlay.model.onFloatingPillOffsetChanged = { [weak self] _ in
            guard let self else { return }
            self.hasCustomFloatingPillOffset = self.overlay.model.hasCustomFloatingPillOffset
        }
        overlay.model.restingState = { [weak self] in
            guard let self else { return .idle }
            return (self.listening || self.live) && !self.audioWarningShowing ? .listening : .idle
        }
        overlay.model.onResume = { [weak self] in
            self?.resumeTalkingFromPill()
        }
        overlay.model.onTalk = { [weak self] in
            guard let self, !isReplayedInput() else { return }
            turnMicrophoneOn()
            if overlay.model.isPenOut, !talkedBeforeThePen { talksWithThePen = live || wantsLive }
        }
        overlay.model.onHangUp = { [weak self] in
            guard let self else { return }
            if isHeardInRoom {
                MainActor.assumeIsolated { self.surfaceShare.stopTalking() }
                guard MainActor.assumeIsolated({ self.whoHearsHere?.isOpen == true }) else { return }  // it said nothing about anybody else
            }
            if question.isRecorded { return cancelListening() }
            live ? setLive(false) : stopDeskVoice()
        }
        whoHearsWatch.append(overlay.model.$isPenOut.removeDuplicates().sink { [weak self] isOut in
            guard let self else { return }
            if isOut { talkedBeforeThePen = live && !isClosed } else { putThePenAway() }
        })
        whoHearsWatch.append(Publishers.Merge(objectWillChange.map { _ in }, overlay.model.$isPenOut.removeDuplicates().map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.showWhoHears() } })
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            let keyTime = event.cgEvent?.timestamp
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.overlay.model.isPenOut, !self.overlay.screenLayer.escapeLeaves(keyTime), !self.overlay.marks.shown.isEmpty else { return }
                    self.overlay.marks.clearAll(butCovers: true)
                }
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated {
                    guard let self, !self.overlay.model.isPenOut, !self.overlay.screenLayer.escapeLeaves(event.cgEvent?.timestamp), !self.overlay.marks.shown.isEmpty else { return }
                    self.overlay.marks.clearAll(butCovers: true)
                }
            }
            return event
        }
        MainActor.assumeIsolated {
            overlay.cursors.ask = { [weak self] id in await self?.exactWork(of: id) ?? [] }
            speech.$soon.assign(to: &$hearsSoon)
            overlay.things.yours = { [weak self] in self.map { ($0.activeProfileName, $0.yourID) } }
            overlay.hand.onAsk = { [weak self] in self?.hearQuestion() }
            overlay.onAskAloud = { [weak self] actor, words in await self?.steerActor(actor, text: words, isSpoken: true) ?? false }
            overlay.hand.keep = { [weak self] in
                self?.saveDroppedPhoto($0, mimeType: $0.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg")
            }
            overlay.whoIsAsked = { [weak self] in self?.whoIsAsked($0) }
        }
        if reachesService { installTalkBar() }
        overlay.actorActions = FloatingActorActionHandlers(
            onLoadHarnesses: { [weak self] actor in
                guard let self else { return [] }
                return await self.fetchInstalledHarnesses(for: actor)
            },
            onOpenIn: { [weak self] actor, harness in
                self?.openActor(actor, in: harness)
            },
            onSendMessage: { [weak self] actor, text in
                guard let self else { return false }
                return await self.steerActor(actor, text: text)
            },
            onInvite: { [weak self] _ in
                self?.copyInviteAndAttachToCall()
            },
            onLeave: { [weak self] actor in
                self?.leaveCall(for: actor)
            },
            onRename: { [weak self] actor in
                self?.promptRenameActor(actor)
            }
        )
    }

    func resetFloatingPillPosition() {
        overlay.model.resetFloatingPillPosition()
        hasCustomFloatingPillOffset = false
    }

    /// Resolved loopback HTTP origin of the local `xdive-service` (`http://127.0.0.1:8765`).
    var serviceHTTPOrigin: String {
        if let u = URL(string: brainURL), let host = u.host, let port = u.port {
            return "http://\(host):\(port)"
        }
        return "http://127.0.0.1:8765"
    }

    /// Resumes talking when the user clicks the waveform Talk icon on the Paused floating pill.
    func resumeTalkingFromPill() {
        if session?.micPaused == true {
            session?.setMicPaused(false)
        }
        if !live && !listening {
            if handsFree && status == .connected {
                startListening()
            } else {
                setLive(true)
            }
        } else {
            overlay.model.set(state: .listening)
        }
    }

    /// macOS's own shortcut table and enabled keyboards (read-only preferences).
    static var symbolicHotKeys: [String: Any]? {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
    }
    static var keyboardSources: Int {
        SystemShortcuts.keyboardSources(
            UserDefaults(suiteName: "com.apple.HIToolbox")?.array(forKey: "AppleEnabledInputSources") as? [[String: Any]])
    }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?
    /// What the connected brain sends with the models picked now, and to whom (`session.created.goes_to`).
    @Published var brainGoesTo: Disclosure.GoesTo = [:]

    /// Only the service can say whether the voice stays here.
    var voiceStaysLocal: Bool { brainReportsVoiceLocal == true }

    // MARK: - What leaves the Mac

    var recipients: [String] { Set(brainGoesTo.values).sorted() }

    /// What an AI can see and what xdive itself sends: in the question, in the first minute and in Settings > "What AIs see and know".
    var disclosureText: String { disclosureText(capture: captureMode, app: sharedApp) }

    /// What they agree to if this is shared: the question also says it for a choice nobody has said yes to yet.
    func disclosureText(capture: CaptureMode, app: String?) -> String { Disclosure.text(capture: capture, targetApp: app, goesTo: brainGoesTo) }

    /// The app Private mode shares, nil when none is picked.
    var sharedApp: String? { privateApp.isEmpty ? nil : privateApp }

    var menuBarActivity: MenuBarActivity {
        let effectiveLabel: BuddyState = status == .connected && !(listeningOff && label == .listening) ? label : .idle
        return MenuBarActivity(label: effectiveLabel, microphoneOpen: (listening || live || isHeardInRoom) && !isClosed)
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed, session != nil else { return }
        connect()
    }

    /// Something needs a yes the person hasn't given, or has taken back.
    func askForDisclosure() {
        needsDisclosure = true
        showDisclosure()
    }

    /// Settings > "What AIs see and know": whether AIs can see this screen at all. Only the person ever turns it on. Off: whoever looks stops at
    /// once, and whatever needs the screen next asks again.
    func letAIsSee(_ yes: Bool) {
        guard !isReplayedInput(), yes != (consent.accepted != nil) else { return }
        (needsDisclosure, wantsLive) = (yes, false)
        if yes { return acceptDisclosure() }
        consent = Disclosure.Consent()  // first, so nothing that is starting right now gets a picture
        stop()
        if live { endLive(notify: true) } else { cancelListening() }
        connect()  // ends the session. Without a yes only the service runs on
        Task { await surfaceShare.stopShowingThisScreen() }
    }

    /// An AI was told that it may not look yet. They're asked right then, and after the yes it goes on by itself: the service tells it. The
    /// first minute asks when it's time for that. Whoever said "Later" isn't asked again before they write to an AI the next time, and no AI
    /// waits for that: it hears "Later" at once.
    func aiWantsToLook(_ id: String) {
        guard !disclosureAccepted, !(isShownRound && willAskToSee) else { return }
        guard !isShownRound, written.times != writtenAtLater else { return sayLater() }
        wantsToLook = id
        askForTheYes(isWanted: true)
    }

    /// Whoever waits for the yes answers without it.
    func sayLater() { Task { await askService(["op": "look_later"]) } }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        wantsToLook = nil
        let liveWanted = wantsLive
        consent.accept(recipients)
        putOff = []
        needsDisclosure = false
        wantsLive = false
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if wanted || !pendingText.isEmpty {
            connect()
        }
    }

    /// An AI asks whether it may do something that has nothing to do with their screen, and they haven't agreed to what is sent yet. There is no
    /// session, so its question comes and their answer goes another way. It is the same question.
    @MainActor private func asksEarly(_ said: [String: Any], isGone: Bool) {
        guard let id = said["confirm_id"] as? String else { return }
        if isGone { return overlay.model.withdrawQuestion(id) }
        guard let words = said["summary"] as? String, let seconds = said["countdown_s"] as? Double else { return }
        overlay.model.requestConfirm(id: id, summary: words, countdown: seconds, who: said["who"] as? String, patience: seconds) { [weak self] yes in
            let approved: Any = yes.map { $0 as Any } ?? NSNull()
            Task { _ = await self?.askService(["op": "confirm_reply", "confirm_id": id, "approved": approved]) }
        }
    }

    /// "Later": what waited for the yes is given up, no session stays, and nobody is asked again before they want something that
    /// needs it. Later to Live alone leaves everything they agreed to as it is.
    func putOffDisclosure() {
        (wantsToLook, writtenAtLater) = (nil, written.times)
        sayLater()
        needsDisclosure = false
        wantsLive = false
        if !disclosureAccepted || session == nil { failPending(CompanionNotice.nothingSent.full) }
        if !disclosureAccepted {
            putOff.formUnion(consent.unaccepted(recipients))
            connectionAttempt = UUID()  // whatever is on its way opens nothing any more
            reconnectWork?.cancel()
            reconnectWork = nil
            if live { endLive(notify: false) }
            if listening { cancelListening() }
            session?.close()
            session = nil
            status = .off
            serveUntilTheYes()
        }
        overlay.model.showError(CompanionNotice.nothingSent.short)
    }

    /// Somebody waits for something that needs the yes.
    private var isWanted: Bool { live || wantsLive || !pendingText.isEmpty }

    /// Who gets what from now on, as the service says it after a change in Settings.
    func hear(goesTo: Disclosure.GoesTo) {
        let wasHeld = !disclosureAccepted
        brainGoesTo = goesTo
        if session != nil { brainReportsVoiceLocal = goesTo["voice"] == nil }
        if session != nil, !disclosureAccepted {
            holdForTheYes()
        } else if wasHeld, disclosureAccepted {
            brainSettingsChanged()  // after a "Later" they picked somebody they had agreed to
        }
    }

    /// Re-open with the service's new selection. No speech from the old
    /// conversation is replayed to the next recipient.
    func liveVoiceChanged(goesTo: Disclosure.GoesTo) {
        let wasLive = live || liveWaits
        if live { endLive(notify: true, keepsLastWords: false) }
        hear(goesTo: goesTo)
        guard disclosureAccepted, session != nil else { return }
        if listening { cancelTurnDictation() }
        recovery.finish()
        connect()
        guard wasLive else { return }
        // An AI picked who hears them, and that isn't on this Mac: it waits for Keep or Undo. Nothing else keeps it closed.
        let isAsked = goesTo["voice"] != nil && MainActor.assumeIsolated { voiceStack.snapshot?.changed_by_other?.parts.contains("live") == true }
        if isAsked { liveWaitsSince = audioClock() } else { setLive(true) }
    }

    /// Live was on when an AI picked somebody else for it. It goes on with their answer, but never long after.
    private var liveWaitsSince: TimeInterval?
    private var liveWaits: Bool { liveWaitsSince.map { audioClock() - $0 < 120 } ?? false }

    /// Somebody would get something whom the person hasn't agreed to: it ends here, and they are asked.
    private func holdForTheYes() {
        let isWanted = self.isWanted || listening || recovery.open
        connectionAttempt = UUID()
        reconnectWork?.cancel()
        reconnectWork = nil
        let old = session
        session = nil
        status = .off
        // Even a released key can have a complete utterance waiting for a reconnect.
        // Don't use cancelListening here. A held shortcut can leave it listening.
        if live { endLive(notify: false, keepsLastWords: false) }
        if listening { closeMicrophone() }
        question = Question(number: question.number + 1)
        MainActor.assumeIsolated { overlay.hand.drop() }
        voiceCaptureMode = .idle
        dictationAutoSendRequested = false
        dictationDraftText = ""
        dictationFinalEvent = nil
        liveVoicePartialText = ""
        recovery.finish()
        overlay.model.set(state: .idle)
        old?.close()
        askForTheYes(isWanted: isWanted)
    }

    /// Nothing is sent before the yes. A new company is asked about at once, and whoever said "Later" when they want something.
    private func askForTheYes(isWanted: Bool) {
        let isPutOff = consent.accepted == nil || putOff.isSuperset(of: consent.unaccepted(recipients))
        guard isWanted || !isPutOff else { return serveUntilTheYes() }
        askForDisclosure()
    }

    /// Until then the service runs alone. One that has keys already ends, and one without any starts.
    private func serveUntilTheYes() { serveOnly() }

    /// Shown with the question when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(recipients))
    }

    /// What the session gets.
    var effectiveMode: InputMode { BrainLaunch.effectiveMode(requested: mode, driveConsent: driveConsent) }

    /// Keychain accounts handed to the service the app starts, as environment variables of that process only: the keys of everybody
    /// whose models can think for xdive, so that a pick counts from the next answer on, those of the person's own servers, and those of
    /// added harnesses.
    var keyAccountsForBrain: [String] {
        BrainLaunch.keyAccounts + savedKeyAccounts().filter { $0.hasPrefix(BrainLaunch.serverKeys) }
            + harnessKeyAccounts.filter { !BrainLaunch.keyAccounts.contains($0) }
    }

    /// A key was saved: the service starts again with it.
    func keySaved() {
        AppState.keyPresence.clear()
        brainSettingsChanged()
    }

    /// Names of the saved keys that harnesses the person added need; the service hands each harness only its own.
    var harnessKeyAccounts: [String] { defaults.stringArray(forKey: "harnessKeyAccounts") ?? [] }

    func useKeyForHarness(_ account: String) {
        guard !harnessKeyAccounts.contains(account) else { return }
        defaults.set(harnessKeyAccounts + [account], forKey: "harnessKeyAccounts")
        brainSettingsChanged()
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        BrainLaunch.externalBrainNote(brainURL: brainURL, hasKeys: BrainLaunch.keyAccounts.contains(where: keyIsSaved))
    }

    /// Checks this app's own permissions for a request, records what it found
    /// for `xdive-client doctor`, and returns the problem that stops the request.
    /// `--self-test` sessions use gray frames and ask for nothing, so nothing stops them.
    func checkReadiness(for input: InputReadiness.Input) -> InputReadiness.Problem? {
        let permissions = currentPermissions()
        recordStatus(permissions)
        guard !quietSessions else { return nil }
        return InputReadiness.blocking(permissions, for: input)
    }

    /// True when a missing permission stops this request; the card then names it
    /// and keeps up with macOS until the permission is on.
    func stoppedByPermission(_ input: InputReadiness.Input) -> Bool {
        let problem = checkReadiness(for: input)
        showPermission(problem, for: input)
        return problem != nil
    }

    /// To xDive's own AI only when the voice goes to the cloud and nobody is chosen.
    private var howTheyTalk: InputReadiness.Input { voiceStaysLocal || whoHears != .everybody ? .heard : .spoken }

    /// Shows `problem` in the card and starts checking it. Nil takes down a
    /// permission card that no longer holds, and nothing else.
    private func showPermission(_ problem: InputReadiness.Problem?, for input: InputReadiness.Input) {
        permissionWatch?.cancel()
        if let problem {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            permissionShown = problem
            watchPermission(for: input)
        } else {
            if permissionCardIsUp {
                answer = nil
                answerIsProblem = false
            }
            permissionShown = nil
            if permissionLine != nil, peerDispatchError == permissionLine { peerDispatchError = nil }
            permissionLine = nil
        }
    }

    /// False once the card is dismissed, or replaced by an answer or another problem.
    private var permissionCardIsUp: Bool {
        permissionShown != nil && answerIsProblem && answer == permissionShown?.full
    }

    private func watchPermission(for input: InputReadiness.Input) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.permissionCardIsUp else { return }
            let permissions = self.currentPermissions()
            let next = InputReadiness.blocking(permissions, for: input)
            guard next != self.permissionShown else { return self.watchPermission(for: input) }
            self.recordStatus(permissions)
            self.showPermission(next, for: input)
        }
        permissionWatch = work
        schedulePermissionCheck(work)
    }

    /// The grants macOS reports, plus whether this session's capture just
    /// delivered a real frame: the Screen Recording preflight can say no
    /// while capture works, and a frame is the better evidence.
    func currentPermissions(now: Date = Date()) -> InputReadiness.Permissions {
        var p = readPermissions()
        p.screenFramesSeen = InputReadiness.framesSeen(lastFrame: session?.lastScreenFrameAt, now: now)
        return p
    }

    /// Writes the status file `xdive-client doctor` reads (no keys, no text).
    func recordStatus(_ permissions: InputReadiness.Permissions? = nil) {
        recordReadiness(InputReadiness.Status(checkedAt: Date(), appPath: Bundle.main.bundlePath,
                                              permissions: permissions ?? currentPermissions(), talkShortcutProblem: shortcutNote))
    }

    var current: TaskRecord? { tasks.first { $0.state == "active" } }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" }.prefix(3)) }

    // MARK: - Session

    private var connectionAttempt = UUID()

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        if needsDisclosure, !disclosureAccepted {  // they were asked already, about somebody by name
            if isWanted { showDisclosure() }  // and want something again
            return
        }
        reconnectWork?.cancel()  // a connect now replaces a scheduled retry
        reconnectWork = nil
        let attempt = UUID()
        connectionAttempt = attempt
        session?.close()
        session = nil
        brainReportsVoiceLocal = nil  // the next brain says for itself
        brainGoesTo = [:]
        // Nothing is captured or sent before the user accepted the disclosure.
        guard disclosureAccepted else {
            status = .off
            return askForTheYes(isWanted: isWanted)
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = "Enter a valid ws:// or wss:// address in \(BrainLaunch.advanced)."
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        servesOnly = false  // from now on the service has its keys
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : "Starting xdive"
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            switch outcome {
            case .started:
                self.brainNote = self.brain.movedNote  // nil unless another program held the port
                self.openSession(at: url)
            case .alreadyRunning where !self.brain.running:
                // Something this app did not start holds the brain's port: it
                // could be another user's process or a sandboxed app, so it
                // gets no session. A brain the user runs
                // on purpose works with "Start xdive's service by itself" off.
                let why = BrainLaunch.foreignListenerNote(program: self.brain.otherProgram)
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
            case .alreadyRunning:
                self.brainNote = nil
                self.openSession(at: url)
            case .failed(let why):
                self.brainNote = why
                self.status = .unreachable(why)
                self.failPending(why)
                self.endLiveWithoutSession()
                if self.reconnectAttempt > 0 { self.recover(after: why) }  // a retry that failed: the next one
            }
        }
    }

    /// Starts the brain we own (or finds one running), then calls `done` on
    /// the main queue; replaced in tests so no real brain starts.
    lazy var ensureBrain: (String, @escaping (BrainProcess.Outcome) -> Void) -> Void = { [unowned self] url, done in
        guard self.reachesService else {
            DispatchQueue.main.async { done(.failed("Only the app starts the service.")) }
            return
        }
        let accounts = self.brainAccounts
        let read = self.brainKeys
        self.brain.ensure(brainURL: url, keys: { read(accounts) }, done: done)
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError("No brain to talk to: Live is off")
        sayLiveStopped(Self.noService)
    }

    /// A key changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        if session != nil, !disclosureAccepted { return holdForTheYes() }
        // The first connect after the consent starts it with what is chosen by then. Whoever said "Later" to one company and picks
        // another they agreed to is connected at once.
        guard disclosureAccepted, !servesOnly || !putOff.isEmpty else { return }
        switch BrainLaunch.settingsChange(brainRunning: brainIsRunning(), sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()
        case .restart:
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async { self.connect() }
            }
        }
    }

    /// Is the brain this app started running; replaced in tests.
    lazy var brainIsRunning: () -> Bool = { [unowned self] in self.brain.running }

    func failPending(_ why: String) {
        pendingText.removeAll()
    }

    func openSession(at url: URL) {
        session?.close()
        session = nil
        var cfg = SessionConfig()
        if let own = brain.ownerConnection(for: url) {
            // Only the brain this app started, at the address it bound.
            cfg.brainURL = own.url
            cfg.ownerToken = own.token
        } else if autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil {
            // Auto-start on and a local address, but no brain of ours to prove
            // itself (it exited, or never started): never fall back to a
            // session without the proof.
            let why = BrainLaunch.ownBrainMissingNote
            brainNote = why
            status = .unreachable(why)
            failPending(why)
            endLiveWithoutSession()
            if reconnectAttempt > 0 { recover(after: why) }
            return
        } else {
            cfg.brainURL = url
        }
        cfg.mode = effectiveMode
        cfg.driveConsent = driveConsent
        cfg.captureMode = captureMode
        cfg.targetApp = captureMode == .app ? sharedApp : nil  // Private mode: input and capture stay in that app
        cfg.confirmations = confirmRisky
        cfg.settleMs = settleMs
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeXdive
        overlay.setVisibleToCapture(letModelSeeXdive)
        cfg.drawingsVisible = drawingsVisible
        overlay.screenLayer.setVisibleToModel(drawingsVisible)
        cfg.speakLive = voiceOn
        cfg.endOnSilenceMs = talkMode.end_on_silence_ms
        cfg.addressedOnly = talkMode.addressed_only == true
        cfg.vqeBackend = mic.vqeBackend
        if quietSessions { cfg = Self.withoutCapture(cfg) }
        let s = ClientSession(config: cfg, overlay: overlay)
        s.liveOutputAllowed = { [weak self] in self?.liveVoice == true }
        wire(s)
        status = .connecting
        session = s
        s.start()
        installEnvelopeTap(on: s)
    }

    /// Taps raw `/v1/session` envelopes without modifying `XdiveClient` so `AppState` can read
    /// service `event_id` on `live.transcript` and handle `dictation.preview` / `dictation.final`.
    private func installEnvelopeTap(on s: ClientSession) {
        let existing = s.connection.onEvent
        s.connection.onEvent = { [weak self, weak s] env in
            guard let self, let s, self.session === s else {
                existing?(env)
                return
            }
            if self.handleRawSessionEnvelope(env) {
                return
            }
            existing?(env)
            self.pendingLiveTranscriptEventID = nil
        }
    }

    /// Processes modality-specific session envelopes (`dictation.preview`, `dictation.final`) and
    /// captures `event_id` from `live.transcript`. Returns `true` when fully consumed here.
    @discardableResult
    func handleRawSessionEnvelope(_ env: Envelope) -> Bool {
        switch env.type {
        case EventType.liveTranscript:
            if case .object(let obj) = env.data,
               let eid = obj["event_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !eid.isEmpty {
                pendingLiveTranscriptEventID = eid
            } else {
                pendingLiveTranscriptEventID = nil
            }
            return false

        case "audio.mode.updated":
            guard live else { return true }
            let mode: VoiceCaptureMode = env.data["mode"]?.string == "live_duplex" ? .liveDuplex : .turnTalk
            getsReadyToHear = env.data["ready"]?.bool == false
            if voiceCaptureMode != mode {
                handsFreeEndpointTracker.reset()
                voiceCaptureMode = mode
            }
            return true

        // "I have what you said." They may still go on, so nothing else changes.
        case "input.audio.heard":
            somethingWasSaid = true
            triggerSoundCue(.voiceSent)
            return true

        case "dictation.preview":
            if case .object(let obj) = env.data {
                let text = (obj["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    dictationDraftText = text
                    heardVoiceActive = true
                    liveVoicePartialText = ""
                }
            }
            return true

        case "dictation.final":
            if case .object(let obj) = env.data {
                let text = (obj["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty, let why = obj["why"]?.string {
                    voiceProblem = why
                    session?.events.error(ErrorEvent(code: "audio", message: why))
                }
                if question.waits {
                    heardQuestion(text)
                    return true
                }
                // It says itself whether it is to be sent: the next one may be on its way already, or being said.
                let shouldAutoSend = obj["auto_send"]?.bool ?? dictationAutoSendRequested
                if shouldAutoSend { dictationAutoSendRequested = false }
                if voiceCaptureMode == .turnDictate, !listening {
                    voiceCaptureMode = .idle
                }
                waitsForWords = false
                dictated(text, autoSend: shouldAutoSend)
            }
            return true

        default:
            return false
        }
    }

    private func dictated(_ text: String, autoSend: Bool) {
        guard !text.isEmpty else { return }
        dictationDraftText = text
        dictationFinalEvent = DictationFinalEvent(id: UUID(), text: text, autoSend: autoSend)
    }

    /// Sends a typed or custom envelope directly over the live `ClientSession` WebSocket.
    func sendSessionEnvelope(_ type: String, data: JSONValue) {
        guard let session else { return }
        session.connection.send(Envelope(type: type, session: session.sessionID, ts: session.clock.now(), data: data))
    }

    /// What the app does with a session's events. Separate from opening it,
    /// so tests can drive a session that never connects anywhere.
    func wire(_ s: ClientSession) {
        userSettingsRevision = nil
        lastUserSettingsReport = nil
        s.events.userSettingsUpdated = { [weak self, weak s] data in
            guard let self, let s, self.session === s else { return }
            self.applyUserSettings(data)
        }
        s.onMicState = { [weak self, weak s] paused in
            guard let self, let s, self.session === s, paused != self.listeningOff else { return }
            self.listeningOff = paused
            if paused, self.requestedDraft != nil { self.cancelTurnDictation() }
            self.handsFreeEndpointTracker.reset()
            if paused {
                self.overlay.model.setMicLevel(0)
                self.overlay.model.setMicBands([])
            }
            self.startIfAlwaysListening()
        }
        s.onResumePhraseMatched = { [weak self, weak s] phrase in
            guard let self, let s, self.session === s else { return }
            Task { _ = await self.fireTrigger(modality: "voice_phrase", key: phrase, action: nil) }
        }
        s.beQuiet = { [weak self] in self?.stopSpeakingNow() }
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.brainSession = created.session
            self.liveAdapter = created.live_adapter
            self.brainReportsVoiceLocal = created.voice_local
            self.brainGoesTo = created.goes_to ?? [:]
            // The brain sends something to somebody the user has not accepted
            // (settings from another Mac, or changed outside the app): close
            // before anything is sent, and ask with the name of who gets it.
            // Queued requests wait for the answer.
            guard self.disclosureAccepted else { return self.holdForTheYes() }
            self.status = .connected
            MainActor.assumeIsolated { self.saysWhoHearsThem() }  // before any word or sound
            self.syncVoiceVolume()
            self.syncVoiceSettings(speakReplies: self.defaults.object(forKey: "voiceOn") as? Bool)
            self.watchLinks.removeAll()  // task ids restart with each brain session
            self.voices = created.speaks == true ? created.voices ?? [] : []
            self.sendAgentVoices()
            if self.listeningOff { s.setMicPaused(true) }
            let waited = self.recovery.open && !self.recovery.isDictation
            self.startIfAlwaysListening()
            let queued = self.pendingText
            self.pendingText.removeAll()
            queued.forEach { self.session?.sendText($0.text) }
            if self.peerDispatchError == Self.noService { self.peerDispatchError = nil }
            // Before the words that waited, so they reach whoever they were meant for.
            if self.live {
                self.sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("live")]))
            } else if waited {
                self.sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("live"), "pressed_to_talk": .bool(!self.handsFree)]))
            }
            self.replayUtterance(to: s)
            if self.live { self.recovery.finish() }  // from here on every sound goes straight there
            if self.reconnectAttempt > 0 {  // back after a drop: say so
                self.reconnectAttempt = 0
                self.notify(.reconnected, state: .done)
            }
            // A reconnect keeps Live on across both cloud realtime_native and local cascaded_duplex transports.
            if self.live {
                s.startLive(provider: self.liveAdapter)
            }
            Task { @MainActor [weak self] in
                await self?.refreshPendingDecisions()
                await self?.refreshActors()
                await self?.bringBackWhomTheyPicked()
                await self?.partyPresence.refresh()
                await self?.voiceStack.refresh()
                self?.holdStickers()
                _ = await self?.refreshDropsInbox()
            }
            self.startServiceActivityWebSocketIfNeeded()
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            // Only a connection that was up, or a retry, recovers by itself:
            // a session refused before it opened (Drive without Input
            // Monitoring) would only fail again.
            let lost = self.status == .connected || self.reconnectAttempt > 0
            self.brainNote = nil  // A launch note no longer describes a disconnected session.
            self.status = .unreachable(why)
            self.requestedLive = nil
            if self.requestedDraft != nil { self.cancelTurnDictation() }
            self.stopServiceActivityWebSocket()
            if lost { self.triggerSoundCue(.agentError) }
            self.failPending(why)
            if self.live || self.voiceCaptureMode.isLive {
                self.endLive(notify: false)
                self.sayLiveStopped("The connection broke off, so xdive stopped listening.", sounds: !lost)
            }
            if lost { self.recover(after: why) }
        }
        s.events.captureStopped = { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.requestedLive = nil
            if self.voiceCaptureMode == .turnDictate { self.cancelTurnDictation() }
            if self.live { self.endLive(notify: true, keepsLastWords: false) }
        }
        s.events.liveRequest = { [weak self, weak s] id, who, targeted, dictate in
            guard let self, let s, self.session === s else { return }
            self.askForLive(id, who: who, targeted: targeted, dictate: dictate, on: s)
        }
        s.events.dictationRequest = { [weak self, weak s] id, approved in
            guard let self, let s, self.session === s, let pending = self.requestedLive, pending.dictate, pending.id == id else { return }
            self.requestedLive = nil
            guard approved, pending.valid() else { return self.replyToLive(id, "declined") }
            self.startTurnDictation(request: id)
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            if let id = l.request_id, l.on {
                guard let pending = self.requestedLive, !pending.dictate, pending.id == id, pending.valid() else {
                    if let gen = l.stream_generation {
                        self.sendSessionEnvelope("live.stop", data: .object(["stream_generation": .number(Double(gen))]))
                    }
                    self.replyToLive(id, "stopped")
                    return
                }
                self.requestedLive = nil
                self.setLive(true, connectedRequest: id)
            } else if !l.on, let pending = self.requestedLive {
                self.requestedLive = nil
                self.replyToLive(pending.id, "unavailable")
            }
            self.liveDetail = l.message ?? l.error ?? l.provider.map { "\($0.split(separator: ":").last ?? "") · \(Int((l.fps ?? 1).rounded())) fps" }
            guard !l.on, self.live || self.voiceCaptureMode.isLive else { return }
            guard l.reason != "quiet" else { return self.nobodyTalkedForAWhile() }
            self.endLive(notify: false, keepsLastWords: false)
            if l.error != nil { self.sayLiveStopped(l.message ?? l.error) }
        }
        s.events.liveTranscript = { [weak self, weak s] t in
            guard let self, let s, self.session === s else { return }
            let partial = t.isPartial
            let isUser = t.role == "user"
            let trimmed = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isUser && self.voiceCaptureMode == .turnDictate {
                if !trimmed.isEmpty {
                    self.dictationDraftText = trimmed
                    self.heardVoiceActive = true
                    self.liveVoicePartialText = ""
                    if !partial {
                        let autoSend = self.dictationAutoSendRequested
                        self.dictationAutoSendRequested = false
                        self.dictationFinalEvent = DictationFinalEvent(id: UUID(), text: trimmed, autoSend: autoSend)
                    }
                }
                return
            }
            if isUser {
                if !partial { self.whatTheySaidArrived() }
                guard !trimmed.isEmpty else {
                    if !partial { self.forgetWhatWasForNobody() }
                    return
                }
                self.showSpeech(.init(words: trimmed, speaker: t.speaker, face: self.speakerFace(t.speaker?.name), partial: partial))
                self.heardVoiceActive = true
                self.somethingWasSaid = true
                self.liveVoicePartialText = partial ? trimmed : ""
                if partial {
                    self.whoGotIt = nil
                    return
                }
                MainActor.assumeIsolated { self.expectDelivery(words: trimmed, speaker: t.speaker) }
                self.finalizeActiveVoiceAssistantTurn()
                if self.takesTurns, self.lastWords != .none { self.lastWords = .heard }
                self.lastHeardUtterance = trimmed
                self.handsFreeEndpointTracker.noteServiceEndpointed()
                let serviceEventID = self.pendingLiveTranscriptEventID
                self.recordCoordinatorMessage(
                    id: serviceEventID ?? "desk:app:user:\(Int(Date().timeIntervalSince1970 * 1000)):\(UUID().uuidString.prefix(6))",
                    role: "user",
                    text: trimmed,
                    partial: false,
                    modality: "voice",
                    speakerId: self.activeSpeakerId,
                    speakerName: self.activeSpeakerName,
                    speakerVerified: self.activeSpeakerVerified,
                    persistedEventID: serviceEventID
                )
            } else {
                // NEVER insert internal `"Sent to "` ack strings into room messages.
                guard !trimmed.hasPrefix("Sent to ") else { return }
                // Coalesce streaming `say` clauses and final `live.transcript` (`role: "agent"`)
                // onto ONE deterministic event ID strictly AFTER the latest user message.
                let serviceEventID = self.pendingLiveTranscriptEventID
                let reusableID = self.activeVoiceAssistantEventID.flatMap {
                    CoordinatorMessageDeduplicator.canContinueAssistantBubble(eventID: $0, in: self.coordinatorMessages) ? $0 : nil
                }
                let eventID = serviceEventID
                    ?? reusableID
                    ?? "desk:app:assistant:\(Int(Date().timeIntervalSince1970 * 1000)):\(UUID().uuidString.prefix(6))"
                if reusableID == nil && serviceEventID == nil {
                    self.activeVoiceAssistantText = ""
                }
                if partial {
                    self.activeVoiceAssistantEventID = eventID
                } else {
                    self.activeVoiceAssistantEventID = nil
                    self.activeVoiceAssistantText = ""
                    self.triggerCoordinatorReplySound(for: t.text)
                }
                self.recordCoordinatorMessage(
                    id: eventID,
                    role: "assistant",
                    text: t.text,
                    partial: partial,
                    modality: "voice",
                    persistedEventID: serviceEventID
                )
            }
        }
        s.events.say = { [weak self] text in
            guard let self else { return }
            self.showAnswer(text)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("Sent to ") else { return }
            let eventID: String
            if let existingID = self.activeVoiceAssistantEventID,
               CoordinatorMessageDeduplicator.canContinueAssistantBubble(eventID: existingID, in: self.coordinatorMessages) {
                eventID = existingID
                if !self.activeVoiceAssistantText.contains(trimmed) {
                    self.activeVoiceAssistantText = self.activeVoiceAssistantText.isEmpty
                        ? trimmed
                        : "\(self.activeVoiceAssistantText) \(trimmed)"
                }
            } else {
                eventID = "desk:app:assistant:\(Int(Date().timeIntervalSince1970 * 1000)):\(UUID().uuidString.prefix(6))"
                self.activeVoiceAssistantEventID = eventID
                self.activeVoiceAssistantText = trimmed
            }
            let combined = self.activeVoiceAssistantText
            self.triggerCoordinatorReplySound(for: combined)
            self.recordCoordinatorMessage(id: eventID, role: "assistant", text: combined, partial: false, modality: "voice")
        }
        s.events.label = { [weak self] l in
            guard let self else { return }
            let next = BuddyState(label: l.label)
            if self.label != next { self.label = next }
            // A cough or an "um": the thought came to nothing, and so did its words.
            if next == .listening, self.voiceCaptureMode == .turnTalk { self.liveVoicePartialText = "" }
        }
        s.events.actors = { [weak self, weak s] actors in
            guard let self, let s, self.session === s else { return }
            self.applyHydratedActors(actors)
        }
        // The brain ended an utterance on silence: disarm the client safety net, and either keep
        // the mic open for the next hands-free turn or close it for one-shot modes.
        s.events.audioEnded = { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.handsFreeEndpointTracker.noteServiceEndpointed()
            if self.lastWords == .sent {
                self.lastWords = .ended
            } else if self.voiceCaptureMode != .turnTalk {  // there `input.audio.heard` sounds
                self.lastWords = .none
                self.triggerSoundCue(.voiceSent)
            }
            self.whatTheySaidArrived()
            guard self.listening, self.talkMode.keeps_listening != true else { return }
            self.recovery.finish()  // the brain ended the utterance itself: it has all of it
            self.closeMicrophone()
        }
        // The companion shows the brain's resting Listening only while the
        // mic is open; the stall stop (`checkMicrophoneAudio`) closes it too.
        s.microphoneOpen = { [weak self] in self.map { $0.listening || $0.live } ?? false }
        s.staysListening = { [weak self] in self?.voiceCaptureMode == .turnTalk }
        s.events.task = { [weak self] t in self?.taskUpdated(t) }
        s.events.watchLink = { [weak self] w in self?.watchLink(w) }
        s.events.modeHeld = { [weak self] by in MainActor.assumeIsolated { self?.modeHeld(by: by) } }
        s.events.commandDone = { [weak self] c, out in
            if c.line.hasPrefix("type ") { self?.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self?.commandDone(c, out)
        }
        s.events.voiceSubstitution = { [weak self] change in
            MainActor.assumeIsolated { self?.voiceSubstitution(change) }
        }
        s.events.error = { [weak self] e in
            guard let self else { return }
            if e.code == "insert" || e.code == "bad_event" { self.insertFinished(ok: false, dryRun: false) }
            self.triggerSoundCue(.agentError)
            // The overlay shows the short line (ClientSession); when that
            // line could not say it all, the card has the whole reason.
            let n = CompanionNotice.error(code: e.code, message: e.message)
            if n.full != n.short { self.showProblem(n.full) }
        }
        s.events.clock = { [weak self] c in self?.clock(c) }
        s.events.liveActivity = { [weak self, weak s] activity in
            guard let self, let s, self.session === s, activity.who == "user", activity.active else { return }
            self.clearSpeech()
        }
        s.events.voiceGateRejected = { [weak self, weak s] event in
            guard let self, let s, self.session === s else { return }
            // Session events already arrive on main. Keep their order even when a new voice follows at once.
            MainActor.assumeIsolated { self.handleVoiceGateRejected(event) }
        }
        s.events.triggerOperation = { [weak self] event in
            Task { @MainActor in self?.runTrigger(event.resolvedOperation, args: event.args ?? [:]) }
        }
        s.events.log = { NSLog("xdive: %@", $0) }
    }

    /// True ONLY when `/v1/session` is connected AND live voice mode is actively running (not paused/off).
    /// When false, typed chat routes cleanly through ONE deterministic path (`POST /v1/desk/events` with
    /// `dispatch_coordinator: true`) instead of `input.text.append` (which runs the voice `stay_quiet` router)
    /// or double-queuing into `pendingText`.
    var isVoiceSessionLiveForTypedRouting: Bool {
        guard let session else { return false }
        return status == .connected
            && disclosureAccepted
            && (listening || live)
            && !session.micPaused
    }

    /// Normal typed messages route straight to connected peers over `actor_steer` (never an internal LLM).
    @discardableResult func ask(_ text: String) -> Task<Bool, Never>? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !stoppedByPermission(.typed) else { return nil }
        peerDispatchError = nil
        let eventID = "room:user:\(Int(Date().timeIntervalSince1970 * 1000)):\(UUID().uuidString.prefix(6))"
        recordCoordinatorMessage(id: eventID, role: "user", text: t, partial: false, modality: "typed")
        draft = ""
        return Task { @MainActor [weak self] in
            guard let self else { return false }
            if await self.moments.takes(typed: t) { return true }
            let receipt = await self.steerPeersWithReceipt(targetIDs: [], text: t)
            if !receipt.ok || !receipt.delivered {
                self.peerDispatchError = "No AI could be reached."
                return false
            }
            return true
        }
    }

    // MARK: - Popover Visibility & Sound Cue Context Sync

    func setPopoverOpen(_ open: Bool) {
        if popoverIsOpen != open {
            popoverIsOpen = open
            MainActor.assumeIsolated { open ? aiList.open() : aiList.close() }
            if !open { endDictatingWithThePanel() }
        }
        syncSoundCueContext()
        if open && decisionsTransport == nil {
            hearWhoIsHere()
            Task { @MainActor [weak self] in
                await self?.refreshPeerCatalog()
                await self?.refreshRooms()
            }
        }
    }

    /// The panel closed, or the window that stands in for it. Nothing else shows that it writes down what they say. Their words wait for it to open again.
    func endDictatingWithThePanel() {
        if waitsForWords { (leftDictating, dictationFinalEvent) = (true, nil) }
        guard voiceCaptureMode == .turnDictate, !question.isRecorded else { return }
        (leftDictating, dictationFinalEvent) = (true, nil)
        finishTurnDictation(autoSend: false)
    }

    /// A panel that nobody can see is as good as closed: hidden together with xdive, left behind on another desktop, or behind a locked screen.
    @MainActor func endsDictating(whenNobodySees panels: @escaping @MainActor @Sendable () -> [NSWindow?],
                                  isSeen: @escaping @MainActor @Sendable (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }) {
        panelIsSeen = { panels().contains { $0.map(isSeen) == true } }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                let panels = panels().compactMap { $0 }
                guard panels.contains(where: { $0 === note.object as? NSWindow }) else { return }
                // In sight again, it has the words that came meanwhile.
                guard panels.contains(where: { isSeen($0) }) else { self?.endDictatingWithThePanel(); return }
                if self?.boxHasIt == true { self?.boxShowsWhatWasSaid() }
            }
        }
    }

    /// The box has what they said. Out of sight it doesn't count: they may open a new one.
    @MainActor func boxShowsWhatWasSaid() {
        if panelIsSeen() { _ = takeWhatWasLeft() } else { boxHasIt = leftDictating }
    }

    /// What they had said when they closed the panel while dictating. Once.
    func takeWhatWasLeft() -> String? {
        guard leftDictating, let words = dictationFinalEvent?.text else { return nil }
        leftDictating = false
        return words
    }

    func setCoordinatorChatExpanded(_ expanded: Bool) {
        if coordinatorChatExpanded != expanded {
            coordinatorChatExpanded = expanded
        }
        syncSoundCueContext()
        if expanded && decisionsTransport == nil {
            startServiceActivityWebSocketIfNeeded()
        }
    }

    private func syncSoundCueContext() {
        let ctx = SoundCueContext(
            popoverIsOpen: popoverIsOpen,
            coordinatorChatExpanded: coordinatorChatExpanded,
            deskWindowVisible: false,
            appIsActive: NSApp?.isActive ?? false
        )
        Task { @MainActor in
            SoundFeedbackEngine.shared.context = ctx
        }
    }

    func triggerSoundCue(_ event: SoundCueEvent, forActorID actorID: String? = nil) {
        if let actorID, !actorID.isEmpty {
            let actorAudio = ActorAudioPreferencesStore.shared.levels(for: actorID)
            if actorAudio.isSfxEffectivelyMuted {
                return
            }
        }
        if let hook = onSoundCue {
            hook(event)
            return
        }
        var ctx = SoundCueContext(
            popoverIsOpen: popoverIsOpen,
            coordinatorChatExpanded: coordinatorChatExpanded,
            deskWindowVisible: false,
            appIsActive: NSApp?.isActive ?? false
        )
        let names = [actorID, actors.first { $0.id == actorID }?.name].compactMap { $0 }
        Task { @MainActor in
            ctx.dndActive = chimesAndSchedules.isQuiet()
            let chime = chimesAndSchedules.chime(for: event, actor: names)
            // Sound packs have nothing for these two or for an event an AI names; only a chime does.
            if chime == nil, [.partyKnock, .dropArrived].contains(event) || !SoundCueEvent.allCases.contains(event) { return }
            SoundFeedbackEngine.shared.context = ctx
            var actorGain = 1.0
            if let actorID, !actorID.isEmpty {
                let actorAudio = ActorAudioPreferencesStore.shared.levels(for: actorID)
                guard !actorAudio.isSfxEffectivelyMuted else { return }
                actorGain = actorAudio.sfxVolume
            }
            _ = SoundFeedbackEngine.shared.trigger(event, chime: chime, contextOverride: ctx, actorGain: actorGain)
        }
    }

    private func triggerCoordinatorReplySound(for text: String, now: Date = Date()) {
        let norm = CoordinatorMessageDeduplicator.normalizedText(text)
        guard !norm.isEmpty else { return }
        if norm == lastChimedAssistantNorm && abs(now.timeIntervalSince(lastChimedAssistantAt)) <= 6.0 {
            return
        }
        lastChimedAssistantNorm = norm
        lastChimedAssistantAt = now
        triggerSoundCue(.coordinatorReply)
    }

    /// Marks the latest trailing user bubble with a subtle `"Heard · staying quiet"` ack.
    func markLatestUserMessageStayedQuiet() {
        let apply = { [weak self] in
            guard let self else { return }
            if let lastIdx = self.coordinatorMessages.indices.last,
               self.coordinatorMessages[lastIdx].isUser,
               !self.coordinatorMessages[lastIdx].partial {
                if !self.coordinatorMessages[lastIdx].stayedQuiet {
                    self.coordinatorMessages[lastIdx].stayedQuiet = true
                }
            }
            self.silentAckActive = true
            self.silentAckResetTask?.cancel()
            self.silentAckResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(3500))
                guard !Task.isCancelled, let self else { return }
                self.silentAckActive = false
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Handles incoming peer & room activity WebSocket events (`state`, `actors:updated`, `actor:update`, `desk:event`).
    func handleCoordinatorActivityEvent(type: String, payload: [String: Any], now: Date = Date()) {
        let lower = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        Moments.hear(lower, payload, in: self)
        switch lower {
        case "state":
            let stateObj = (payload["state"] as? [String: Any]) ?? payload
            if let actorRows = stateObj["actors"] as? [[String: Any]] {
                applyHydratedActors(Self.parseActors(from: actorRows))
            }
            if let speaker = stateObj["active_speaker"] as? [String: Any] {
                applyActiveSpeakerProfile(speaker)
            }

        case "actors:updated", "actors.updated":
            let actorRows = (payload["actors"] as? [[String: Any]])
                ?? ((payload["state"] as? [String: Any])?["actors"] as? [[String: Any]])
            if let actorRows {
                applyHydratedActors(Self.parseActors(from: actorRows))
            }

        case "lists:changed":
            MainActor.assumeIsolated { aiList.heard(payload) }

        case "lists:gap_detected":
            MainActor.assumeIsolated { aiList.heardGap(payload) }

        case "tours:changed":
            MainActor.assumeIsolated { tours.hear(payload) }

        case "voice_stack:updated":
            guard let raw = payload["voice_stack"],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let snap = try? JSONDecoder().decode(VoiceStackSnapshot.self, from: data) else { return }
            MainActor.assumeIsolated { voiceStack.apply(snap) }

        case "ais:doing":
            let rows = AIAtWork.rows(in: payload)
            workChanged(rows)
            meetNewcomers(in: rows)

        case "ai:wants":
            guard payload["what"] as? String == "look", let id = (payload["actor"] as? [String: Any])?["id"] as? String else { return }
            aiWantsToLook(id)

        case EventType.confirmRequest, EventType.confirmWithdrawn:
            guard let said = payload["data"] as? [String: Any] else { return }
            MainActor.assumeIsolated { asksEarly(said, isGone: lower == EventType.confirmWithdrawn) }

        case "actor:joined":
            // The service says so once for each, and not for those that are here when it starts. A helper stands with the AI that started it.
            guard let row = payload["actor"] as? [String: Any], (row["parent"] as? String ?? "").isEmpty,
                  let actor = Self.parseActors(from: [row]).first else { return }
            Task { @MainActor in
                AvatarStyleStore.shared.know(actor)
                NoticeFeed.shared.joined(actor)
            }
            if showsWhoJoins, !mutedActorIDs.contains(actor.id), !mutedActorIDs.contains(actor.name.lowercased()) {
                onJoined?(actor, payload["first_time"] as? Bool ?? false)
            }

        case "actor:update":
            let actorDict = (payload["actor"] as? [String: Any]) ?? payload
            let actorID = (actorDict["id"] as? String) ?? (actorDict["actor_id"] as? String) ?? ""
            let workingOn = (actorDict["working_on"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !actorID.isEmpty else { return }
            let prev = previousActiveActorWork[actorID] ?? ""
            if !workingOn.isEmpty {
                previousActiveActorWork[actorID] = workingOn
            } else if !prev.isEmpty {
                previousActiveActorWork.removeValue(forKey: actorID)
                triggerSoundCue(.agentFinished, forActorID: actorID)
            }
            if let idx = actors.firstIndex(where: { $0.id == actorID }) {
                var updated = actors[idx]
                if actorDict["working_on"] != nil {
                    updated.working_on = workingOn.isEmpty ? nil : workingOn
                }
                if let sp = actorDict["speaking"] as? Bool {
                    updated.speaking = sp
                }
                if let oc = actorDict["on_call"] as? Bool {
                    updated.on_call = oc
                }
                if updated != actors[idx] {
                    actors[idx] = updated
                }
            } else if decisionsTransport == nil {
                Task { @MainActor [weak self] in
                    await self?.refreshActors()
                }
            }

        // xDive took care of the sentence itself: it was a command, a stop or an um.
        case "coordinator:done", "coordinator:silent_ack":
            MainActor.assumeIsolated { cancelDeliveryWatchdog() }

        case "room:message_delivered":
            let delivered = (payload["delivered"] as? Bool) ?? false
            let targetCount = (payload["target_count"] as? Int)
                ?? (payload["targets"] as? [String])?.count
                ?? 0
            let isVoice = (payload["modality"] as? String) == "voice"
            let isSaid = isVoice && (voiceCaptureMode == .turnTalk || lastWords != .none)
            if isVoice { MainActor.assumeIsolated { cancelDeliveryWatchdog() } }
            if isSaid { whoGotIt = nil }
            if let problem = payload["error"] as? String {
                peerDispatchError = problem
                if isVoice { MainActor.assumeIsolated { recordMissedDelivery(problem: problem, fallbackWords: payload["text"] as? String) } }
            } else if delivered && targetCount > 0 {
                if isVoice { MainActor.assumeIsolated { clearHearsTrouble() } }
                setPeerDispatchReceipt(targetCount == 1 ? "Sent" : "Sent to \(targetCount)")
                if isSaid {
                    let got = payload["targets"] as? [String] ?? []
                    showWhoGotIt(got, words: payload["text"] as? String ?? lastHeardUtterance ?? "")
                    // Whoever got it nods, without a word and without a sound.
                    MainActor.assumeIsolated { for id in got { overlay.cursors.act("hears", at: nil, by: id) } }
                }
            } else if !delivered {
                setPeerDispatchReceipt(nil)
                let msg = visibleRoomActors.isEmpty ? "No AI is here yet." : (isSaid ? "Nobody got that. Say a name, or click somebody." : nil)
                peerDispatchError = msg
                if isVoice, let msg { MainActor.assumeIsolated { recordMissedDelivery(problem: msg, fallbackWords: payload["text"] as? String) } }
            }

        case "room:listens":
            // They are still talking, and whoever they called by name listens already.
            MainActor.assumeIsolated {
                let called = keysInList(payload["actor_ids"] as? [String] ?? []), before = aiList.listening
                aiList.listens(called.map(\.key))
                for one in called where aiList.listening.contains(one.key) && !before.contains(one.key) { overlay.cursors.act("called", at: nil, by: one.id) }
            }

        case "room:talks_with":
            // They said a name, so from now on they talk with that one, as after a click. The microphone stays as it is.
            MainActor.assumeIsolated {
                let called = keysInList(payload["actor_ids"] as? [String] ?? [])
                aiList.listens([])
                let began = ((payload["ago_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                if !called.isEmpty, !aiList.wasPressed(within: began) { aiList.hears(called.map(\.key)) }
            }

        case "picked:changed":
            // Another chat goes on where the one they had picked left off, and nobody pressed anything for it.
            MainActor.assumeIsolated {
                let keys = Self.inList(payload["picked"])
                if !keys.isEmpty, !aiList.wasPressed(within: 2) { aiList.hears(keys) }
            }

        case "chime:event":
            triggerSoundCue(SoundCueEvent((payload["event"] as? String) ?? ""), forActorID: payload["actor_id"] as? String)

        case "party:knock":
            let from = (payload["from_actor_id"] as? String) ?? ""
            let actor = actors.first { $0.id == from }
            let note = (payload["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            triggerSoundCue(.partyKnock, forActorID: from)
            Task { @MainActor in await refreshPendingDecisions() }
            let text = note.isEmpty ? "Wants to join your room" : "Wants to join your room: \(note)"
            onPeerMessageToast?(from, actor?.name ?? from, actor?.provider, nil, nil, nil, text)

        case "trigger.operation":
            let op = (payload["operation"] as? String) ?? (payload["op"] as? String) ?? ""
            let decodedArgs: [String: JSONValue] = (payload["args"] as? [String: Any])
                .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) } ?? [:]
            Task { @MainActor in runTrigger(op, args: decodedArgs) }

        case "sound_gesture:matched":
            let templateID = (payload["template_id"] as? String) ?? ""
            let label = payload["label"] as? String
            if !templateID.isEmpty {
                Task { @MainActor in
                    _ = GestureWalkthroughEventBus.shared.intercept(modality: "sound", key: templateID, label: label)
                }
            }

        case "drop:arrived":
            triggerSoundCue(.dropArrived, forActorID: payload["from_actor_id"] as? String)
            Task { @MainActor in await refreshDropsInbox() }

        case "devices.attention_changed":
            guard let change = payload["payload"] as? [String: Any] else { return }
            MainActor.assumeIsolated { applyAttention(change) }

        case "private_replies_changed":
            Task { @MainActor [weak self] in await self?.refreshPrivateReplies() }

        case "sink:notice":
            guard let words = payload["message"] as? String else { return }
            MainActor.assumeIsolated { NoticeFeed.shared.voiceProblem(words) }

        case "voice:problem":
            guard let words = payload["message"] as? String else { return }
            peerDispatchError = words
            MainActor.assumeIsolated {
                if live || listening, chosenHearers.count == 1 {
                    hearsTrouble = (chosenHearers[0].id, Self.isBusyMessage(words) ? .busy : .noAnswer)
                    showWhoHears()
                }
                NoticeFeed.shared.voiceProblem(words)
            }

        case "desk:event_receipt":
            guard let id = payload["id"] as? String, !id.isEmpty,
                  let receipt = payload["receipt"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: receipt),
                  let value = try? JSONDecoder().decode(VoiceDelivery.self, from: data) else { return }
            lastVoiceDelivery = (id, value)

        case "desk:event":
            let ev = (payload["event"] as? [String: Any]) ?? payload
            guard let text = ev["text"] as? String else { return }
            let modality = (ev["modality"] as? String) ?? "typed"
            if modality == "decision" { return }
            let mine = (ev["mine"] as? Bool) ?? ((ev["actor_id"] as? String) == "user")
            let role = mine ? "user" : "assistant"
            let partial = (ev["partial"] as? Bool) ?? false
            let id = ev["id"] as? String
            let speakerId = ev["speaker_id"] as? String
            let speakerName = ev["speaker_name"] as? String
            let speakerVerified = (ev["speaker_verified"] as? Bool) ?? false
            if mine && modality == "voice" {
                heardVoiceActive = true
                let trimmedHeard = text.trimmingCharacters(in: .whitespacesAndNewlines)
                liveVoicePartialText = partial ? trimmedHeard : ""
                if partial { return }
                if !trimmedHeard.isEmpty { lastHeardUtterance = trimmedHeard }
                if let speakerName, !speakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    activeSpeakerName = speakerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    activeSpeakerVerified = speakerVerified
                }
            }
            recordCoordinatorMessage(
                id: id,
                role: role,
                text: text,
                partial: partial,
                modality: modality,
                timestamp: now,
                speakerId: speakerId,
                speakerName: speakerName,
                speakerVerified: speakerVerified
            )
            if !mine && !partial {
                turnEmittedAssistantOutput = true
                triggerCoordinatorReplySound(for: text, now: now)
                let words = text.trimmingCharacters(in: .whitespacesAndNewlines), who = speakerId ?? (ev["actor_id"] as? String) ?? ""
                let place = who == Self.ownAgentName ? ev["opens"] as? String : nil
                if !words.hasPrefix("Sent to ") {
                    Task { @MainActor [weak self] in
                        self?.isStuck(words, until: place)
                        await self?.somebodySaid(words, id: who, name: speakerName)
                    }
                }
            }

        default:
            break
        }
    }

    /// Lasting keys, as the list of AIs has them.
    private static func inList(_ picked: Any?) -> [String] { (picked as? [String] ?? []).map { "ai:" + $0 } }

    @MainActor private var hasNobodyPressedYet: Bool { aiList.whoHears == .everybody && !aiList.wasPressed(within: .infinity) }

    /// The service may have been away when they pressed, and keeps whoever was picked before. This goes first on the line their words come on, so
    /// nothing they say goes to somebody they no longer mean.
    @MainActor private func saysWhoHearsThem() {
        guard !hasNobodyPressedYet, let told = try? JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: aiList.told)) else { return }
        sendSessionEnvelope("audience.set", data: told)
    }

    // A restored choice and a click can race, even across two openings of the panel.
    private let audienceSaves = SavesInOrder()

    @MainActor func saveAudience(_ payload: [String: Any]) {
        // The control socket can be slower than opening the microphone. Address
        // the audio stream itself first, on the same ordered line as the words.
        if status == .connected, session != nil,
           let data = try? JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: payload)) {
            sendSessionEnvelope("audience.set", data: data)
        }
        let send = controlSocketSend, path = controlSocketPath
        audienceSaves.save(back: {}) {
            (try? await send(path, payload, 4.0)) != nil
        }
    }

    /// Whoever was picked when xdive closed is still picked: the service keeps them. What they have pressed since counts more.
    @MainActor private func bringBackWhomTheyPicked() async {
        guard hasNobodyPressedYet else { return }
        guard let kept = try? await controlSocketSend(controlSocketPath, ["op": "get_targeted_actors"], 4.0) else { return }
        guard hasNobodyPressedYet else { return saveAudience(aiList.told) }
        let keys = Self.inList(kept["picked"]), isGroup = keys.isEmpty && (kept["targeted_actor_ids"] as? [String])?.isEmpty == false
        guard keys == ["ai:nobody"] || isGroup else { return keys.isEmpty ? () : aiList.hears(keys) }
        // Whoever they had picked is gone for good, or it was a group. The list begins with everybody, so that is who hears them.
        saveAudience(aiList.told)
    }

    /// Those whom the service names, the way the list of AIs knows them.
    @MainActor private var hereByKey: [(key: String, actor: ActorSeen)] { AIList.keyed(ActiveActors.strip(from: actors).visible) }

    @MainActor private func keysInList(_ ids: [String]) -> [(id: String, key: String)] {
        let here = hereByKey
        return ids.compactMap { id in (here.first { $0.actor.id == id } ?? here.first { $0.actor.goes(by: id) }).map { (id, $0.key) } }
    }

    /// Somebody said something. It stands beside their cursor, or in the corner where you wouldn't see it there.
    @MainActor private func somebodySaid(_ words: String, id: String, name: String?) async {
        func known() -> ActorSeen? { actors.first { $0.id.lowercased() == id.lowercased() || $0.goes(by: id) } }
        if id == Self.ownAgentName {
            let own = ActorSeen(id: id, name: id, voice: nil, working_on: nil, speaking: false, provider: id)
            NoticeFeed.shared.aiSaid(own, text: words)
            return
        }
        if known() == nil { await refreshActors() }  // they may have come this moment
        // By a name alone only when nobody else has it: nobody's words stand at somebody else's cursor.
        let called = actors.filter { $0.name.lowercased() == name?.lowercased() }
        let actor = known() ?? (called.count == 1 ? called[0] : nil), name = actor?.name ?? name ?? "Peer"
        let provider = actor?.provider ?? ActiveActors.provider(for: ActorSeen(id: id, name: name, voice: nil, working_on: nil, speaking: false, provider: nil))
        NoticeFeed.shared.heard(actor, id: id, name: name, provider: provider, text: words)
        guard !overlay.cursors.say(words, by: actor?.id ?? id) else { return }
        let runs = actor.map { ActiveActors.harnessAndModel(for: $0) }
        onPeerMessageToast?(id, name, provider, runs?.harness, runs?.model, actor.flatMap { ActiveActors.cleanedSessionTitle(for: $0) }, words)
    }

    /// Somebody started work whom this app has not met: ask who they are. A few times at most, for one nobody can name.
    private func meetNewcomers(in rows: [AIAtWork]) {
        let strangers = rows.filter { row in !row.isDone && !actors.contains(where: row.isWork) }.map(\.id)
        timesAskedWho = timesAskedWho.filter { strangers.contains($0.key) }
        guard strangers.contains(where: { timesAskedWho[$0, default: 0] < 4 }) else { return }
        for id in strangers { timesAskedWho[id, default: 0] += 1 }
        Task { @MainActor [weak self] in await self?.refreshActors() }
    }

    /// What one AI is doing exactly, for the lines under its word. The service answers only this app.
    private func exactWork(of id: String) async -> [String] {
        struct Answer: Decodable { let ai: AIAtWork.Detail? }
        guard let data = await askService("api/ais-at-work", [URLQueryItem(name: "about", value: id)]) else { return [] }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.ai?.lines() ?? []
    }

    private func observeActorWorkTransitions(_ nextActors: [ActorSeen]) {
        let shownActors = ActiveActors.strip(from: nextActors).visible
        let muted = mutedActorIDs
        Task { @MainActor in NoticeFeed.shared.actorsSeen(shownActors, muted: muted, roster: nextActors) }
        var nextWork: [String: String] = [:]
        for actor in nextActors {
            let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !work.isEmpty {
                nextWork[actor.id] = work
            } else if let prev = previousActiveActorWork[actor.id], !prev.isEmpty {
                triggerSoundCue(.agentFinished, forActorID: actor.id)
            }
        }
        previousActiveActorWork = nextWork
    }

    private func startServiceActivityWebSocketIfNeeded() {
        guard decisionsTransport == nil, serviceActivityWSTask == nil else { return }
        let base = coordinatorDecisionsBaseURL
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        comps.path = "/ws"
        comps.fragment = nil
        guard let wsURL = comps.url else { return }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let urlSession = URLSession(configuration: cfg)
        let wsTask = urlSession.webSocketTask(with: wsURL)
        serviceActivityWSSession = urlSession
        serviceActivityWSTask = wsTask
        wsTask.resume()
        receiveNextServiceActivityFrame(wsTask)
        Task { @MainActor [weak self] in
            await self?.refreshPrivateReplies()
            _ = await self?.refreshDeviceAttention()
        }
    }

    private func stopServiceActivityWebSocket() {
        serviceActivityWSTask?.cancel(with: .normalClosure, reason: nil)
        serviceActivityWSTask = nil
        serviceActivityWSSession?.finishTasksAndInvalidate()
        serviceActivityWSSession = nil
    }

    /// With a session open that one says how it is. While the service runs alone, this line does.
    private func serviceIs(there: Bool) { if servesOnly, answersAlone != there { answersAlone = there } }

    /// A session brings the service back that ended. While it runs alone, this does: at once, and when it doesn't live for a minute, after
    /// a longer pause each time.
    private func comeBack() {
        let now = ProcessInfo.processInfo.systemUptime
        alone.ends = now - alone.since > 60 ? 0 : alone.ends + 1
        let pause = !startsServiceAlone ? 2 : alone.ends == 0 ? 0 : min(pow(2, Double(alone.ends - 1)), 60)
        scheduleReconnect(pause, DispatchWorkItem { [weak self] in
            guard let self else { return }
            alone.since = ProcessInfo.processInfo.systemUptime
            startsServiceAlone ? startAlone(again: true) : startServiceActivityWebSocketIfNeeded()
        })
    }

    private var activitySocketDropped = false

    private func receiveNextServiceActivityFrame(_ wsTask: URLSessionWebSocketTask) {
        wsTask.receive { [weak self, weak wsTask] result in
            guard let self, let wsTask, self.serviceActivityWSTask === wsTask else { return }
            switch result {
            case .success(let message):
                let rawData: Data?
                switch message {
                case .string(let s): rawData = Data(s.utf8)
                case .data(let d): rawData = d
                @unknown default: rawData = nil
                }
                if let rawData,
                   let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                   let type = obj["type"] as? String {
                    DispatchQueue.main.async { [weak self] in
                        self?.serviceIs(there: true)
                        if self?.activitySocketDropped == true {
                            self?.activitySocketDropped = false
                            Task { @MainActor [weak self] in await self?.voiceStack.refresh() }
                        }
                        self?.handleCoordinatorActivityEvent(type: type, payload: obj)
                    }
                }
                self.receiveNextServiceActivityFrame(wsTask)
            case .failure:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.serviceActivityWSTask === wsTask else { return }
                    self.stopServiceActivityWebSocket()
                    self.serviceIs(there: false)
                    self.activitySocketDropped = true
                    MainActor.assumeIsolated { self.voiceStack.resetGeneration() }
                    self.workChanged([])  // nobody says any more what they do
                    self.comeBack()
                }
            }
        }
    }

    /// Resilient parser for service actor rows (`GET /api/actors`, `/ws` `state` snapshot, `actors:updated`).
    /// Never drops the actor strip if any single row omits optional keys like `speaking`.
    static func parseActors(from rows: [[String: Any]]) -> [ActorSeen] {
        var out: [ActorSeen] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            guard let rawID = (row["id"] as? String) ?? (row["client"] as? String) else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let rawName = (row["name"] as? String)
                ?? (row["chosen"] as? String)
                ?? (row["given"] as? String)
                ?? id
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let voice = (row["voice"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let workingOn = (row["working_on"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaking = (row["speaking"] as? Bool) ?? false
            let provider = (row["provider"] as? String) ?? (row["kind"] as? String)
            let onCall = ActorSeen.connection(row["present"] as? Int, held: row["held"] as? Bool,
                seenOnly: row["only_seen"] as? Bool, status: row["status"] as? String, fallback: row["on_call"] as? Bool)
            let isIdleZombie = row["is_idle_zombie"] as? Bool
            let harnessKind = (row["harness_kind"] as? String) ?? (row["harnessKind"] as? String)
            let modalities = (row["modalities"] as? [String])?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let operatedTargets = ((row["operated_targets"] as? [String]) ?? (row["operatedTargets"] as? [String]))?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let roomID = (row["room_id"] as? String) ?? (row["roomID"] as? String)
            let ephemeralRole = (row["ephemeral_role"] as? String) ?? (row["ephemeralRole"] as? String)
            let model = row["model"] as? String
            let adapterID = (row["adapter_id"] as? String) ?? (row["adapterID"] as? String)
            let sessionTitle = ((row["session_title"] as? String) ?? (row["sessionTitle"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let canonicalKey = ((row["canonical_key"] as? String) ?? (row["canonicalKey"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lifecycle = (row["lifecycle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let idleSeconds: Double? = {
                if let d = row["idle_s"] as? Double { return d }
                if let i = row["idle_s"] as? Int { return Double(i) }
                if let n = row["idle_s"] as? NSNumber { return n.doubleValue }
                if let d = row["idleSeconds"] as? Double { return d }
                return nil
            }()
            let sessionId = ((row["session_id"] as? String) ?? (row["sessionId"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = (row["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let harnessId = ((row["harness_id"] as? String) ?? (row["harnessId"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let windowTitle = ((row["window_title"] as? String) ?? (row["windowTitle"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let capabilities = (row["capabilities"] as? [String])?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let hasStreamSlot = (row["has_stream_slot"] as? Bool) ?? (row["hasStreamSlot"] as? Bool)
            let character = row["character"] as? String
            out.append(
                ActorSeen(
                    id: id,
                    name: name.isEmpty ? id : name,
                    voice: (voice?.isEmpty == false) ? voice : nil,
                    working_on: (workingOn?.isEmpty == false) ? workingOn : nil,
                    speaking: speaking,
                    provider: provider,
                    on_call: onCall,
                    is_idle_zombie: isIdleZombie,
                    harnessKind: (harnessKind?.isEmpty == false) ? harnessKind : nil,
                    modalities: (modalities?.isEmpty == false) ? modalities : nil,
                    operatedTargets: (operatedTargets?.isEmpty == false) ? operatedTargets : nil,
                    roomID: (roomID?.isEmpty == false) ? roomID : nil,
                    ephemeralRole: (ephemeralRole?.isEmpty == false) ? ephemeralRole : nil,
                    model: (model?.isEmpty == false) ? model : nil,
                    adapterID: (adapterID?.isEmpty == false) ? adapterID : nil,
                    sessionTitle: (sessionTitle?.isEmpty == false) ? sessionTitle : nil,
                    canonicalKey: (canonicalKey?.isEmpty == false) ? canonicalKey : nil,
                    lifecycle: (lifecycle?.isEmpty == false) ? lifecycle : nil,
                    idleSeconds: idleSeconds,
                    sessionId: (sessionId?.isEmpty == false) ? sessionId : nil,
                    cwd: (cwd?.isEmpty == false) ? cwd : nil,
                    harnessId: (harnessId?.isEmpty == false) ? harnessId : nil,
                    windowTitle: (windowTitle?.isEmpty == false) ? windowTitle : nil,
                    capabilities: (capabilities?.isEmpty == false) ? capabilities : nil,
                    hasStreamSlot: hasStreamSlot,
                    character: character,
                    parent: row["parent"] as? String,
                    connections: row["connections"] as? [String],
                    atWork: row["at_work"] as? Bool,
                    rests: row["rests"] as? Bool,
                    canHear: row["can_hear"] as? Bool
                )
            )
        }
        return out
    }

    private func applyHydratedActors(_ parsed: [ActorSeen]) {
        let snapshot = HarnessSessionMetadataResolver.shared.currentSnapshotAndRefreshIfNeeded(for: parsed.map(\.id)) { [weak self] fresh in
            Task { @MainActor [weak self] in
                guard let self, !self.actors.isEmpty else { return }
                let updated = ActiveActors.presentable(self.actors, metadata: fresh)
                if self.actors != updated {
                    self.actors = updated
                }
            }
        }
        let enriched = ActiveActors.presentable(parsed, metadata: snapshot)
        observeActorWorkTransitions(enriched)
        // The service counts on every AI's quiet seconds with each list it sends, and nothing shows them. So they stay out, or
        // everybody's tile and cursor would be drawn again whenever anybody changes.
        let shown = enriched.map { var actor = $0; actor.idleSeconds = nil; return actor }
        if actors != shown { actors = shown }
    }

    private func applyActiveSpeakerProfile(_ speaker: [String: Any]) {
        let name = (speaker["display_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = (speaker["speaker_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let verified = (speaker["verified_voice_signature"] as? Bool) ?? false
        if let name, !name.isEmpty {
            if activeSpeakerName != name { activeSpeakerName = name }
            if activeSpeakerId != sid { activeSpeakerId = sid }
            if activeSpeakerVerified != verified { activeSpeakerVerified = verified }
        }
    }

    /// Hydrates live connected actors directly from `GET /api/actors` on the local service so the
    /// popover strip is always populated immediately on launch, reconnect, or service restart.
    @MainActor
    func refreshActors() async {
        guard let data = await askService("api/actors"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["actors"] as? [[String: Any]] else {
            return
        }
        applyHydratedActors(Self.parseActors(from: rows))
    }

    /// One quick question to the service on this computer. Nil when it does not answer, and always in tests.
    private func askService(_ path: String, _ query: [URLQueryItem] = []) async -> Data? {
        guard decisionsTransport == nil else { return nil }
        var url = coordinatorDecisionsBaseURL.appendingPathComponent(path)
        if !query.isEmpty { url.append(queryItems: query) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.2
        config.timeoutIntervalForResource = 1.5
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, reply) = try? await session.data(from: url),
              let http = reply as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    /// Finalizes and clears any active voice assistant bubble tracker before a new user turn begins
    /// so subsequent assistant replies ALWAYS append strictly after the latest user message.
    private func finalizeActiveVoiceAssistantTurn() {
        let staleID = activeVoiceAssistantEventID
        activeVoiceAssistantEventID = nil
        activeVoiceAssistantText = ""
        guard let staleID else { return }
        let apply = { [weak self] in
            guard let self else { return }
            if let idx = self.coordinatorMessages.firstIndex(where: { $0.id == staleID || $0.persistedEventID == staleID }),
               !self.coordinatorMessages[idx].isUser,
               self.coordinatorMessages[idx].partial {
                self.coordinatorMessages[idx].partial = false
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Upserts one live message into `coordinatorMessages`, deterministically deduplicating by
    /// message `id` / `persistedEventID`, active assistant `turnID`, or `(role, normalizedText)`
    /// within the applicable window so identical Coordinator bubbles from REST, WebSocket, voice `say`,
    /// and `/v1/desk/events` hydration replays can NEVER render twice or flip turn order.
    @discardableResult
    func recordCoordinatorMessage(
        id: String?,
        role: String,
        text: String,
        partial: Bool,
        modality: String,
        timestamp: Date = Date(),
        speakerId: String? = nil,
        speakerName: String? = nil,
        speakerVerified: Bool = false,
        persistedEventID: String? = nil,
        turnID: String? = nil,
        isHydrationReplay: Bool = false,
        excludingIndices: Set<Int> = []
    ) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let isUser = role == "user"
        if isUser && modality == "voice" && partial { return nil }
        if !isUser && trimmed.hasPrefix("Sent to ") {
            return nil
        }
        let resolvedID = (id?.isEmpty == false)
            ? id!
            : "desk:local:\(role):\(Int(timestamp.timeIntervalSince1970 * 1000))"
        let resolvedPersistedID: String? = {
            if let persistedEventID, !persistedEventID.isEmpty { return persistedEventID }
            if isHydrationReplay, let id, !id.isEmpty { return id }
            return nil
        }()
        let cleanedSpeakerName: String? = {
            guard isUser else {
                guard modality == "voice", let speakerName else { return nil }
                return actors.first { $0.id == speakerId }?.name ?? speakerName
            }
            let raw = (speakerName ?? (modality == "voice" ? activeSpeakerName : nil))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let raw, !raw.isEmpty,
                  raw.caseInsensitiveCompare("You") != .orderedSame,
                  raw.caseInsensitiveCompare("user") != .orderedSame else {
                return nil
            }
            return raw
        }()
        let resolvedSpeakerId = isUser ? (speakerId ?? (modality == "voice" ? activeSpeakerId : nil)) : (modality == "voice" ? speakerId : nil)
        let resolvedSpeakerVerified = isUser && (speakerVerified || (modality == "voice" && cleanedSpeakerName != nil && activeSpeakerVerified))
        let sender = cleanedSpeakerName ?? (isUser ? "You" : (modality == "voice" ? Self.ownAgentName : "Peer"))
        let item = CoordinatorChatMessage(
            id: resolvedID,
            isUser: isUser,
            senderName: sender,
            text: trimmed,
            partial: partial,
            modality: modality,
            timestamp: timestamp,
            speakerId: resolvedSpeakerId,
            speakerName: cleanedSpeakerName,
            speakerVerified: resolvedSpeakerVerified,
            persistedEventID: resolvedPersistedID,
            turnID: turnID
        )
        var resolvedIndex: Int?
        let apply = { [weak self] in
            guard let self else { return }
            if let idx = CoordinatorMessageDeduplicator.matchingIndex(
                for: item,
                in: self.coordinatorMessages,
                isHydrationReplay: isHydrationReplay,
                excludingIndices: excludingIndices
            ), !CoordinatorMessageDeduplicator.isStaleAssistantMatch(
                idx: idx,
                incomingIsUser: isUser,
                isHydrationReplay: isHydrationReplay,
                in: self.coordinatorMessages
            ) {
                let existing = self.coordinatorMessages[idx]
                // Never regress a finalized message back to a partial duplicate or noisier whitespace variant.
                let mergedPartial = existing.partial && item.partial
                let sameNormalized = CoordinatorMessageDeduplicator.normalizedText(existing.text)
                    == CoordinatorMessageDeduplicator.normalizedText(item.text)
                let preferredText: String
                if !existing.partial && sameNormalized {
                    preferredText = existing.text
                } else if !item.partial {
                    preferredText = item.text
                } else {
                    preferredText = (item.text.count >= existing.text.count) ? item.text : existing.text
                }
                let mergedPersistedID = item.persistedEventID
                    ?? existing.persistedEventID
                    ?? (isHydrationReplay ? item.id : nil)
                self.coordinatorMessages[idx] = CoordinatorChatMessage(
                    id: existing.id,
                    isUser: existing.isUser,
                    senderName: item.speakerName ?? existing.senderName,
                    text: preferredText,
                    partial: mergedPartial,
                    modality: item.modality,
                    timestamp: min(existing.timestamp, item.timestamp),
                    speakerId: item.speakerId ?? existing.speakerId,
                    speakerName: item.speakerName ?? existing.speakerName,
                    speakerVerified: existing.speakerVerified || item.speakerVerified,
                    persistedEventID: mergedPersistedID,
                    turnID: item.turnID ?? existing.turnID,
                    stayedQuiet: existing.stayedQuiet || item.stayedQuiet
                )
                resolvedIndex = idx
                return
            }
            if modality == "voice",
               !isHydrationReplay,
               let lastIdx = self.coordinatorMessages.indices.last,
               self.coordinatorMessages[lastIdx].partial,
               self.coordinatorMessages[lastIdx].isUser == isUser,
               self.coordinatorMessages[lastIdx].modality == "voice" {
                self.coordinatorMessages[lastIdx] = item
                resolvedIndex = lastIdx
                return
            }
            self.coordinatorMessages.append(item)
            if self.coordinatorMessages.count > 40 {
                self.coordinatorMessages.removeFirst(self.coordinatorMessages.count - 40)
            }
            resolvedIndex = self.coordinatorMessages.indices.last
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
        return resolvedIndex
    }

    /// Reconciles the canonical server-assigned `event.id` returned by `POST /v1/desk/events` onto
    /// the local message so subsequent popover reopens match by ID directly with zero duplication.
    private func reconcilePersistedEventID(localID: String, serverID: String) {
        let cleanServerID = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanServerID.isEmpty else { return }
        let apply = { [weak self] in
            guard let self else { return }
            if let idx = self.coordinatorMessages.firstIndex(where: { $0.id == localID || $0.persistedEventID == localID }) {
                self.coordinatorMessages[idx].persistedEventID = cleanServerID
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Hydrates recent conversation turns from `GET /v1/desk/events?limit=24` when the inline
    /// popover chat opens, preserving live messages and deduplicating cleanly by persisted `eventID`
    /// and `(role, normalizedText)` across the session tail window.
    @MainActor
    func refreshCoordinatorMessages() async {
        guard decisionsTransport == nil || coordinatorMessagesTransport != nil else { return }
        var comps = URLComponents(
            url: ScreenLayerHostController.serviceURL().appendingPathComponent("v1/desk/events"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [URLQueryItem(name: "limit", value: "24")]
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let resp: URLResponse
        if let customTransport = coordinatorMessagesTransport {
            guard let result = try? await customTransport(req) else { return }
            (data, resp) = result
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3.0
            cfg.timeoutIntervalForResource = 5.0
            cfg.connectionProxyDictionary = [:]
            let urlSession = URLSession(configuration: cfg)
            defer { urlSession.finishTasksAndInvalidate() }
            guard let result = try? await urlSession.data(for: req) else { return }
            (data, resp) = result
        }
        guard let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["events"] as? [[String: Any]] else {
            return
        }
        // Collapse duplicate rows emitted for the same turn (e.g., client POST + live.transcript echo
        // with different IDs within the dedup window) so hydration never renders two bubbles for one prompt.
        var dedupedRows: [[String: Any]] = []
        for row in rows {
            guard let text = row["text"] as? String else { continue }
            let modality = (row["modality"] as? String) ?? "typed"
            if modality == "decision" { continue }
            let mine = (row["mine"] as? Bool) ?? ((row["actor_id"] as? String) == "user")
            let partial = (row["partial"] as? Bool) ?? false
            let ts = CoordinatorMessageDeduplicator.parseServiceTimestamp(row["ts_iso"] as? String) ?? Date()
            let norm = CoordinatorMessageDeduplicator.normalizedText(text)
            if !norm.isEmpty,
               let dupIdx = dedupedRows.lastIndex(where: { existing in
                   let exMine = (existing["mine"] as? Bool) ?? ((existing["actor_id"] as? String) == "user")
                   guard exMine == mine else { return false }
                   let exText = (existing["text"] as? String) ?? ""
                   let exNorm = CoordinatorMessageDeduplicator.normalizedText(exText)
                   let exTs = CoordinatorMessageDeduplicator.parseServiceTimestamp(existing["ts_iso"] as? String) ?? ts
                   let exPartial = (existing["partial"] as? Bool) ?? false
                   guard abs(exTs.timeIntervalSince(ts)) <= CoordinatorMessageDeduplicator.windowSeconds else {
                       return false
                   }
                   return exNorm == norm || (exPartial && norm.hasPrefix(exNorm))
               }) {
                let existingPartial = (dedupedRows[dupIdx]["partial"] as? Bool) ?? false
                if existingPartial && !partial {
                    dedupedRows[dupIdx] = row
                }
                continue
            }
            dedupedRows.append(row)
        }
        var claimedIndices = Set<Int>()
        for row in dedupedRows {
            guard let text = row["text"] as? String else { continue }
            let modality = (row["modality"] as? String) ?? "typed"
            let mine = (row["mine"] as? Bool) ?? ((row["actor_id"] as? String) == "user")
            let role = mine ? "user" : "assistant"
            let id = row["id"] as? String
            let partial = (row["partial"] as? Bool) ?? false
            let ts = CoordinatorMessageDeduplicator.parseServiceTimestamp(row["ts_iso"] as? String) ?? Date()
            let speakerId = row["speaker_id"] as? String
            let speakerName = row["speaker_name"] as? String
            let speakerVerified = (row["speaker_verified"] as? Bool) ?? false
            if let matchedIdx = recordCoordinatorMessage(
                id: id,
                role: role,
                text: text,
                partial: partial,
                modality: modality,
                timestamp: ts,
                speakerId: speakerId,
                speakerName: speakerName,
                speakerVerified: speakerVerified,
                persistedEventID: id,
                isHydrationReplay: true,
                excludingIndices: claimedIndices
            ) {
                claimedIndices.insert(matchedIdx)
            }
        }
    }

    private func postDeskEventToService(
        role: String,
        text: String,
        modality: String,
        partial: Bool,
        dispatchCoordinator: Bool = false,
        eventID: String? = nil,
        speakerId: String? = nil,
        speakerName: String? = nil,
        speakerVerified: Bool = false
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let endpoint = ScreenLayerHostController.serviceURL().appendingPathComponent("v1/desk/events")
        let isUser = role == "user"
        let resolvedID = eventID ?? "desk:app:\(role):\(Int(Date().timeIntervalSince1970 * 1000))"
        var payload: [String: Any] = [
            "id": resolvedID,
            "role": role,
            "actor_name": isUser ? (speakerName ?? "You") : "Peer",
            "mine": isUser,
            "modality": modality,
            "text": trimmed,
            "partial": partial,
            "dispatch_coordinator": false,
        ]
        if isUser {
            if let speakerId, !speakerId.isEmpty { payload["speaker_id"] = speakerId }
            if let speakerName, !speakerName.isEmpty { payload["speaker_name"] = speakerName }
            if speakerVerified { payload["speaker_verified"] = true }
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 10.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = body
        let customTransport = deskEventTransport
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (data, resp): (Data, URLResponse)
                if let customTransport {
                    (data, resp) = try await customTransport(req)
                } else {
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.timeoutIntervalForRequest = 10.0
                    cfg.timeoutIntervalForResource = 15.0
                    cfg.connectionProxyDictionary = [:]
                    let urlSession = URLSession(configuration: cfg)
                    defer { urlSession.finishTasksAndInvalidate() }
                    (data, resp) = try await urlSession.data(for: req)
                }
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    return
                }
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let serverID = ((root?["event"] as? [String: Any])?["id"] as? String)
                    ?? (root?["id"] as? String)
                if let serverID, !serverID.isEmpty {
                    self.reconcilePersistedEventID(localID: resolvedID, serverID: serverID)
                }
                if modality != "voice" { self.peerDispatchError = nil }  // why nobody heard it still stands
            } catch {
                // Non-fatal transcript mirror error; peer steering uses actor_steer directly.
            }
        }
    }

    @MainActor
    private func handleDeskDispatchFailure(_ message: String, prompt: String) {
        NSLog("xdive: desk event dispatch failed: %@", message)
        peerDispatchError = message
    }

    /// "Speak replies" goes on for somebody who never said whether they want it. True when it did.
    func hearsRepliesFromNowOn() -> Bool {
        guard defaults.object(forKey: "voiceOn") == nil else { return false }
        voiceOn = true
        return true
    }

    /// Syncs pure voice I/O settings to `POST /api/voice/settings` (`speech_rate`, `speak_replies`, `muted`).
    /// Zero `base_url`, zero `model`, zero `/api/coordinator`.
    /// When the service doesn't take it the person hears it, and `back` puts the old value back.
    func syncVoiceSettings(
        speakReplies: Bool? = nil,
        speechRate: Double? = nil,
        back: (@MainActor () -> Void)? = nil
    ) {
        var payload: [String: Any] = [:]
        if let speakReplies { payload["speak_replies"] = speakReplies }
        if let speechRate { payload["speech_rate"] = speechRate }
        guard reachesService || peerTransport != nil, !payload.isEmpty,
              let body = try? JSONSerialization.data(withJSONObject: payload, options: [])
        else { return }
        let endpoint = Self.decisionsEndpointURL(base: coordinatorDecisionsBaseURL, path: "api/voice/settings")
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let saves = speechRate == nil ? speakSaves : rateSaves
        Task { @MainActor [req] in
            saves.save(back: { back?() }) { [weak self] in
                guard let self else { return true }
                let answer = try? await performPeerHTTPRequest(req).1 as? HTTPURLResponse
                let isKept = answer.map { (200..<300).contains($0.statusCode) } == true
                voiceProblem = isKept ? nil : Self.notSaved
                return isKept
            }
        }
    }

    /// Reads pure voice I/O settings from `GET /api/voice/settings`.
    @MainActor
    func refreshVoiceSettings() async {
        guard reachesService || peerTransport != nil else { return }
        let endpoint = Self.decisionsEndpointURL(base: coordinatorDecisionsBaseURL, path: "api/voice/settings")
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 1.5
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await performPeerHTTPRequest(req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        // For what nobody has touched yet the service names a value of its own. Reading it turns nothing on here.
        let isTouched = { self.defaults.object(forKey: $0) != nil }
        if isTouched("voiceOn"), let speak = obj["speak_replies"] as? Bool, voiceOn != speak {
            voiceOn = speak
        }
        if isTouched("voiceRate"), let rate = obj["speech_rate"] as? Double {
            let clampedUI = min(1.0, max(0.0, (rate - 0.75) / 0.60))
            voiceRate = clampedUI
        }
    }

    // MARK: - Only the service

    /// Before the person agreed to what is sent, only the service runs, without a key, so that everybody at work has a cursor.
    /// No session opens: nothing is captured and nothing is sent. False: from now on it is as chosen.
    func serveOnly(_ only: Bool = true) {
        servesOnly = only
        if startsServiceAlone { startAlone() }
    }

    /// `again`: after it has ended. Then it has to say itself that it's there.
    private func startAlone(again: Bool = false) {
        ensureBrain(brainURL) { [weak self] outcome in
            guard let self else { return }
            if case .failed = outcome { answersAlone = false } else if !again { answersAlone = servesOnly }
            hearWhoIsHere()
        }
    }

    /// Never one that somebody runs themselves or that is on another computer.
    private var startsServiceAlone: Bool { servesOnly && autoStartBrain && BrainLaunch.localEndpoint(brainURL) != nil }
    /// When it was last started again, and how often in a row it ended within a minute of that.
    private var alone = (since: 0.0, ends: 0)

    /// Who is here and what they do, also without a session.
    func hearWhoIsHere() {
        guard decisionsTransport == nil else { return }
        startServiceActivityWebSocketIfNeeded()
        Task { @MainActor [weak self] in
            await self?.refreshActors()
            await self?.voiceStack.refresh()
        }
    }

    /// Keychain accounts read for the service we start: none while it only serves.
    var brainAccounts: [String] { servesOnly ? [] : keyAccountsForBrain }

    /// A session that captures nothing: plain gray frames, no input tap, no
    /// voice and no Keychain read, and nothing drawn on the screen (the self-test).
    static func withoutCapture(_ base: SessionConfig) -> SessionConfig {
        var cfg = base
        cfg.captureEnabled = false
        cfg.blankFrames = true
        cfg.inputTap = false
        cfg.flyToTargets = false
        cfg.speakLive = false
        return cfg
    }

    /// Optional hook invoked when a pending confirmation is approved from the popover CTA.
    var onApprovePending: (() -> Void)?

    /// Biometric Touch ID / device-owner gate used for sensitive `touch_id` confirmation tiers.
    var biometricGate: BiometricGate = BiometricGate()

    /// Whether the currently open confirmation requires Touch ID / device-owner step-up.
    var pendingApprovalRequiresBiometrics: Bool {
        overlay.model.confirm?.confirmationTier == .touchID
    }

    /// Approves the pending action after enforcing Touch ID / device-owner verification when
    /// `confirmationTier == .touchID`. Fails closed (returns `false`) if biometric verification is declined.
    @discardableResult
    func approvePendingActionWithBiometrics(source: BuddyModel.ConfirmSource = .click) async -> Bool {
        guard hasPendingApproval else { return false }
        let asked = overlay.model.confirm?.id, tier = overlay.model.confirm?.confirmationTier ?? .standard
        let summary = pendingApprovalSummary ?? "Sensitive action"
        let authorized = await biometricGate.authorize(tier: tier, summary: summary)
        guard authorized, overlay.model.confirm?.id == asked else { return false }  // another question may stand there by now
        return approvePendingAction(source: source)
    }

    /// Whether the active task or overlay currently awaits the user's explicit confirmation.
    var hasPendingApproval: Bool {
        if overlay.model.confirm != nil { return true }
        return current?.steps.contains(where: { $0.status == .waiting }) ?? false
    }

    /// Plain-language summary of the action currently awaiting the user's OK, if any.
    var pendingApprovalSummary: String? {
        if let asks = overlay.model.confirm {
            let summary = (asks.who == nil ? asks.summary : asks.words).trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty { return summary }
        }
        if let step = current?.steps.first(where: { $0.status == .waiting }) {
            let trimmed = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    /// Remaining confirmation countdown seconds (live overlay countdown when active, else configured `countdown`).
    func pendingApprovalCountdownSeconds(at now: Double = BuddyModel.now) -> Int {
        if let confirm = overlay.model.confirm {
            return max(1, Int(confirm.remaining(at: now).rounded(.up)))
        }
        return max(1, countdown)
    }

    /// Approves the currently pending action immediately from the popover card's primary CTA.
    /// Delegates to `overlay.model.answerConfirm(true, source:)` when a live brain confirmation is open
    /// (preserving settle-time and injected-input guards), and advances any `.waiting` step in `tasks`
    /// so both live runs and `--shot` / test fixtures respond cleanly.
    @discardableResult
    func approvePendingAction(source: BuddyModel.ConfirmSource = .click) -> Bool {
        guard hasPendingApproval else { return false }
        if overlay.model.confirm != nil {
            overlay.model.answerConfirm(true, source: source)
            if overlay.model.confirm != nil { return false }
        }
        if let idx = tasks.firstIndex(where: { $0.state == "active" }) {
            for sIdx in tasks[idx].steps.indices where tasks[idx].steps[sIdx].status == .waiting {
                tasks[idx].steps[sIdx].status = .active
            }
        }
        if label == .waiting {
            label = .working
        }
        onApprovePending?()
        return true
    }

    func stop() {
        DirectPlaneRuntime.shared.revokeAllLeases(resetRound: false)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.overlay.model.clearInk()
                self.overlay.marks.clearAll()
            }
        }
        stopProfileRecording.send()
        Moments.appStops(self)
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        heardVoiceActive = false
        liveVoicePartialText = ""
        if let session { session.userStop() } else { stopSpeakingNow() }
    }

    /// Whoever speaks is quiet at once, and an answer on its way isn't said.
    func stopSpeakingNow() {
        Task { _ = await fireTrigger(modality: "", key: "", action: "stop_speaking") }
    }

    /// Mutes or unmutes YOUR microphone input independently of AI voice & sound effects output.
    func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
        listeningOff = muted
        session?.setMicPaused(muted)
        startIfAlwaysListening()
        if muted {
            overlay.model.setMicLevel(0)
            overlay.model.setMicBands(Array(repeating: 0.0, count: AudioSignalMeter.bandCount))
        }
    }

    /// A gesture or an AI closed the microphone. Where they have set words that open it again, this Mac alone goes on listening for those. When
    /// they mute it themselves, nothing listens.
    @MainActor func pauseMic() {
        guard let session, !isMicMuted, !profileTriggers.resumePhrases.isEmpty else { return setMicMuted(true) }
        session.setMicPaused(true)
    }

    /// They muted it, or a gesture or an AI closed it. One press opens it, whoever it was.
    var isMicOff: Bool { isMicMuted || listeningOff }

    func toggleMicMute() {
        setMicMuted(!isMicOff)
    }

    private var voiceVolumeSync: Task<Void, Never>?

    /// Tells the service how loud every voice is, and each agent's own. The last of a drag's many values wins.
    func syncVoiceVolume() {
        let payload: [String: Any] = [
            "op": "voice_volume_set",
            "volume": effectiveVoiceGain,
            "actors": ActorAudioPreferencesStore.shared.levelsByActorID.mapValues(\.effectiveVoiceGain),
        ]
        voiceVolumeSync?.cancel()
        voiceVolumeSync = Task { [controlSocketPath, controlSocketSend] in
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            _ = try? await controlSocketSend(controlSocketPath, payload, 2.0)
        }
    }

    /// Applies updated per-agent Voice + Sound Effects mixer settings from the Agent hover card.
    func applyActorAudioLevels(_ levels: ActorAudioLevels, for actor: ActorSeen) {
        let key = actor.id
        let wantsVoiceMuted = levels.isVoiceEffectivelyMuted
        let wasMuted = mutedActorIDs.contains(key) || mutedActorIDs.contains(actor.name.lowercased())
        if wantsVoiceMuted != wasMuted {
            if wantsVoiceMuted {
                mutedActorIDs.insert(key)
            } else {
                mutedActorIDs.remove(key)
                mutedActorIDs.remove(actor.name.lowercased())
            }
            syncMute(wantsVoiceMuted, for: actor)
        }
        syncVoiceVolume()
    }

    // MARK: - Microphone audio arrival

    /// Starts the watchdog for one capture run and wires the mic callbacks to
    /// that run's generation, so a late callback from an earlier run is ignored.
    private func beginAudioCapture(requiresLive: Bool) {
        audioWarningShowing = false
        audioWatchLock.lock()
        audioGeneration &+= 1
        let gen = audioGeneration
        audioWatch.start(now: audioClock())
        audioWatchLock.unlock()
        mic.onLevel = { [weak self] lv in
            let apply = { [weak self] in
                guard let self else { return }
                self.audioWatchLock.lock()
                let current = self.audioGeneration
                self.audioWatchLock.unlock()
                guard current == gen else { return }
                if self.isMicMuted || self.listeningOff {
                    self.overlay.model.setMicLevel(0)
                    return
                }
                self.overlay.model.setMicLevel(lv)
                self.evaluateHandsFreeEndpoint(level: lv, at: self.audioClock())
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        mic.onBands = { [weak self] bands in
            let apply = { [weak self] in
                guard let self else { return }
                self.audioWatchLock.lock()
                let current = self.audioGeneration
                self.audioWatchLock.unlock()
                guard current == gen else { return }
                if self.isMicMuted || self.listeningOff {
                    self.overlay.model.setMicBands(Array(repeating: 0.0, count: AudioSignalMeter.bandCount))
                    return
                }
                self.overlay.model.setMicBands(bands)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        mic.onVqeBackendChanged = { [weak self] backend in
            let apply: () -> Void = { [weak self] in
                self?.session?.updateVqeBackend(backend)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        mic.onChunk = { [weak self] c in
            guard let self else { return }
            self.audioWatchLock.lock()
            let current = self.audioGeneration
            self.audioWatchLock.unlock()
            guard current == gen else { return }
            self.noteAudio(gen, at: self.audioClock())  // a muted microphone still works: never a stall
            if self.isMicMuted { return }
            if requiresLive && !self.live { return }
            // Take the destination and keep a sample in the same generation. A late
            // callback can never append to the next capture or use its new session.
            self.audioWatchLock.lock()
            guard self.audioGeneration == gen else { self.audioWatchLock.unlock(); return }
            let destination = self.status == .connected ? self.session : nil
            self.audioSeq &+= 1
            let seq = self.audioSeq
            if !self.listeningOff { self.recovery.append(c) }
            self.audioWatchLock.unlock()
            destination?.sendAudio(c, seq: seq)
        }
        stopAudioWatch?()
        stopAudioWatch = startAudioWatch { [weak self] in self?.checkMicrophoneAudio() }
    }

    /// Opens the microphone for the capture `beginAudioCapture` just set up. Voice processing can take
    /// 3 s to open, so the stall watch counts from when it has opened, not from the click.
    private func openMicrophone(_ completion: @escaping @Sendable (Error?) -> Void) {
        audioWatchLock.lock()
        let gen = audioGeneration
        audioWatchLock.unlock()
        micOpeningSince = audioClock()
        Task { @MainActor [speech] in speech.bring() }
        mic.startAsync { [weak self] error in
            if let self {
                self.audioWatchLock.lock()
                let current = self.audioGeneration == gen
                if current, error == nil { self.audioWatch.start(now: self.audioClock()) }
                self.audioWatchLock.unlock()
                if current { self.micOpeningSince = nil }
            }
            completion(error)
        }
    }
    private var micOpeningSince: TimeInterval?

    private func endAudioCapture() {
        micOpeningSince = nil
        stopAudioWatch?()
        stopAudioWatch = nil
        audioWarningShowing = false
        handsFreeEndpointTracker.reset()
        audioWatchLock.lock()
        audioGeneration &+= 1
        audioWatch.stop()
        audioWatchLock.unlock()
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
    }

    /// True when the active mic session should auto-endpoint utterances on pause without manual Send.
    /// Explicitly disabled during `.turnDictate` so silence pauses NEVER chop dictation prematurely, and during `.turnTalk`,
    /// where the service hears whether a thought is over.
    var isHandsFreeAutoEndpointActive: Bool {
        guard voiceCaptureMode != .turnDictate, voiceCaptureMode != .turnTalk, !listeningOff else { return false }
        return live || (listening && (handsFree || talkMode.end_on_silence_ms != nil))
    }

    func evaluateHandsFreeEndpoint(level: Double, at now: TimeInterval) {
        guard isHandsFreeAutoEndpointActive else { return }
        if handsFreeEndpointTracker.sample(level: level, now: now) {
            triggerHandsFreeAutoEndpoint()
        }
    }

    func evaluateHandsFreeEndpointTick(at now: TimeInterval) {
        guard isHandsFreeAutoEndpointActive else { return }
        if handsFreeEndpointTracker.tick(now: now) {
            triggerHandsFreeAutoEndpoint()
        }
    }

    private func triggerHandsFreeAutoEndpoint() {
        if let hook = onHandsFreeAutoEndpoint {
            hook()
            return
        }
        guard let session, status == .connected, !session.micPaused else { return }
        session.resumeInput()
        session.endAudio()
        triggerSoundCue(.voiceSent)
        if overlay.model.state == .listening {
            overlay.model.set(state: .thinking)
        }
    }

    private func noteAudio(_ gen: Int, at t: TimeInterval) {
        audioWatchLock.lock()
        let recovered = gen == audioGeneration ? audioWatch.pcm(now: t) : false
        audioWatchLock.unlock()
        guard recovered else { return }
        if Thread.isMainThread {
            clearAudioWarning()
        } else {
            DispatchQueue.main.async { [weak self] in self?.clearAudioWarning() }
        }
    }

    /// The pill may show the warning, or Idle once the overlay's 4 s error
    /// reset ran, or Listening: in any of these the mic is the news.
    /// Never over a pending confirmation (leaving Waiting answers it no) or
    /// the agent's own Thinking or Working.
    private var pillShowsMicState: Bool {
        let m = overlay.model
        return m.state == .idle || m.state == .listening || (m.state == .error && m.labelText == Self.noAudioWarning)
    }

    private func clearAudioWarning() {
        guard audioWarningShowing else { return }
        audioWarningShowing = false
        if listening || live, pillShowsMicState {
            overlay.model.set(state: .listening)
        }
    }

    /// No PCM for this long (the warning came at `MicrophoneAudioWatch`'s
    /// 2 s, then 10 s more): the capture is stopped, with a clear message.
    static let micStopAfter: TimeInterval = MicrophoneAudioWatch.defaultTimeout + 10
    static let liveMicStopped = "Microphone stopped: Live is off"
    static let talkMicStopped = "Microphone stopped: no sound"

    /// Called while capture is active: warns once no PCM arrived for the
    /// watchdog's timeout, keeps the warning on the pill while the stall goes
    /// on (the overlay clears errors after 4 s), and after `micStopAfter`
    /// without PCM stops: Live ends, push to talk stops listening. Quiet
    /// audio still delivers PCM, so it stays healthy.
    func checkMicrophoneAudio() {
        guard listening || live else { return }
        let now = audioClock()
        if let since = micOpeningSince, now - since < Self.micStopAfter { return }  // still opening
        audioWatchLock.lock()
        let stalled = audioWatch.check(now: now)
        let stalledFor = audioWatch.stalledFor(now: now)
        audioWatchLock.unlock()
        if let stalledFor, stalledFor >= Self.micStopAfter {
            if live {
                endLive(notify: true)
                overlay.model.showError(Self.liveMicStopped)
                sayLiveStopped("No sound came from the microphone, so xdive stopped listening.")
            } else {
                stopListening()
                overlay.model.showError(Self.talkMicStopped)
                microphoneMayWorkAgain()  // hands-free opens it again at once, on the microphone the Mac has now
            }
            return
        }
        // The first warning too waits for a free pill: over Waiting it would
        // answer the pending confirmation no. Once the pill is free, the next
        // check shows it (audioWarningShowing is set either way).
        if stalled {
            audioWarningShowing = true
            mic.restartAsync { _ in }  // still silent at `micStopAfter`: the branch above ends it and says so
        }
        if audioWarningShowing, stalledFor != nil, pillShowsMicState, overlay.model.labelText != Self.noAudioWarning {
            overlay.model.showError(Self.noAudioWarning)
        }
        evaluateHandsFreeEndpointTick(at: now)
    }

    // MARK: - Live

    /// Monotonic token guarding async `mic.startAsync` / `mic.stopAsync` transitions against rapid clicks.
    private var audioTransitionGeneration: UInt64 = 0

    /// A press on one AI in the list opens the microphone now.
    var aPressOpensTheMicrophone: Bool {
        !live && !listening && voiceCaptureMode != .turnDictate && !isMicMuted && !listeningOff && status == .connected && !isReplayedInput() && !stayedClosed
    }
    /// The last press on an AI didn't open it, so the next one lets them go.
    private var stayedClosed = false

    /// The person pressed on somebody in the list, and these are chosen now. One AI: the microphone opens, and they can talk.
    /// An explicit People row can open voice for a group, too.
    func talk(with ids: [String], pressedAFace: Bool = true, opensForGroup: Bool = false) {
        whoGotIt = nil
        guard voiceCaptureMode != .turnDictate else { return }  // a message being dictated goes on
        if ids.isEmpty { stayedClosed = false }
        if ids.isEmpty, voiceCaptureMode.isLive {
            closedByHand()
            return stopTalking(keepsLastWords: true)
        }
        guard pressedAFace, ids.count == 1 || (opensForGroup && !ids.isEmpty) else { return }
        liveVoicePartialText = ""
        // Whoever turned it off turns it on again. A click on an AI doesn't.
        guard !isMicMuted, !listeningOff else { return peerDispatchError = Self.turnedOff }
        peerDispatchError = nil
        guard !live else { return }
        let before = listening && handsFree
        setLive(true)
        stayedClosed = !live
        if live { listenedBeforeTheClick = before }
    }

    /// The microphone is open, and whoever they mean hears what they say.
    var isHeard: Bool { (live || listening) && !isClosed && voiceCaptureMode != .turnDictate && !getsReadyToHear && hearsSoon == nil && status == .connected && !audioWarningShowing }
    /// Muted, or listening is paused: nothing they say leaves the app.
    private var isClosed: Bool { isMicMuted || session?.micPaused == true }

    /// Who hears them stands on the screen for as long as the microphone is open, whatever else they have hidden. While they draw with it closed,
    /// it says that nobody does, before they have said a whole sentence to somebody.
    var hearingChanged: () -> Void = {}
    @MainActor func showWhoHears() {
        let next = whoHearsNow
        if let id = hearsTrouble?.actorID, next?.isOpen != true || next?.who != [id] { hearsTrouble = nil }
        if next?.isOpen != true { cancelDeliveryWatchdog() }
        if overlay.model.hears != next {
            if next?.isOpen != true { clearSpeech() }
            overlay.model.hears = next
        }
        hearingChanged()
        // Up to 3 hearers stay where they can be seen; more than 3 or while drawing shows no cursor wave.
        overlay.cursors.hear = !overlay.model.isPenOut ? next.flatMap { (1 ... 3).contains($0.who.count) ? $0.who : nil } ?? [] : []
        overlay.syncHearsPlace()
    }

    @MainActor private var whoHearsNow: BuddyModel.Hears? {
        guard isHeardInRoom else { return whoHearsHere }
        // They may talk with a friend and with their AIs at the same time.
        guard let here = whoHearsHere, here.isOpen else { return .init(words: "The room hears you") }
        return .init(who: here.who, words: "The room hears you. \(here.words)", reach: here.reach)
    }

    @MainActor private var chosenHearers: [ActorSeen] {
        let here = hereByKey, keys = aiList.listening.isEmpty ? aiList.hearers(among: Set(here.map(\.key))) : aiList.listening
        let awake = here.filter { $0.actor.rests != true }, chats = awake.filter { $0.actor.harnessKind != "stream" }, isLive = voiceCaptureMode == .liveDuplex
        let anybody = aiList.whoHears != .everybody ? [] : isLive ? awake : chats.count == 1 ? chats : []
        return (keys.isEmpty ? anybody : here.filter { keys.contains($0.key) }).map(\.actor)
    }

    @MainActor private var whoHearsHere: BuddyModel.Hears? {
        guard voiceCaptureMode != .turnDictate else { return listening && question.isRecorded && !isClosed ? .init(words: "xDive hears you") : nil }
        let who = chosenHearers, single = who.count == 1 ? who[0] : nil
        guard live || listening, !isClosed else {
            guard overlay.model.isPenOut || closedByItself || live || listening && !handsFree else { return nil }
            return .init(who: !overlay.model.isPenOut ? single.map { [$0.id] } ?? [] : [], words: "Nobody hears you", isOpen: false)
        }
        let unreachable: Bool = if case .unreachable = status { true } else { audioWarningShowing }
        if unreachable { return .init(who: single.map { [$0.id] } ?? [], words: single.map { "\(ActiveActors.shortName(for: $0.name)) isn't answering" } ?? "Not answering", reach: .noAnswer) }
        guard isHeard else {
            // On the cursor there is room for how far the download is, not for a whole sentence.
            let far = hearsSoon.flatMap { $0.contains(" MB") ? $0.replacingOccurrences(of: " to hear you", with: "").replacingOccurrences(of: ". Or type…", with: "") : nil }
            return .init(who: who.map(\.id), words: hearsSoon ?? "One moment…", reach: hearsSoon == nil ? .soon : .later, onCursor: far)
        }
        if let one = single {
            let short = ActiveActors.shortName(for: one.name)
            let trouble: BuddyModel.Hears.Reach? = one.canHear == false && one.rests != true
                ? (one.atWork == true || one.activity?.isWorking == true ? .busy : .noAnswer)
                : hearsTrouble.flatMap { $0.actorID == one.id ? $0.reach : nil }
            if let trouble { return .init(who: [one.id], words: trouble == .busy ? "\(short) is busy" : "\(short) isn't answering", reach: trouble) }
        }
        if let words = ActiveActors.hearYou(who.map(\.name)) { return .init(who: who.map(\.id), words: words) }
        return .init(words: voiceCaptureMode == .liveDuplex || hereByKey.isEmpty ? "xDive hears you" : "Say a name")
    }

    private static func isBusyMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("busy") || lower.contains("can't wake") || lower.contains("next time it listens")
    }

    @MainActor private func cancelDeliveryWatchdog() { deliveryWatchdog?.cancel(); deliveryWatchdog = nil; pendingVoiceTurn = nil }
    @MainActor private func clearHearsTrouble() { guard hearsTrouble != nil else { return }; hearsTrouble = nil; showWhoHears() }

    @MainActor private func expectDelivery(words: String, speaker: LiveTranscript.Speaker?) {
        cancelDeliveryWatchdog()
        guard isHeard, let hears = whoHearsHere, hears.isOpen, !hears.who.isEmpty else { return }  // xDive takes its time to think
        pendingVoiceTurn = (words, speaker, speakerFace(speaker?.name), hears.who.count == 1 ? hears.who[0] : nil)
        let timeout = hearsAnswerTimeout
        deliveryWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, let turn = self.pendingVoiceTurn else { return }
            (self.pendingVoiceTurn, self.deliveryWatchdog) = (nil, nil)
            let target = turn.listenerID.flatMap { id in self.actors.first { $0.id == id } }
            let busy = target?.atWork == true || target?.activity?.isWorking == true
            self.hearsTrouble = turn.listenerID.map { ($0, busy ? .busy : .noAnswer) }
            let missed = target.map { ActiveActors.shortName(for: $0.name) }.map { busy ? "\($0) is busy and didn't get it." : "\($0) didn't answer." } ?? "Nobody got it."
            self.showSpeech(.init(words: turn.words, speaker: turn.speaker, face: turn.face, missed: missed))
            self.showWhoHears()
        }
    }

    @MainActor private func recordMissedDelivery(problem: String, fallbackWords: String?) {
        let listenerID = chosenHearers.count == 1 ? chosenHearers[0].id : pendingVoiceTurn?.listenerID
        if let listenerID { hearsTrouble = (listenerID, Self.isBusyMessage(problem) ? .busy : .noAnswer) }
        let words = pendingVoiceTurn?.words ?? overlay.model.spoken?.words ?? fallbackWords ?? ""
        let face = pendingVoiceTurn?.face ?? overlay.model.spoken?.face ?? speakerFace(activeSpeakerName)
        showSpeech(.init(words: words, speaker: pendingVoiceTurn?.speaker, face: face, missed: problem))
        showWhoHears()
    }

    /// The person took the pen out. Showing and saying is one thing: they can talk while they draw, and the screen says who hears them. Not when
    /// they closed it the last time they drew, not when they turned it off, and not while another program has a microphone: that may be a call.
    func tookThePenOut() {
        guard !live, !listening, voiceCaptureMode == .idle, !isMicMuted, !listeningOff, !staysClosedAtThePen, !isReplayedInput(), disclosureAccepted,
              currentPermissions().microphone == .allowed, !microphoneIsTaken() else { return }
        setLive(true)
        talksWithThePen = live
    }

    /// Whoever has it listen all the time never ends what is kept for a break in the line. So it begins anew here, and brings back nothing that was heard.
    private func whatTheySaidArrived() {
        if listening, handsFree, voiceCaptureMode != .turnDictate { recovery.begin() }
    }

    /// They talked to each other. The panel showed it while they did, and nothing of it stays.
    private func forgetWhatWasForNobody() {
        // An empty final follows a rejected turn. Its private notice still gets its five seconds.
        if overlay.model.spoken?.notice == nil { clearSpeech() }
        if takesTurns, lastWords != .none { lastWords = .heard }
        (lastHeardUtterance, liveVoicePartialText) = (nil, "")
        handsFreeEndpointTracker.noteServiceEndpointed()
    }

    private func putThePenAway() {
        guard talksWithThePen else { return }
        // Who may get their words can still be a question on the screen: whoever says yes to it later isn't drawing any more.
        (talksWithThePen, wantsLive) = (false, false)
        if live { stopTalking(keepsLastWords: true) }
    }

    /// They closed it themselves, with whichever button. While they draw, that holds for the next time they draw, too.
    private func closedByHand() {
        if overlay.model.isPenOut { (staysClosedAtThePen, talksWithThePen) = (true, false) }
    }

    /// "Turn it on", beside the line that says it is off: whoever is chosen hears them now.
    func turnMicrophoneOn() {
        guard !live else { return setMicMuted(false) }
        isMicMuted = false
        setLive(true)
    }

    private func forgetTurnedOff() {
        if !isMicMuted, !listeningOff, peerDispatchError == Self.turnedOff { peerDispatchError = nil }
    }

    /// The first letter in the empty message box. Whoever clicked somebody and has said nothing yet wanted to write.
    func startsToWrite() {
        whoGotIt = nil
        guard voiceCaptureMode == .turnTalk, listenedBeforeTheClick != nil, !somethingWasSaid else { return }
        stopTalking(keepsLastWords: false)
    }

    /// Everything is as it was before the click: whoever always listens goes on.
    private func stopTalking(keepsLastWords: Bool) {
        let listened = listenedBeforeTheClick == true
        endLive(notify: true, keepsLastWords: keepsLastWords)
        if listened, !listeningOff { startListening() }
    }

    /// Somebody talks in turns, or did until a moment ago and their last words are still on their way.
    private var takesTurns: Bool { voiceCaptureMode == .turnTalk || lastWords == .sent || lastWords == .ended }

    private func clearWhoGotIt(after seconds: Double, if stillHolds: @escaping () -> Bool) {
        let line = whoGotIt
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.whoGotIt == line, stillHolds() { self?.whoGotIt = nil }
        }
    }

    private func showWhoGotIt(_ ids: [String], words: String) {
        let names = ids.compactMap { id in actors.first { $0.id == id || $0.canonicalKey == id }.map { ActiveActors.shortName(for: $0.name) } }
        let who = names.count == ids.count && ids.count < 3 ? names.joined(separator: " and ") : ids.count == 1 ? "One AI" : "\(ids.count) AIs"
        whoGotIt = "\(who) got it: \(words)"
        // Once Live is off, the message box says again after a moment whom you write to.
        if voiceCaptureMode != .turnTalk { clearWhoGotIt(after: 6) { [weak self] in self?.voiceCaptureMode != .turnTalk } }
    }

    /// Live stopped by itself or never started: that sounds, and one sentence says why in the panel, where they're looking.
    /// They and their AIs haven't said anything to each other for a while, whatever else is heard in the room. While they draw it goes on: it closes with
    /// the pen.
    private func nobodyTalkedForAWhile() {
        guard !overlay.model.isPenOut else { return }
        endLive(notify: true, keepsLastWords: false)
        triggerSoundCue(.agentError)
        sayNobodyHears()
    }
    private func sayNobodyHears() {
        closedByItself = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.closedByItself = false }
    }
    /// For whoever was about to go on: the screen says that nobody hears them any more, and has the button.
    @Published private var closedByItself = false

    private func sayLiveStopped(_ why: String?, sounds: Bool = true) {
        if let why { peerDispatchError = why }
        if sounds { triggerSoundCue(.agentError) }
    }

    private func sayWhichPermission() {
        guard let problem = permissionShown else { return }
        let settings = "in System Settings, under Privacy & Security."
        switch problem.id {
        case "microphone" where currentPermissions().microphone == .restricted:
            permissionLine = "xdive can't hear you, because the microphone is blocked on this Mac."
        case "microphone": permissionLine = "xdive can't hear you until you turn on its microphone \(settings)"
        case "screen-recording": permissionLine = "xdive can't listen until you turn on Screen Recording for it \(settings)"
        default: permissionLine = "xdive can't listen until you turn on \(ControlPermission.name()) for it \(settings)"
        }
        peerDispatchError = permissionLine
    }

    /// Live on: the mic streams continuously to the live model, which watches
    /// the screen and acts through the same safety gate and modes.
    private func replyToLive(_ id: String, _ status: String) {
        sendSessionEnvelope("live.reply", data: .object(["request_id": .string(id), "status": .string(status)]))
    }

    private func askForLive(_ id: String, who: String, targeted: Bool, dictate: Bool, on s: ClientSession) {
        let generation = audioTransitionGeneration, audience = whoHears, disclosure = disclosureText
        let valid = { [weak self, weak s] in
            guard let self, let s, self.session === s, s.canRequestLive, self.status == .connected,
                  !self.isMicOff, !self.isBehindTheLock, !self.live, !self.listening, !self.isHeardInRoom,
                  self.voiceCaptureMode == .idle, self.audioTransitionGeneration == generation,
                  self.disclosureAccepted, self.disclosureText == disclosure, self.whoHears == audience,
                  targeted == (audience != .everybody) else { return false }
            return self.checkReadiness(for: dictate ? .heard : self.howTheyTalk) == nil
        }
        guard valid(), requestedLive == nil, overlay.model.confirm == nil else {
            return replyToLive(id, isMicOff || s.micPaused ? "muted" : "unavailable")
        }
        let voice = brainGoesTo["voice"] ?? "this Mac"
        let question = dictate ? "Start dictating a draft for \(who)? You choose whether to send it." : targeted ? "Start Live with \(who)? Your microphone will send sound to \(voice)." :
            "Start Live for \(who)? Your microphone will send sound to \(voice). Your audience stays set to everyone."
        overlay.model.requestConfirm(id: id, summary: question, countdown: 15, who: who, patience: 15) { [weak self, weak s] yes in
            guard let self, let s, self.session === s else { return }
            guard yes == true, valid() else { return self.replyToLive(id, "declined") }
            self.requestedLive = (id, dictate, valid)
            if dictate { self.sendSessionEnvelope("dictation.start", data: .object(["request_id": .string(id)])) }
            else { s.startLive(provider: self.liveAdapter, requestID: id) }
        }
    }

    func setLive(_ on: Bool) {
        if let pending = requestedLive {
            requestedLive = nil
            replyToLive(pending.id, "stopped")
            session?.stopLive()
        }
        setLive(on, connectedRequest: nil)
    }

    private func setLive(_ on: Bool, connectedRequest request: String?) {
        liveWaitsSince = nil
        if !on {
            closedByHand()
            wantsLive = false
            endLive(notify: true)
            if handsFree { listeningOff = true }  // until they press the key again, and it listens the same way as before
            if listening && voiceCaptureMode != .turnDictate { stopListening() }
            voiceCaptureMode = .idle
            return
        }
        guard !isBehindTheLock else { return }
        if voiceCaptureMode == .turnDictate {
            cancelTurnDictation()
        }
        if overlay.model.isPenOut { staysClosedAtThePen = false }
        if live {
            if !voiceCaptureMode.isLive { voiceCaptureMode = .turnTalk }
            return
        }
        // Decoupled transport: when local STT is active (e.g. parakeet:v3), Live runs local
        // `cascaded_duplex` (EarlybirdStream + hands-free silence_vad) without streaming mic audio to cloud.
        let localCascaded = voiceStaysLocal
        guard disclosureAccepted else {
            wantsLive = true
            return askForDisclosure()
        }
        if stoppedByPermission(howTheyTalk) { return sayWhichPermission() }
        if request == nil {
            listeningOff = false
            if hearsRepliesFromNowOn() { syncVoiceSettings(speakReplies: true) }
            if session?.micPaused == true { session?.setMicPaused(false) }
            session?.resumeInput()
        }
        if listening { stopListening(sounds: false) }  // nothing was sent, another way of listening begins
        somethingWasSaid = false
        whoGotIt = nil
        handsFreeEndpointTracker.reset()
        mic.deviceID = chosenMicrophone
        if status != .connected {
            recovery.begin()
        }
        beginAudioCapture(requiresLive: true)
        audioTransitionGeneration &+= 1
        let gen = audioTransitionGeneration
        // Flip UI state immediately (0 ms) so clicking Talk feels instant; Core Audio / VPIO
        // setup runs off the main thread on `MicStreamer.engineQueue`.
        live = true
        voiceCaptureMode = .turnTalk  // until the service says which kind it is
        liveDetail = localCascaded ? "Cascaded Duplex" : "Starting"
        overlay.model.set(state: .listening)
        if let session, status == .connected {
            sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("live")]))
            if request == nil { session.startLive(provider: liveAdapter) }
        } else if status != .connecting {
            connect()
        }
        guard audioTransitionGeneration == gen else { return }  // no service, and it said so: the microphone stays shut
        openMicrophone { [weak self] error in
            guard let self else { return }
            guard self.audioTransitionGeneration == gen, self.live else { return }
            if error != nil {
                self.live = false
                if self.voiceCaptureMode.isLive {
                    self.voiceCaptureMode = .idle
                }
                self.listenedBeforeTheClick = nil
                self.liveDetail = nil
                self.endAudioCapture()
                self.sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("idle")]))
                self.session?.stopLive()
                self.overlay.model.showError("Microphone unavailable")
                self.stayedClosed = true
                self.sayLiveStopped("The microphone didn't open, so nobody can hear you.")
                return
            }
            if let request { self.replyToLive(request, "ready") }
            self.session?.updateVqeBackend(self.mic.vqeBackend)
        }
    }

    /// Starts lossless single-turn dictation (`VoiceCaptureMode.turnDictate`) from the composer Mic button.
    /// Disables silence auto-endpointing so the user can pause freely and finishes only on explicit Done or Send.
    func startTurnDictation() { startTurnDictation(request: nil) }

    private func startTurnDictation(request: String?) {
        guard !isBehindTheLock else { return }
        guard disclosureAccepted else { return askForDisclosure() }  // first, so nothing is heard without the yes
        stopSpeakingNow()
        if live {
            endLive(notify: true, keepsLastWords: false)
        }
        if listening && voiceCaptureMode != .turnDictate {
            cancelListening()
        }
        if stoppedByPermission(.heard) { return }
        if request == nil {
            let off = listeningOff
            listeningOff = false
            if session?.micPaused == true { session?.setMicPaused(false) }
            listeningOff = off
            session?.resumeInput()
        }
        handsFreeEndpointTracker.reset()
        (dictationAutoSendRequested, leftDictating, waitsForWords, dictationFinalEvent) = (false, false, false, nil)
        dictationDraftText = ""
        liveVoicePartialText = ""
        voiceCaptureMode = .turnDictate
        requestedDraft = request
        sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("turn_dictate")]))
        mic.deviceID = chosenMicrophone
        if status != .connected && session == nil {
            connect()
        }
        recovery.begin(dictation: true)
        beginAudioCapture(requiresLive: false)
        audioTransitionGeneration &+= 1
        let gen = audioTransitionGeneration
        listening = true
        overlay.model.set(state: .listening)
        openMicrophone { [weak self] error in
            guard let self else { return }
            guard self.audioTransitionGeneration == gen, self.voiceCaptureMode == .turnDictate else { return }
            if error != nil {
                self.endAudioCapture()
                self.listening = false
                self.voiceCaptureMode = .idle
                self.overlay.model.showError("Microphone unavailable")
                return
            }
            if let request { self.replyToLive(request, "dictating") }
            self.session?.updateVqeBackend(self.mic.vqeBackend)
        }
    }

    /// Finishes `.turnDictate` cleanly: sends `input.audio.end { mode: "turn_dictate", auto_send }`,
    /// closes the mic, and keeps the transcript in `inlineChatDraft` (`autoSend: false`) or sends it (`autoSend: true`).
    func finishTurnDictation(autoSend: Bool) {
        guard voiceCaptureMode == .turnDictate || listening else { return }
        audioTransitionGeneration &+= 1
        dictationAutoSendRequested = autoSend
        waitsForWords = !autoSend && voiceCaptureMode == .turnDictate && !question.isRecorded
        dictations += 1
        let this = dictations
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in  // nothing was said, or nothing understood
            if self?.dictations == this { self?.waitsForWords = false }
        }
        mic.stopAsync()
        endAudioCapture()
        listening = false
        voiceCaptureMode = .idle
        handsFreeEndpointTracker.reset()
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
        overlay.model.set(state: autoSend ? .thinking : .idle)
        if session != nil, status == .connected {
            endDictationAudio()
        } else {
            recovery.end()  // its words go to the next brain (replayUtterance)
            if status != .connecting { connect() }
        }
    }

    private func endDictationAudio() {
        sendSessionEnvelope(
            EventType.inputAudioEnd,
            data: .object([
                "mode": .string("turn_dictate"),
                "auto_send": .bool(dictationAutoSendRequested),
            ])
        )
        recovery.finish()
    }

    /// Aborts `.turnDictate` without dispatching any turn (`input.audio.cancel`).
    func cancelTurnDictation() {
        audioTransitionGeneration &+= 1
        (dictationAutoSendRequested, waitsForWords) = (false, false)
        handsFreeEndpointTracker.reset()
        liveVoicePartialText = ""
        if listening {
            mic.stopAsync()
            endAudioCapture()
            listening = false
        }
        voiceCaptureMode = .idle
        recovery.finish()
        sendSessionEnvelope(
            "input.audio.cancel",
            data: .object(["mode": .string("turn_dictate")])
        )
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
        overlay.model.set(state: .idle)
    }

    /// Starts Live / Hands-Free voice directly from Coordinator Desk so speaking and pausing
    /// automatically endpoints via VAD, transcribes via Parakeet, and sends to the Coordinator
    /// without requiring any manual Send click.
    func startDeskHandsFreeVoice() {
        stopSpeakingNow()
        if session?.micPaused == true {
            session?.setMicPaused(false)
        }
        session?.resumeInput()
        if live || listening {
            overlay.model.set(state: .listening)
            return
        }
        if voiceStaysLocal {
            setLive(true)
        } else if !handsFree {
            setHandsFree(true)
        } else {
            startListening()
        }
    }

    /// Stops voice from Coordinator Desk cleanly across BOTH Live and Listening states,
    /// flushing any spoken utterance in progress so nothing the user just said is lost.
    func stopDeskVoice() {
        closedByHand()
        if handsFree, live || listening { listeningOff = true }  // as in setLive(false)
        if live {
            if handsFreeEndpointTracker.hasPendingSpeech, let session, status == .connected {
                session.endAudio()
            }
            handsFreeEndpointTracker.reset()
            endLive(notify: true)
            if listening {
                closeMicrophone()
            }
        } else if listening {
            stopListening()
        }
    }

    /// Cancels voice from Coordinator Desk without sending a partial utterance.
    func cancelDeskVoice() {
        closedByHand()
        handsFreeEndpointTracker.reset()
        liveVoicePartialText = ""
        if live {
            endLive(notify: true, keepsLastWords: false)
            if listening {
                cancelListening()
            }
        } else if listening {
            cancelListening()
        }
    }

    /// Persists user-dragged menu-bar popover dimensions (clamped to `PopoverView` bounds).
    func setPopoverCustomSize(width: CGFloat?, height: CGFloat?) {
        let clampedW = width.map { PopoverView.clampedWidth($0) }
        let clampedH = height.map { PopoverView.clampedHeight($0) }
        if popoverCustomWidth != clampedW {
            popoverCustomWidth = clampedW
        }
        if popoverCustomHeight != clampedH {
            popoverCustomHeight = clampedH
        }
        if let clampedW {
            defaults.set(Double(clampedW), forKey: Self.popoverCustomWidthKey)
        } else {
            defaults.removeObject(forKey: Self.popoverCustomWidthKey)
        }
        if let clampedH {
            defaults.set(Double(clampedH), forKey: Self.popoverCustomHeightKey)
        } else {
            defaults.removeObject(forKey: Self.popoverCustomHeightKey)
        }
    }

    /// Restores the menu-bar popover to default auto-sized dimensions.
    func resetPopoverCustomSize() {
        setPopoverCustomSize(width: nil, height: nil)
    }

    /// The talk mode keeps the microphone open between utterances (no key needed).
    var handsFree: Bool { talkMode.keeps_listening == true }
    /// Hands-free on: the first hands-free row that answers everything; off: the first row the talk key starts.
    /// Ensures the microphone actively opens (with live `mic.onLevel` metering) even when the talk mode
    /// was already set to a hands-free row (e.g. after Stop or reconnect).
    /// Ensures the microphone actively opens (with live `mic.onLevel` + `mic.onBands` metering)
    /// when hands-free always-listening mode is active and connected (never overriding explicit pause).
    func ensureHandsFreeMicActive() {
        guard handsFree, status == .connected, !listening, !live, !listeningOff else { return }
        startListening()
    }

    func setHandsFree(_ on: Bool) {
        let row = on ? talkModes.first { $0.keeps_listening == true && $0.addressed_only != true }
                     : (talkModes.first { $0.starts.contains(.keyDown) && $0.keeps_listening != true }
                        ?? talkModes.first { $0.keeps_listening != true })
        if let row { companion.talkMode = row.id }
        if on {
            if !listening {
                if status == .connected {
                    startListening()
                } else if status != .connecting {
                    connect()
                }
            }
        } else if listening {
            stopListening()
        }
    }

    /// In `.turnTalk` what they've said so far is still sent, unless they took it back.
    func endLive(notify: Bool, keepsLastWords: Bool = true) {
        audioTransitionGeneration &+= 1
        let wasLive = live || voiceCaptureMode.isLive
        let tookTurns = voiceCaptureMode == .turnTalk
        live = false
        if voiceCaptureMode.isLive {
            voiceCaptureMode = .idle
        }
        liveVoicePartialText = ""
        whoGotIt = nil
        listenedBeforeTheClick = nil
        MainActor.assumeIsolated { aiList.listens([]) }
        guard wasLive else { return }
        liveDetail = nil
        mic.stopAsync()
        endAudioCapture()
        if notify {
            sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("idle")]))
            session?.stopLive()
        }
        if tookTurns { finishThought(isSent: notify && keepsLastWords) }
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
        overlay.model.set(state: .idle)
    }

    /// After `live.stop`, because that drops every thought that still waits.
    private func finishThought(isSent: Bool) {
        if isSent, status == .connecting, recovery.open {
            recovery.end()  // it goes to the service once that is there (replayUtterance)
            lastWords = .sent
            return
        }
        recovery.finish()
        guard let session, status == .connected else { return }
        if isSent {
            session.endAudio()
            lastWords = .sent
        } else {
            sendSessionEnvelope("input.audio.cancel", data: .object(["mode": .string("live")]))
        }
    }

    /// Push to talk: hold ⌃⌥ (or the user's chosen shortcut). In Live mode the mic is already open.
    func startListening() {
        stopSpeakingNow()  // the talk shortcut silences xdive at once
        guard !listening, !live, !isBehindTheLock else { return }
        guard disclosureAccepted else { return askForDisclosure() }
        // The first time they hold the keys, macOS asks whether xdive may hear them. To answer they let go, so nothing is said yet.
        if !handsFree, mic.isUnasked { return mic.ask() }
        // A denied microphone records silence: say so instead of showing Listening.
        if stoppedByPermission(howTheyTalk) { return }
        listeningOff = false
        if session == nil || status != .connected { connect() }
        if session?.micPaused == true {
            session?.setMicPaused(false)
        }
        // The person pressed the key for this, so the service never drops it as someone else's voice.
        sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("live"), "pressed_to_talk": .bool(!handsFree)]))
        session?.resumeInput()
        handsFreeEndpointTracker.reset()
        mic.deviceID = chosenMicrophone
        recovery.begin()
        beginAudioCapture(requiresLive: false)
        audioTransitionGeneration &+= 1
        let gen = audioTransitionGeneration
        listening = true
        overlay.model.set(state: .listening)
        openMicrophone { [weak self] error in
            guard let self else { return }
            guard self.audioTransitionGeneration == gen, self.listening else { return }
            if error != nil {
                self.endAudioCapture()
                self.listening = false
                self.overlay.model.showError("Microphone unavailable")
                return
            }
            self.session?.updateVqeBackend(self.mic.vqeBackend)
        }
    }

    func stopListening(sounds: Bool = true) {
        guard listening, !live else { return }
        closeMicrophone()
        if sounds { triggerSoundCue(.voiceSent) }
        if let session, status == .connected {
            session.endAudio()
            recovery.finish()
        } else {
            recovery.end()  // no brain now: its end goes to the next one (replayUtterance)
        }
    }

    /// Aborts push-to-talk without sending audio (for example when a modifier
    /// chord like ⌃⌥ immediately turns into a window-snapping shortcut such as ⌃⌥←).
    func cancelListening() {
        talkKeyHeld = false
        MainActor.assumeIsolated { overlay.hand.drop() }
        if question.isRecorded {
            cancelTurnDictation()
            return listenAsBefore()
        }
        if question.closes { return question.closes = false }  // it is still open
        guard listening, !live else { return }
        audioTransitionGeneration &+= 1
        mic.stopAsync()
        endAudioCapture()
        listening = false
        recovery.finish()
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
        overlay.model.set(state: .idle)
    }

    /// A brain that connected after a restart that cut the open push-to-talk utterance gets its audio again from the
    /// first sample, then its end if the key was let go meanwhile, so the words said in the gap arrive exactly once.
    func replayUtterance(to s: ClientSession) {
        guard disclosureAccepted, session === s, recovery.open else { return }
        if recovery.isDictation {  // before the audio, so a pause in it never ends the dictation
            sendSessionEnvelope("audio.mode.set", data: .object(["mode": .string("turn_dictate")]))
        }
        let audio = recovery.snapshot()
        if !audio.isEmpty {
            audioSeq &+= 1
            s.sendAudio(audio, seq: audioSeq)
        }
        if recovery.ended, recovery.isDictation {
            endDictationAudio()
        } else if recovery.ended {
            s.endAudio()
            recovery.finish()
        }
    }

    /// The microphone stops; the utterance already went to the brain (talk keys or its silence ending).
    func closeMicrophone() {
        audioTransitionGeneration &+= 1
        mic.stopAsync()
        endAudioCapture()
        listening = false
        overlay.model.set(state: .thinking)
    }

    // MARK: - Companion: microphone, answer

    /// Hears the app's one microphone until the closure it returns is called.
    var listenToMicrophone: SoundLesson.Listen { (mic as? MicStreamer ?? MicStreamer()).listen }

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        answer = t
        answerNote = nil
        answerIsProblem = false
    }

    /// What went wrong, in full, in the answer card ("What happened").
    func showProblem(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        answer = t
        answerNote = nil
        answerIsProblem = true
    }

    /// The companion says it in a few words (40 characters at most) — never a raw multi-line wall
    /// floating over other apps; full detail stays inside the popover banner only.
    func notify(_ n: CompanionNotice, state: BuddyState) {
        overlay.model.set(state: state, text: n.short)
        overlay.model.say(n.short)
        showProblem(n.full)
    }

    /// The connection dropped: say so, and try again by itself on the
    /// policy's schedule. After the last try it says it gave up, and the
    /// next request (or Settings) tries again.
    func recover(after why: String) {
        guard disclosureAccepted else {
            reconnectAttempt = 0
            return
        }
        reconnectAttempt += 1
        guard let delay = reconnectPolicy.delay(before: reconnectAttempt) else {
            reconnectAttempt = 0
            notify(.gaveUp(reason: why, tries: reconnectPolicy.tries), state: .error)
            return
        }
        notify(.reconnecting(reason: why, attempt: reconnectAttempt, of: reconnectPolicy.tries), state: .error)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.reconnectAttempt > 0 else { return }
            self.connect()
        }
        reconnectWork = work
        scheduleReconnect(delay, work)
    }

    /// Runs a retry after its delay; replaced in tests so it runs at once.
    lazy var scheduleReconnect: (Double, DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func copyAnswer() {
        guard let answer else { return }
        answerNote = AnswerActions.copy(answer, to: pasteboard) ? "Copied" : "Could not copy"
    }

    /// Type the answer into the focused field of the app the user was in.
    /// The brain runs it as a `type` command through the safety gate, in the
    /// current mode (Dry run only shows it). The popover closes first so
    /// focus goes back to that app.
    func insertAnswer(after delay: TimeInterval = 0.35) {
        guard let answer else { return }
        guard let session, status == .connected else {
            answerNote = "xdive isn't connected."
            return
        }
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === session else { return }
            self.insertPending = session.insertAnswer(answer)
            self.answerNote = self.insertPending ? "Inserting" : "Nothing to insert"
        }
    }

    /// An Insert waits for its `type` command or for the brain's error.
    var insertPending = false

    func insertFinished(ok: Bool, dryRun: Bool) {
        guard insertPending else { return }
        insertPending = false
        answerNote = !ok ? "Insert did not run" : dryRun ? "Dry run: planned, nothing typed" : "Inserted"
    }

    /// Live-watch page of each job the brain has announced and that has not finished (task id -> URL).
    var watchLinks: [Int: String] = [:]
    /// The page of the newest job still running, for the menu bar's "Watch live"; nil when none runs.
    var liveWatchURL: String? { watchLinks.max { $0.key < $1.key }?.value }

    func watchLink(_ w: WatchLink) { watchLinks[w.task_id] = w.url }

    func clearMemory() {
        try? memory.clear()
        objectWillChange.send()
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let prevState = tasks.first(where: { $0.run == key })?.state
        if t.state == "done" || t.state == "stopped", let id = Int(t.task_id) { watchLinks.removeValue(forKey: id) }
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        if t.state == "done" && prevState != "done" {
            triggerSoundCue(.agentFinished)
        }
        HistoryStore.save(tasks, session: brainSession)
    }

    func commandDone(_ c: WireCommand, _ out: ExecOutcome) {
        var s = Step(id: c.cmd_id, line: c.line, text: Step.words(for: c.line), status: out.ok ? .done : .failed, ok: out.ok, via: out.via)
        if let w = confirmStarted.removeValue(forKey: c.cmd_id) { s.waitedMs = Date().timeIntervalSince(w) * 1000 }
        TaskBook.record(s, session: brainSession, in: &tasks)
    }

    func clock(_ c: ClockReport) {
        guard let (i, j) = TaskBook.stepIndex(cmd: c.cmd_id, session: brainSession, in: tasks) else { return }
        tasks[i].steps[j].see = c.obs
        tasks[i].steps[j].send = c.net
        tasks[i].steps[j].think = c.inf
        tasks[i].steps[j].act = c.disp
        tasks[i].steps[j].app = c.app
        tasks[i].steps[j].check = c.fb
        HistoryStore.save(tasks, session: brainSession)
    }

    /// Fetches locally installed harnesses for `actor` via the brain's `installed_harnesses` control op
    /// (with the actor's live host harness pinned first).
    func fetchInstalledHarnesses(for actor: ActorSeen) async -> [InstalledHarnessItem] {
        let socketPath = controlSocketPath
        var payload: [String: Any] = [
            "op": "installed_harnesses",
            "actor_id": actor.id,
        ]
        if let provider = actor.provider {
            payload["provider"] = provider
        }
        guard let reply = try? await controlSocketSend(socketPath, payload, 4.0),
              let rawList = reply["harnesses"] ?? (reply["value"] as? [String: Any])?["harnesses"],
              let data = try? JSONSerialization.data(withJSONObject: rawList),
              let decoded = try? JSONDecoder().decode([InstalledHarnessItem].self, from: data) else {
            return []
        }
        return decoded
    }

    /// Synchronously returns warm cached harnesses for `actor` if still within `harnessCacheTTL` (5s).
    func peekCachedHarnesses(for actor: ActorSeen) -> [InstalledHarnessItem]? {
        let key = harnessCacheKey(for: actor)
        guard let entry = harnessCache[key],
              Date().timeIntervalSince(entry.fetchedAt) <= Self.harnessCacheTTL else {
            return nil
        }
        return entry.items
    }

    private func harnessCacheKey(for actor: ActorSeen) -> String {
        "\(actor.id)|\(actor.harnessId ?? actor.provider ?? "")"
    }

    /// Cached 5-second TTL wrapper around `fetchInstalledHarnesses(for:)` so hover open-in is instantaneous.
    func cachedHarnesses(for actor: ActorSeen, forceRefresh: Bool = false) async -> [InstalledHarnessItem] {
        let key = harnessCacheKey(for: actor)
        if !forceRefresh,
           let entry = harnessCache[key],
           Date().timeIntervalSince(entry.fetchedAt) <= Self.harnessCacheTTL {
            return entry.items
        }
        let fresh = await fetchInstalledHarnesses(for: actor)
        harnessCache[key] = (Date(), fresh)
        return fresh
    }

    /// Persists open-in harness favorites and drag-reorder preferences via `harness_open_prefs_set`
    /// and invalidates the 5s harness cache.
    func saveHarnessOpenPrefs(favorites: [String], order: [String], preferredTerminal: String? = nil) {
        harnessCache.removeAll()
        let socketPath = controlSocketPath
        let send = controlSocketSend
        var payload: [String: Any] = [
            "op": "harness_open_prefs_set",
            "favorites": favorites,
            "order": order,
        ]
        if let preferredTerminal, !preferredTerminal.isEmpty {
            payload["preferred_terminal"] = preferredTerminal
        }
        Task {
            _ = try? await send(socketPath, payload, 4.0)
        }
    }

    /// Asks the service to do something the person clicked; a click that did not work says so.
    @MainActor
    @discardableResult
    func ask(_ payload: [String: Any], failed: String) async -> Bool {
        let reply = try? await controlSocketSend(controlSocketPath, payload, 4.0)
        let worked = reply != nil && reply?["ok"] as? Bool != false
        if !worked { showOpenInToast(failed) }
        return worked
    }

    /// Displays a subtle non-reflowing overlay toast (auto-clears after 3.5s).
    func showOpenInToast(_ message: String?) {
        openInToastTask?.cancel()
        openInToastTask = nil
        guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            openInToast = nil
            return
        }
        let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
        openInToast = clean
        openInToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3500))
            guard let self, !Task.isCancelled else { return }
            if self.openInToast == clean {
                self.openInToast = nil
            }
        }
    }

    /// Opens `actor` inside a specific installed harness (`actor_open_in`), non-blocking,
    /// executing client-side `WindowFocusRouter.focus(hint:)`, clipboard fallback, and subtle toast.
    func openActor(_ actor: ActorSeen, in harness: InstalledHarnessItem) {
        let socketPath = controlSocketPath
        let send = controlSocketSend
        var payload: [String: Any] = [
            "op": "actor_open_in",
            "actor_id": actor.id,
            "actor_name": actor.name,
            "harness_id": harness.id,
        ]
        if let provider = actor.provider { payload["provider"] = provider }
        if let sid = actor.sessionId { payload["session_id"] = sid }
        if let cwd = actor.cwd { payload["cwd"] = cwd }
        if let hostID = actor.harnessId { payload["host_harness_id"] = hostID }
        if let winTitle = actor.windowTitle { payload["window_title"] = winTitle }
        if let ckey = actor.canonicalKey { payload["canonical_key"] = ckey }
        Task { @MainActor [weak self] in
            guard let self,
                  let reply = try? await send(socketPath, payload, 5.0) else {
                return
            }
            let resultObj = (reply["value"] as? [String: Any]) ?? reply
            guard let data = try? JSONSerialization.data(withJSONObject: resultObj),
                  let result = try? JSONDecoder().decode(ActorOpenInResult.self, from: data) else {
                return
            }
            if let hint = result.windowFocusHint {
                WindowFocusRouter.focus(hint: hint)
            }
            if let clip = result.clipboardFallback, !clip.value.isEmpty {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(clip.value, forType: .string)
            }
            if let toast = result.toast, !toast.isEmpty {
                self.showOpenInToast(toast)
            } else if let clip = result.clipboardFallback, !clip.value.isEmpty {
                let label = clip.label ?? "session ID"
                self.showOpenInToast("Opened \(harness.name) · copied \(label)")
            }
        }
    }

    /// Transient 1-line delivery confirmation for the popover composer (auto-clears after 4s).
    func setPeerDispatchReceipt(_ message: String?) {
        peerDispatchReceiptResetTask?.cancel()
        peerDispatchReceiptResetTask = nil
        if let message, !message.isEmpty {
            peerDispatchError = nil
            peerDispatchReceipt = message
            peerDispatchReceiptResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { return }
                if self.peerDispatchReceipt == message {
                    self.peerDispatchReceipt = nil
                }
            }
        } else {
            peerDispatchReceipt = nil
        }
    }

    struct PeerSteerResult: Sendable {
        let ok: Bool
        let delivered: Bool
        let targets: [String]
        let dispatchedCount: Int
        let error: String?

        func deliveryReceipt(requestedTargetIDs: [String], labelsByID: [String: String]) -> MultiTargetDeliveryReceipt {
            let requested = requestedTargetIDs.isEmpty ? "all" : requestedTargetIDs.joined(separator: ",")
            var entries: [TargetDeliveryEntry] = targets.map { id in
                TargetDeliveryEntry(
                    targetId: id,
                    label: labelsByID[id] ?? (targets.count == 1 ? "1 peer" : id),
                    status: delivered ? .delivered : .offline
                )
            }
            let deliveredSet = Set(targets)
            for id in requestedTargetIDs where !deliveredSet.contains(id) {
                entries.append(
                    TargetDeliveryEntry(targetId: id, label: labelsByID[id] ?? id, status: .offline)
                )
            }
            return MultiTargetDeliveryReceipt(requestedTarget: requested, deliveries: entries)
        }
    }

    /// Parses service socket responses wrapped as `{"value": {...}}` or flat `{...}`.
    private static func unwrapSocketPayload(_ reply: [String: Any]?) -> [String: Any]? {
        guard let reply else { return nil }
        return (reply["value"] as? [String: Any]) ?? reply
    }

    /// Asks the service something. Nil: it doesn't answer. What it refuses has an `error`.
    func askService(_ request: [String: Any]) async -> [String: Any]? {
        do { return Self.unwrapSocketPayload(try await controlSocketSend(controlSocketPath, request, 4)) }
        catch BrainControlSocketError.serverError(let why) { return ["ok": false, "error": why] }
        catch { return nil }
    }

    /// What they dictated and send unchanged is spoken, like what goes by itself. It counts once.
    func wasDictated(_ text: String) -> Bool {
        defer { (dictationFinalEvent, leftDictating) = (nil, false) }
        return dictationFinalEvent?.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
    }

    /// Sends an inline text steering message to `targetIDs` (empty = broadcast to all live peers)
    /// via `actor_steer` and returns the real delivery receipt from the service.
    func steerPeersWithReceipt(targetIDs: [String], text: String, spoken: Bool = false) async -> PeerSteerResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PeerSteerResult(ok: false, delivered: false, targets: [], dispatchedCount: 0, error: "Message is empty.")
        }
        let socketPath = controlSocketPath
        let payload: [String: Any] = [
            "op": "actor_steer",
            "targeted_actor_ids": targetIDs,
            "text": trimmed,
            "modality": spoken ? "voice" : "text",
        ]
        guard let reply = try? await controlSocketSend(socketPath, payload, 5.0) else {
            return PeerSteerResult(ok: false, delivered: false, targets: [], dispatchedCount: 0, error: "xdive isn't answering. Try again.")
        }
        let inner = Self.unwrapSocketPayload(reply)
        let ok = (reply["ok"] as? Bool) ?? (inner?["ok"] as? Bool) ?? false
        let delivered = (inner?["delivered"] as? Bool) ?? ok
        let targets = (inner?["targets"] as? [String]) ?? []
        let dispatchedCount = (inner?["dispatched"] as? [[String: Any]])?.count
            ?? (inner?["dispatched_count"] as? Int)
            ?? 0
        let err = (reply["error"] as? String) ?? (inner?["error"] as? String)
        if ok { written = (max(targets.count, dispatchedCount, 1), written.times + 1) }
        return PeerSteerResult(
            ok: ok,
            delivered: delivered,
            targets: targets,
            dispatchedCount: dispatchedCount,
            error: err
        )
    }

    /// Sends an inline text steering message to `targetIDs` (empty = broadcast to all live peers) via `actor_steer`.
    func steerPeers(targetIDs: [String], text: String) async -> Bool {
        let res = await steerPeersWithReceipt(targetIDs: targetIDs, text: text)
        return res.ok
    }

    /// Sends an inline text steering message to `actor` via `actor_steer` (non-blocking). What was said out loud is answered out loud.
    func steerActor(_ actor: ActorSeen, text: String, isSpoken: Bool = false) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if actor.id == Self.ownAgentName {
            return await ask(trimmed)?.value ?? false
        }
        defaults.set(actor.id, forKey: Self.lastWrittenTo)  // at once: the next thing you ask may be quicker than their answer
        await MainActor.run { overlay.updateReceiver() }
        let socketPath = controlSocketPath
        let payload: [String: Any] = [
            "op": "actor_steer",
            "actor_id": actor.id,
            "text": trimmed,
            "modality": isSpoken ? "voice" : "text",
        ]
        guard let reply = try? await controlSocketSend(socketPath, payload, 5.0) else {
            return false
        }
        let inner = Self.unwrapSocketPayload(reply), ok = (reply["ok"] as? Bool) ?? (inner?["ok"] as? Bool) ?? false
        guard ok, inner?["delivered"] as? Bool != false else { return false }
        written = (1, written.times + 1)
        return true
    }

    @MainActor func installTalkBar() {
        ActorHoverGlanceCard.talkBar = { [weak self] actor, beginning, send in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(DirectTalk(state: self, actor: actor, beginning: beginning, deliver: send))
        }
    }

    /// Where a photo dropped on an AI is kept so the AI can open it.
    var droppedPhotosFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/dropped-photos")

    /// Plain display name of the local person for drawing attribution and knocks.
    var localAuthorName: String {
        let saved = activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !saved.isEmpty && saved != PersonProfileSummary.unnamed {
            return saved
        }
        return "You"
    }

    var localAuthorID: String {
        let name = localAuthorName.lowercased().replacingOccurrences(of: " ", with: "-")
        return name == "you" ? "actor:local" : "human:\(name)"
    }

    /// Sends a note, inline surface drawing, and/or photo attachment to `actor` via `drop_send`,
    /// including author attribution metadata, falling back cleanly to `actor_steer` if an older brain rejects `drop_send`.
    func sendQuickDrop(
        to actor: ActorSeen,
        text: String,
        strokes: [[String: Any]] = [],
        imageData: Data? = nil,
        imageMimeType: String = "image/png",
        file: DropFile? = nil,
        authorName: String? = nil,
        authorID: String? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasImage = (imageData?.isEmpty == false)
        guard !trimmed.isEmpty || !strokes.isEmpty || hasImage || file != nil else { return false }

        let resolvedAuthorName = authorName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? authorName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : localAuthorName
        let resolvedAuthorID = authorID ?? localAuthorID
        let socketPath = controlSocketPath
        let payloadKind: String = {
            if file != nil { return "file" }
            if hasImage && !strokes.isEmpty { return "annotated_image" }
            if hasImage && !trimmed.isEmpty { return "image_note" }
            if hasImage { return "image" }
            if !trimmed.isEmpty && !strokes.isEmpty { return "annotated_note" }
            return strokes.isEmpty ? "note" : "drawing"
        }()

        var dropPayload: [String: Any] = [
            "actor_name": actor.name,
            "layer_path": "/surfaces/\(actor.id)",
            "author_id": resolvedAuthorID,
            "author_name": resolvedAuthorName,
        ]
        if !trimmed.isEmpty {
            dropPayload["text"] = trimmed
        }
        if !strokes.isEmpty {
            dropPayload["strokes"] = strokes
            dropPayload["stroke_count"] = strokes.count
        }
        if let file {
            dropPayload["file_name"] = file.name
            dropPayload["file_base64"] = file.data.base64EncodedString()
            dropPayload["file_size_bytes"] = file.data.count
            dropPayload["file_mime_type"] = file.mime
        }
        if let imageData, !imageData.isEmpty {
            dropPayload["image_base64"] = imageData.base64EncodedString()
            dropPayload["image_mime_type"] = imageMimeType
            dropPayload["image_size_bytes"] = imageData.count
        }

        let payload: [String: Any] = [
            "op": "drop_send",
            "from_actor_id": authorID ?? "actor:local",
            "from_name": resolvedAuthorName,
            "to_actor_id": actor.id,
            "payload_kind": payloadKind,
            "kind": payloadKind,
            "payload": dropPayload,
            "preferred_channel": "screen_layer",
        ]
        if let reply = try? await controlSocketSend(socketPath, payload, 5.0) {
            let dropDict = reply["drop"] as? [String: Any]
            if (reply["ok"] as? Bool) == true || reply["drop_id"] != nil || dropDict?["drop_id"] != nil {
                return true
            }
        }

        // Never send a path to a different computer or downgrade a refused file to an empty note.
        if file != nil { return false }
        // An AI on this Mac takes messages, not drops, so the photo goes as a file it can open.
        var photoPath: String?
        if let imageData, hasImage {
            guard let path = saveDroppedPhoto(imageData, mimeType: imageMimeType) else { return false }
            photoPath = path
        }
        let fallbackText: String = {
            var parts: [String] = []
            if let photoPath { parts.append("photo at \(photoPath)") }
            if !strokes.isEmpty { parts.append("\(strokes.count) stroke(s) drawn by \(resolvedAuthorName)") }
            let prefix = parts.isEmpty ? "" : "[\(parts.joined(separator: ", "))] "
            return prefix + trimmed
        }()
        var steerPayload: [String: Any] = [
            "op": "actor_steer",
            "actor_id": actor.id,
            "text": fallbackText.isEmpty ? "[Drawing from \(resolvedAuthorName)]" : fallbackText,
            "modality": strokes.isEmpty ? "text" : "gesture",
        ]
        if !strokes.isEmpty {
            steerPayload["gesture"] = [
                "kind": "surface_drawing",
                "author_id": resolvedAuthorID,
                "author_name": resolvedAuthorName,
                "stroke_count": strokes.count,
                "strokes": strokes,
            ]
        }
        let reply = try? await controlSocketSend(socketPath, steerPayload, 5.0)
        return (reply?["ok"] as? Bool) ?? false
    }

    /// Knocks on a computer (and anyone working on it) via `party_knock`, playing the wood-knock cue
    /// and falling back cleanly to notifying the primary actor if no party session is active.
    func knockOnComputer(_ computer: ComputerNow, people: [ActorSeen]) async -> Bool {
        triggerSoundCue(.partyKnock)
        let targetID = people.first?.id ?? "computer:\(computer.id)"
        let payload: [String: Any] = [
            "op": "party_knock",
            "from_actor_id": localAuthorID,
            "from_name": localAuthorName,
            "to_actor_id": targetID,
            "note": "\(localAuthorName) knocked on \(computer.entry.name)",
        ]
        if let reply = try? await controlSocketSend(controlSocketPath, payload, 5.0) {
            if (reply["ok"] as? Bool) == true || reply["knock"] != nil {
                return true
            }
        }
        if let primary = people.first {
            return await steerActor(primary, text: "\(localAuthorName) knocked on \(computer.entry.name).")
        }
        return true
    }

    /// Knocks on a person or AI's screen via `party_knock` with the wood-knock audio cue.
    func knockActor(_ actor: ActorSeen) async -> Bool {
        triggerSoundCue(.partyKnock)
        let spoken = ActiveActors.shortName(for: actor.name)
        let payload: [String: Any] = [
            "op": "party_knock",
            "from_actor_id": localAuthorID,
            "from_name": localAuthorName,
            "to_actor_id": actor.id,
            "note": "\(localAuthorName) knocked for \(spoken)",
        ]
        if let reply = try? await controlSocketSend(controlSocketPath, payload, 5.0),
           (reply["ok"] as? Bool) == true || reply["knock"] != nil {
            return true
        }
        return true
    }

    /// Sends a drawing made directly on a computer screen to the primary actor working there (or the computer surface).
    func sendComputerDrawing(
        on computer: ComputerNow,
        people: [ActorSeen],
        strokes: [[String: Any]],
        note: String = ""
    ) async -> Bool {
        guard !strokes.isEmpty else { return false }
        if let primary = people.first {
            return await sendQuickDrop(to: primary, text: note, strokes: strokes)
        }
        let payload: [String: Any] = [
            "op": "drop_send",
            "from_actor_id": localAuthorID,
            "from_name": localAuthorName,
            "to_actor_id": "computer:\(computer.id)",
            "payload_kind": "drawing",
            "kind": "drawing",
            "payload": [
                "computer_name": computer.entry.name,
                "layer_path": "/computers/\(computer.id)",
                "author_id": localAuthorID,
                "author_name": localAuthorName,
                "strokes": strokes,
                "stroke_count": strokes.count,
            ],
            "preferred_channel": "screen_layer",
        ]
        if let reply = try? await controlSocketSend(controlSocketPath, payload, 5.0) {
            if (reply["ok"] as? Bool) == true || reply["drop_id"] != nil || (reply["drop"] as? [String: Any])?["drop_id"] != nil {
                return true
            }
        }
        return true
    }

    /// Only the copies saved here (named by a UUID), a month after they were dropped.
    private func removeOldDroppedPhotos() {
        let monthAgo = Date(timeIntervalSinceNow: -30 * 86_400)
        let files = (try? FileManager.default.contentsOfDirectory(at: droppedPhotosFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let saved, saved < monthAgo { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func saveDroppedPhoto(_ data: Data, mimeType: String) -> String? {
        let ext = mimeType == "image/jpeg" ? "jpg" : (mimeType.split(separator: "/").last.map(String.init) ?? "png")
        let file = droppedPhotosFolder.appendingPathComponent("\(UUID().uuidString.lowercased()).\(ext)")
        do {
            try FileManager.default.createDirectory(
                at: droppedPhotosFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: file, options: .atomic)
            removeOldDroppedPhotos()
            return file.path
        } catch {
            return nil
        }
    }

    /// Fetches Locket Drops routed to the local user's inbox (e.g. during DND / quiet hours).
    @MainActor
    @discardableResult
    func refreshDropsInbox(unreadOnly: Bool = true) async -> [LocketDropItem] {
        let req: [String: Any] = [
            "op": "drop_list",
            "actor_id": "actor:local",
            "unread_only": unreadOnly,
        ]
        guard let reply = try? await controlSocketSend(controlSocketPath, req, 4.0),
              let rawDrops = reply["drops"] as? [[String: Any]] else {
            return dropsInbox
        }
        let parsed = rawDrops.compactMap(LocketDropItem.from(dictionary:))
        dropsInbox = parsed
        unreadDropsCount = parsed.filter { !$0.acked }.count
        NoticeFeed.shared.dropsInbox(parsed)
        return parsed
    }

    /// Acknowledges / dismisses one Locket Drop in the inbox (`drop_ack`).
    @MainActor
    @discardableResult
    func acknowledgeDrop(dropID: String) async -> Bool {
        let trimmed = dropID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let req: [String: Any] = [
            "op": "drop_ack",
            "drop_id": trimmed,
            "actor_id": "actor:local",
        ]
        guard await ask(req, failed: "Couldn't clear that drop. Try again.") else { return false }
        dropsInbox.removeAll { $0.id == trimmed }
        unreadDropsCount = dropsInbox.filter { !$0.acked }.count
        return true
    }

    /// Reads which device currently holds continuity attention (`device_attention_get`).
    @MainActor
    @discardableResult
    func refreshDeviceAttention() async -> String {
        let revision = attentionRevision
        guard let reply = try? await controlSocketSend(controlSocketPath, ["op": "device_attention_get"], 4.0),
              revision == attentionRevision else {
            return activeAttentionDevice
        }
        applyAttention(reply)
        await checkAttentionOutput()
        return activeAttentionDevice
    }

    @MainActor private var inputAfterLoss: Task<Void, Never>?
    @MainActor private var attentionRevision = 0
    @MainActor private var privateReplyRead = 0
    @MainActor private func refreshPrivateReplies() async {
        privateReplyRead += 1
        let read = privateReplyRead
        guard let result = try? await controlSocketSend(controlSocketPath, ["op": "private_replies", "action": "list"], 4.0),
              read == privateReplyRead, let replies = result["replies"] as? [[String: String]] else { return }
        NoticeFeed.shared.privateReplies(replies)
    }

    @MainActor func privateReply(_ id: String, action: String) async {
        guard !isBehindTheLock, ["read", "play", "discard"].contains(action) else { return }
        if action == "read" {
            if let result = try? await controlSocketSend(controlSocketPath, ["op": "private_replies", "action": action, "id": id], 4.0),
               !isBehindTheLock, result["ok"] as? Bool == true, let text = result["text"] as? String {
                NoticeFeed.shared.showPrivateReply(id, text: text)
            } else if !isBehindTheLock {
                NoticeFeed.shared.voiceProblem("Couldn’t open this private reply.")
                await refreshPrivateReplies()
            }
            return
        }
        if action == "play" {
            let locked = partyPresence.effectiveMode == "lock"
                || chimesAndSchedules.schedules.contains { $0.posture.lowercased() == "lock" && $0.isActive(at: Date(), calendar: .current) }
            if locked {
                NoticeFeed.shared.voiceProblem("Unlock xDive to hear your reply.")
                return
            }
            if voiceMuted || voiceVolume <= 0.001 || quietSessions {
                NoticeFeed.shared.voiceProblem("Your reply is waiting. Turn sound on before you play it.")
                return
            }
        }
        let result = try? await controlSocketSend(controlSocketPath, ["op": "private_replies", "action": action, "id": id], 120.0)
        if result?["ok"] as? Bool != true {
            NoticeFeed.shared.voiceProblem(result?["waiting"] as? Bool == true
                ? "Your reply is waiting. Check the Mac’s sound output and try again."
                : "Couldn’t confirm what happened to this private reply.")
        }
        await refreshPrivateReplies()
    }

    /// A slower settings refresh cannot undo a newer handoff from this Mac or another device.
    @MainActor private func applyAttention(_ reply: [String: Any]) {
        guard reply["ok"] as? Bool == true, let seq = (reply["seq"] as? NSNumber)?.intValue,
              seq >= activeAttentionSeq else { return }
        let holder = reply["holder"] as? String ?? "mac"
        guard !holder.isEmpty else { return }
        let alreadyPaired = activeAttentionDevice == holder && seq == activeAttentionSeq && remotePlayerSelected
        attentionRevision += 1
        activeAttentionSeq = seq
        activeAttentionDevice = holder
        // Registration may arrive while the selection is in flight. An earlier
        // response for the same selection must not undo that handoff.
        let local = reply["ordinary_fallback_to_mac"] as? Bool == true
        remotePlayerSelected = holder != "mac" && !local && (alreadyPaired || reply["has_player"] as? Bool == true)
        attentionProblem = nil
        speechChanged()
        inputAfterLoss?.cancel()
        inputAfterLoss = nil
        guard remotePlayerSelected, reply["player_connected"] as? Bool == false,
              let lost = (reply["away_since_ms"] as? NSNumber)?.doubleValue else { return }
        // Read elapsed time only. No event contents, global monitors or microphone activation.
        inputAfterLoss = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !isBehindTheLock, remotePlayerSelected, activeAttentionSeq == seq else { return }
                let elapsed = Date().timeIntervalSince1970 - lost / 1000
                let used = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel].contains {
                    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed
                }
                if used {
                    if let update = try? await controlSocketSend(controlSocketPath, ["op": "mac_input", "seq": seq], 4.0),
                       !Task.isCancelled { applyAttention(update) }
                    return
                }
                if elapsed > 11 { return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// An accepted handoff is a preference. The selected device may have no active audio lease.
    @MainActor private func checkAttentionOutput() async {
        let device = activeAttentionDevice, seq = activeAttentionSeq
        guard remotePlayerSelected else { return }
        let reply = try? await controlSocketSend(controlSocketPath, ["op": "output_plan"], 4.0)
        guard device == activeAttentionDevice, seq == activeAttentionSeq, remotePlayerSelected else { return }
        guard let plan = reply?["plan"] as? [String: Any], plan["attention_seq"] as? Int == seq,
              let candidates = plan["candidates"] as? [[String: Any]],
              let sink = candidates.first?["sink"] as? [String: Any], sink["surface_id"] as? String == device else {
            attentionProblem = "Your \(device) is disconnected. Ordinary replies return to this Mac after 10 seconds or when you use it."
            return
        }
        attentionProblem = nil
    }

    /// Hands continuity attention to `"mac"`, `"phone"`, or `"watch"` (`device_attention_set`).
    @MainActor
    @discardableResult
    func handoffAttention(to surfaceID: String) async -> Bool {
        let trimmed = surfaceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        let req: [String: Any] = [
            "op": "device_attention_set",
            "surface_id": trimmed,
        ]
        guard let reply = try? await controlSocketSend(controlSocketPath, req, 4.0),
              reply["ok"] as? Bool == true, reply["holder"] as? String == trimmed, reply["seq"] is NSNumber else {
            attentionProblem = "Couldn't switch devices. Check the connection and try again."
            return false
        }
        applyAttention(reply)
        await checkAttentionOutput()
        return activeAttentionDevice == trimmed
    }

    /// Connects live Vision geometry, Direct Plane, and silent-speech input to AppState.
    @MainActor
    func wireMultimodalBridges() {
        let dp = DirectPlaneRuntime.shared
        dp.wire(tracker: VisionMultimodalTracker.shared)
        registerLocalMacCapabilityProviders(into: dp)
        HeadphoneSilentSpeechBridge.shared.onWordDetected = { [weak self] match in
            guard let self else { return }
            self.handleSilentSpeechMatch(match)
        }
        CameraSilentSpeechBridge.shared.onWordDetected = { [weak self] match in
            guard let self else { return }
            self.handleSilentSpeechMatch(match)
        }
        MultimodalGazeGesturesStore.shared.goOn()
        syncMultimodalFlagsToDirectPlane()
        watchMultimodalDirectPlane()
        watchUserSettings()
    }

    private var multimodalWatch: AnyCancellable?

    @MainActor
    private func syncMultimodalFlagsToDirectPlane() {
        let gazeStore = MultimodalGazeGesturesStore.shared
        DirectPlaneRuntime.shared.syncPerceptionFlags(
            handsEnabled: gazeStore.handGesturesEnabled,
            faceEyesEnabled: gazeStore.gazeState.gazeEnabled,
            trackerStatus: VisionMultimodalTracker.shared.status,
            sourceLabel: gazeStore.selectedCameraName
        )
    }

    @MainActor
    private func watchMultimodalDirectPlane() {
        let gazeStore = MultimodalGazeGesturesStore.shared
        let vision = VisionMultimodalTracker.shared
        multimodalWatch = Publishers.MergeMany([
            gazeStore.$handGesturesEnabled.map { _ in () }.eraseToAnyPublisher(),
            gazeStore.gazeState.$gazeEnabled.map { _ in () }.eraseToAnyPublisher(),
            vision.$status.map { _ in () }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            MainActor.assumeIsolated { self?.syncMultimodalFlagsToDirectPlane() }
        }
    }

    private var userSettingsRevision: Double?
    private var lastUserSettingsReport: JSONValue?
    private var userSettingsWatch: AnyCancellable?

    /// Adapters for the app's existing controls. The service owns names, defaults and validation.
    @MainActor
    private func appUserSettings() -> [String: (value: JSONValue, apply: (JSONValue) -> Void)] {
        func bool(_ path: ReferenceWritableKeyPath<AppState, Bool>) -> (JSONValue, (JSONValue) -> Void) {
            (.bool(self[keyPath: path]), { if let value = $0.bool { self[keyPath: path] = value } })
        }
        func number(_ path: ReferenceWritableKeyPath<AppState, Double>) -> (JSONValue, (JSONValue) -> Void) {
            (.number(self[keyPath: path]), { if let value = $0.double { self[keyPath: path] = value } })
        }
        func choice<T: RawRepresentable>(_ path: ReferenceWritableKeyPath<AppState, T>) -> (JSONValue, (JSONValue) -> Void) where T.RawValue == String {
            (.string(self[keyPath: path].rawValue), {
                if let raw = $0.string, let value = T(rawValue: raw) { self[keyPath: path] = value }
            })
        }
        let direct = DirectPlaneRuntime.shared
        let headphones = HeadphoneSilentSpeechBridge.shared
        let camera = CameraSilentSpeechBridge.shared
        let store = MultimodalGazeGesturesStore.shared
        return [
            "hands_enabled": (.bool(store.handGesturesEnabled), {
                if let value = $0.bool { store.setHandGesturesEnabled(value) }
            }),
            "gaze_enabled": (.bool(store.gazeState.gazeEnabled), {
                if let value = $0.bool { store.setGazeEnabled(value) }
            }),
            "show_gaze_cursor": (.bool(store.gazeState.showGazeCursor), {
                if let value = $0.bool { store.setShowGazeCursor(value) }
            }),
            "gaze_cursor_skin": (.string(store.gazeState.activeSkinID), {
                if let value = $0.string { store.selectCursorSkin(value) }
            }),
            "camera_preferred_uid": (.string(store.cameraConfig.preferredDeviceUID ?? ""), {
                if let value = $0.string { store.selectCamera(uid: value.isEmpty ? nil : value) }
            }),
            "direct_control_enabled": (.bool(direct.directControlEnabled), {
                if let value = $0.bool { direct.setDirectControlEnabled(value) }
            }),
            "silent_speech_headphones": (.bool(headphones.isListening), {
                if $0.bool == true { headphones.start() } else { headphones.stop() }
            }),
            "silent_speech_camera": (.bool(camera.telemetryState.isOn), {
                if $0.bool == true { camera.start() } else { camera.stop() }
            }),
            "live_listening": (.bool(live || wantsLive), {
                if let value = $0.bool { self.setLive(value) }
            }),
            "mic_muted": (.bool(isMicMuted), {
                if let value = $0.bool { self.setMicMuted(value) }
            }),
            "voice_muted": bool(\.voiceMuted),
            "appearance": choice(\.appearanceMode),
            "screen_look": (.string(screenLookID), {
                if let id = $0.string, Theme.preset(id: id) != nil { self.screenLookID = id }
            }),
            "floating_voice_orb": bool(\.showFloatingVoiceOrb),
            "shows_who_joins": bool(\.showsWhoJoins),
            "follow_cursor": bool(\.followCursor),
            "action_speed": number(\.speed),
            "confirm_risky": bool(\.confirmRisky),
            "confirmation_seconds": (.number(Double(countdown)), {
                if let value = $0.double, let seconds = Int(exactly: value) { self.countdown = seconds }
            }),
            "drawing_enabled": bool(\.drawingOn),
            "drawings_visible": bool(\.drawingsVisible),
            "cursor_speed": choice(\.cursorSpeed),
            "pointer_tolerance": choice(\.pointerTolerance),
            "launch_at_login": (.bool(loginItem.isOn), {
                if let value = $0.bool { self.setLaunchAtLogin(value) }
            }),
            "daily_update_check": bool(\.updateDaily),
            "voice_on": (.bool(voiceOn), {
                guard let value = $0.bool else { return }
                let before = self.voiceOn
                self.voiceOn = value
                self.syncVoiceSettings(speakReplies: value) { self.voiceOn = before }
            }),
            "voice_volume": number(\.voiceVolume),
            "voice_rate": (.number(voiceRate), {
                guard let value = $0.double else { return }
                let before = self.voiceRate
                self.voiceRate = value
                self.syncVoiceSettings(speechRate: 0.75 + value * 0.60) { self.voiceRate = before }
            }),
            "brain_auto_start": bool(\.autoStartBrain),
            "capture_scope": choice(\.captureMode),
            "capture_app": (.string(privateApp), {
                if let name = $0.string { self.privateApp = name }
            }),
            "microphone_preferred_uid": (.string(companion.microphoneUID ?? ""), {
                if let uid = $0.string { self.companion.microphoneUID = uid.isEmpty ? nil : uid }
            }),
            "talk_mode": (.string(companion.talkMode ?? ""), {
                if let id = $0.string, id.isEmpty || self.talkModes.contains(where: { $0.id == id }) {
                    self.companion.talkMode = id.isEmpty ? nil : id
                }
            }),
            "agent_voices": (.object((companion.agentVoices ?? [:]).mapValues { .string($0) }), {
                guard let voices = $0.object else { return }
                let names = voices.compactMapValues { $0.string }
                if names.count == voices.count { self.companion.agentVoices = names }
            }),
        ]
    }

    @MainActor
    private func applyUserSettings(_ data: JSONValue) {
        guard let revision = data["revision"]?.double, let values = data["values"]?.object else { return }
        if data["initial"]?.bool == true {
            lastUserSettingsReport = nil
            DirectPlaneRuntime.shared.republishCapabilitiesToService()
        }
        userSettingsRevision = revision
        if let keep = values["keep_mouse"]?.bool {
            DirectPlaneRuntime.shared.setKeepMouseEnforced(keep)
        }
        let settings = appUserSettings()
        for key in values.keys.sorted() {
            guard let setting = settings[key], let value = values[key], value != setting.value else { continue }
            setting.apply(value)
        }
        reportUserSettings()
    }

    @MainActor
    private func reportUserSettings() {
        guard let revision = userSettingsRevision, session?.sessionID != nil else { return }
        let report: JSONValue = .object([
            "revision": .number(revision),
            "values": .object(appUserSettings().mapValues { $0.value }),
        ])
        guard report != lastUserSettingsReport else { return }
        lastUserSettingsReport = report
        sendSessionEnvelope(EventType.userSettingsReport, data: report)
    }

    @MainActor
    private func watchUserSettings() {
        let gaze = MultimodalGazeGesturesStore.shared
        let changes = [
            objectWillChange.eraseToAnyPublisher(),
            gaze.objectWillChange.eraseToAnyPublisher(),
            gaze.gazeState.$gazeEnabled.map { _ in () }.eraseToAnyPublisher(),
            gaze.gazeState.$showGazeCursor.map { _ in () }.eraseToAnyPublisher(),
            gaze.gazeState.$activeSkinID.map { _ in () }.eraseToAnyPublisher(),
            DirectPlaneRuntime.shared.$directControlEnabled.map { _ in () }.eraseToAnyPublisher(),
            HeadphoneSilentSpeechBridge.shared.$isListening.map { _ in () }.eraseToAnyPublisher(),
            CameraSilentSpeechBridge.shared.$telemetryState.map { _ in () }.eraseToAnyPublisher(),
        ]
        userSettingsWatch = Publishers.MergeMany(changes)
            .receive(on: DispatchQueue.main)
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in MainActor.assumeIsolated { self?.reportUserSettings() } }
    }

    @MainActor
    private func registerLocalMacCapabilityProviders(into dp: DirectPlaneRuntime) {
        let gazeStore = MultimodalGazeGesturesStore.shared
        let silentBridge = HeadphoneSilentSpeechBridge.shared
        let cameraSilentBridge = CameraSilentSpeechBridge.shared

        func requestCamera(_ onAuthorized: @escaping @MainActor () -> Void) {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                onAuthorized()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    Task { @MainActor in
                        await gazeStore.refreshCameras()
                        if granted { onAuthorized() }
                        dp.refreshCapabilities()
                    }
                }
            case .denied, .restricted:
                gazeStore.openCameraPrivacySettings()
                dp.refreshCapabilities()
            @unknown default:
                onAuthorized()
            }
        }

        dp.registerCapabilityProvider(id: "local.mac.senses-and-outputs") { [weak self] in
            guard let self else { return [] }
            let handState: CapabilityTelemetryState = gazeStore.handGesturesEnabled ? dp.handTelemetry : .available
            let faceState: CapabilityTelemetryState = gazeStore.gazeState.gazeEnabled ? dp.faceEyesTelemetry : .available
            let voiceState: CapabilityTelemetryState = self.isMicMuted ? .available : (self.live ? (self.liveVoice ? .tracking : .enabled) : .available)
            let silentState: CapabilityTelemetryState = cameraSilentBridge.telemetryState.isOn
                ? cameraSilentBridge.telemetryState
                : (silentBridge.isListening ? .tracking : .available)
            let silentSource: String = {
                switch (silentBridge.isListening, cameraSilentBridge.telemetryState.isOn) {
                case (true, true): return "Headphones + Camera"
                case (true, false): return "Headphones"
                case (false, true): return "Camera (\(gazeStore.selectedCameraName))"
                case (false, false): return "Headphones / Camera"
                }
            }()
            let audioOutName = DirectPlaneRuntime.defaultAudioOutputName()
            let audioSymbol = audioOutName.localizedCaseInsensitiveContains("airpod") ? "airpodspro"
                : (audioOutName.localizedCaseInsensitiveContains("headphone") ? "headphones" : "speaker.wave.2.fill")
            let audioLabel: String = {
                if audioOutName.localizedCaseInsensitiveContains("airpod") { return "AirPods" }
                if audioOutName.localizedCaseInsensitiveContains("macbook") { return "Speakers" }
                if audioOutName.localizedCaseInsensitiveContains("headphone") { return "Headphones" }
                let first = audioOutName.split(separator: " ").first.map(String.init) ?? "Audio"
                return first.count <= 10 ? first : String(first.prefix(9))
            }()
            let displays = DirectPlaneRuntime.connectedDisplaysSummary()

            var list: [CapabilityDescriptor] = [
                CapabilityDescriptor(
                    id: "cap:camera_hands:main", freedom: "expression", kind: "camera_hands",
                    label: "Hands", symbol: handState.isOn ? "hand.raised.fill" : "hand.raised", tone: "cobalt",
                    signalsOut: ["point", "path", "pinch", "gesture"], telemetryState: handState,
                    telemetryReason: (handState == .interrupted || handState == .unavailable) ? dp.interruptReason : nil,
                    activeSourceLabel: gazeStore.selectedCameraName,
                    liveOffsetX: dp.handOffset.x, liveOffsetY: dp.handOffset.y, supportsBindingsInspector: true
                ),
                CapabilityDescriptor(
                    id: "cap:camera_face_eyes:main", freedom: "expression", kind: "camera_face_eyes",
                    label: "Eyes & face", symbol: "faceid", tone: "emerald",
                    signalsOut: ["gaze", "blink", "expression", "head_pose"], telemetryState: faceState,
                    telemetryReason: (faceState == .interrupted || faceState == .unavailable) ? dp.interruptReason : nil,
                    activeSourceLabel: gazeStore.selectedCameraName,
                    liveOffsetX: dp.headOffset.x, liveOffsetY: dp.headOffset.y, supportsBindingsInspector: true
                ),
                CapabilityDescriptor(
                    id: "cap:mic_voice:main", freedom: "expression", kind: "mic_voice",
                    label: "Voice", symbol: "waveform", tone: "emerald",
                    signalsOut: ["utterance"], telemetryState: voiceState,
                    latencyClass: "fast_intelligence", liveLevel: self.liveVoice ? 1.0 : 0.0
                ),
                CapabilityDescriptor(
                    id: "cap:silent_speech:main", freedom: "expression", kind: "silent_speech",
                    label: "Silent", symbol: silentState.isOn ? "mouth.fill" : "mouth", tone: "teal",
                    signalsOut: ["utterance"], telemetryState: silentState,
                    latencyClass: "fast_intelligence", activeSourceLabel: silentSource
                ),
                CapabilityDescriptor(
                    id: "cap:audio_output:default", freedom: "perception", kind: "audio_output",
                    label: audioLabel, symbol: self.voiceMuted ? "speaker.slash" : audioSymbol, tone: "amber",
                    signalsIn: ["audio_stream"], telemetryState: self.voiceMuted ? .available : .enabled,
                    telemetryReason: self.voiceMuted ? "Voice output muted" : nil,
                    activeSourceLabel: audioOutName
                ),
            ]
            if displays.count > 1 {
                list.append(
                    CapabilityDescriptor(
                        id: "cap:display_output:all", freedom: "perception", kind: "display_output",
                        label: "\(displays.count) screens",
                        symbol: "display.2", tone: "slate",
                        signalsIn: ["visual_layer", "cursor", "ink"],
                        telemetryState: .enabled,
                        activeSourceLabel: displays.label
                    )
                )
            }
            return list
        }

        dp.registerToggleHandler(capabilityID: "cap:camera_hands:main") { _, wantOn in
            if wantOn {
                requestCamera {
                    dp.setDirectControlEnabled(true)
                    gazeStore.setHandGesturesEnabled(true)
                }
            } else {
                gazeStore.setHandGesturesEnabled(false)
            }
        }
        dp.registerToggleHandler(capabilityID: "cap:camera_face_eyes:main") { _, wantOn in
            if wantOn {
                requestCamera { gazeStore.setGazeEnabled(true) }
            } else {
                gazeStore.setGazeEnabled(false)
            }
        }
        dp.registerToggleHandler(capabilityID: "cap:mic_voice:main") { [weak self] _, wantOn in
            guard let self else { return }
            if wantOn {
                if self.isMicMuted { self.setMicMuted(false) }
                if !self.live { self.setLive(true) }
            } else {
                self.setLive(false)
            }
        }
        dp.registerToggleHandler(capabilityID: "cap:silent_speech:main") { _, wantOn in
            if wantOn {
                silentBridge.start()
                if cameraSilentBridge.telemetryState != .unavailable {
                    requestCamera { cameraSilentBridge.start() }
                }
            } else {
                silentBridge.stop()
                cameraSilentBridge.stop()
            }
        }
        dp.registerToggleHandler(capabilityID: "cap:audio_output:default") { [weak self] _, wantOn in
            self?.voiceMuted = !wantOn
        }

        // Register gaze click actuators — strictly refuses when gaze target is absent (zero old-cursor fallback!).
        dp.registerActuator(actionID: "os.click_at_gaze") { [weak self] _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.clickAtGaze(.left, count: 1) }
        }
        dp.registerActuator(actionID: "pointer.click_at_gaze") { [weak self] _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.clickAtGaze(.left, count: 1) }
        }
        dp.registerActuator(actionID: "pointer.double_click_at_gaze") { [weak self] _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.clickAtGaze(.left, count: 2) }
        }
        dp.registerActuator(actionID: "pointer.secondary_click_at_gaze") { [weak self] _ in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.clickAtGaze(.right, count: 1) }
        }
        // Register open-DATA on-screen ink actuator WITH a cleanup handler so `begin -> append -> end` works cleanly.
        dp.registerActuator(actionID: "overlay.ink_stroke", cleanup: { [weak self] action in
            let bindingID = action.bindingID.isEmpty ? "direct-ink" : action.bindingID
            Task { @MainActor [weak self] in
                self?.ingestDirectOverlayInk(point: .zero, phase: "cancel", strokeKey: bindingID)
            }
            return true
        }) { [weak self] action in
            guard case .vec2(let pt) = action.payload else { return false }
            let phase = action.phase ?? "move"
            let bindingID = action.bindingID.isEmpty ? "direct-ink" : action.bindingID
            Task { @MainActor [weak self] in
                self?.ingestDirectOverlayInk(point: pt, phase: phase, strokeKey: bindingID)
            }
            return true
        }
    }

    private var activeDirectInkPoints: [String: [CGPoint]] = [:]
    private var activeDirectInkLastAt: [String: Double] = [:]

    @MainActor
    private func ingestDirectOverlayInk(point: CGPoint, phase: String, strokeKey: String) {
        let now = BuddyModel.now
        if phase == "cancel" {
            activeDirectInkPoints.removeValue(forKey: strokeKey)
            activeDirectInkLastAt.removeValue(forKey: strokeKey)
            return
        }
        let stale = (activeDirectInkLastAt[strokeKey].map { now - $0 > 0.45 }) ?? false
        let isStart = phase == "down" || phase == "begin"
        let isFinish = phase == "up" || phase == "end"
        var pts = (isStart || stale) ? [] : (activeDirectInkPoints[strokeKey] ?? [])
        if let last = pts.last, hypot(point.x - last.x, point.y - last.y) < 3.0, !isFinish {
            activeDirectInkLastAt[strokeKey] = now
            return
        }
        pts.append(point)
        if pts.count > 160 { pts.removeFirst(pts.count - 160) }
        activeDirectInkLastAt[strokeKey] = now
        activeDirectInkPoints[strokeKey] = isFinish ? nil : pts
        guard pts.count >= 2 else { return }
        let minX = pts.map(\.x).min() ?? point.x
        let maxX = pts.map(\.x).max() ?? point.x
        let minY = pts.map(\.y).min() ?? point.y
        let maxY = pts.map(\.y).max() ?? point.y
        let w = max(8.0, maxX - minX)
        let h = max(8.0, maxY - minY)
        let bbox = CGRect(x: minX, y: minY, width: w, height: h)
        let svg = pts.enumerated().map { idx, p in
            let lx = String(format: "%.1f", p.x - minX)
            let ly = String(format: "%.1f", p.y - minY)
            return idx == 0 ? "M \(lx) \(ly)" : "L \(lx) \(ly)"
        }.joined(separator: " ")
        let mark = NewMark(
            id: "direct-ink:\(strokeKey)",
            by: "actor:person",
            kind: .draw,
            at: [MarkSpot(rect: bbox)],
            path: svg,
            view: bbox.size,
            seconds: phase == "up" ? 5.0 : 8.0,
            says: "Live stroke"
        )
        overlay.marks.show([mark], now: now)
    }

    /// Does the part of a trigger that happens in the app. The service has already done its own part.
    @MainActor
    func runTrigger(_ operation: String, args: [String: JSONValue] = [:]) {
        switch operation {
        case let op where op.hasPrefix("party_set_mode:"): Task { await partyPresence.refresh() }
        case "toggle_live": setLive(!live)
        case "call_end":
            setLive(false)
            setMicMuted(true)
        case "pause_mic": pauseMic()
        case "call_mic":
            let requested = args["state"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if requested == nil || requested == "mute" { pauseMic() }
        case "unmute_mic", "resume_mic":
            setMicMuted(false)
        case "call_voice_control":
            let action = args["action"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if action == nil || action == "stop_speaking" {
                session?.beQuiet()
            }
        case "gaze_cursor.toggle_visibility": GazeCursorState.shared.showGazeCursor.toggle()
        case "pointer.click_at_gaze": clickAtGaze()
        case "pointer.double_click_at_gaze": clickAtGaze(count: 2)
        case "pointer.secondary_click_at_gaze": clickAtGaze(.right)
        default: onChromeTrigger?(operation, args)
        }
    }

    /// Clicks ONLY at a validated fresh gaze target — NEVER falls back to the old cursor when gaze is missing!
    @MainActor
    @discardableResult
    private func clickAtGaze(_ button: MouseButton = .left, count: Int = 1) -> Bool {
        guard DirectPlaneRuntime.shared.directControlEnabled,
              !DirectPlaneRuntime.shared.keepMouseEnforced,
              let at = GazeCursorState.shared.clickPoint,
              DirectPlaneRuntime.windowPolicyAllowsPoint(at) else { return false }
        var events = [OSEvent(.mouseMove, x: at.x, y: at.y)]
        for n in 1...count {
            events.append(OSEvent(.mouseDown, x: at.x, y: at.y, button: button, clickState: n))
            events.append(OSEvent(.mouseUp, x: at.x, y: at.y, button: button, clickState: n))
        }
        for event in events {
            do {
                try gazeClicks.post(event, to: .system)
            } catch {
                return false
            }
        }
        return true
    }

    /// Asks the service to do what a gesture or word is bound to. True when something was bound.
    private func fireTrigger(modality: String, key: String, action: String?) async -> Bool {
        let reply = try? await controlSocketSend(controlSocketPath, [
            "op": "trigger_fire", "modality": modality, "key": key, "action": action ?? "",
        ], 4.0)
        return (reply?["fired"] as? Bool) ?? false
    }

    func fireHotkeyTrigger(_ key: String) {
        Task { _ = await fireTrigger(modality: "hotkey", key: key, action: nil) }
    }

    @MainActor
    func handleMultimodalGesture(_ event: MultimodalGestureEvent) {
        if GestureWalkthroughEventBus.shared.intercept(modality: event.modality, key: event.id, label: nil) {
            return
        }
        // ONE canonical open-DATA dispatch through DirectPlaneRuntime (zero hardcoded gesture-to-action checks).
        // If Direct Plane matched a binding/lease (even if rejected by safety/policy), never fall through to legacy triggers.
        if DirectPlaneRuntime.shared.hasMatchingDiscreteSignal(modality: event.modality, key: event.id) {
            _ = DirectPlaneRuntime.shared.dispatchDiscreteSignal(modality: event.modality, key: event.id, confidence: event.confidence)
            return
        }
        if DirectPlaneRuntime.shared.dispatchDiscreteSignal(modality: event.modality, key: event.id, confidence: event.confidence) {
            return
        }
        Task { _ = await fireTrigger(modality: event.modality, key: event.id, action: event.action) }
    }

    @MainActor
    func handleSilentSpeechMatch(_ match: SilentSpeechMatch) {
        if GestureWalkthroughEventBus.shared.intercept(modality: "silent_speech", key: match.word, label: match.word) {
            return
        }
        let socketPath = controlSocketPath
        let send = controlSocketSend
        let payload: [String: Any] = [
            "op": "actor_steer",
            "text": match.word,
            "modality": "silent_speech",
            "confidence": match.confidence,
        ]
        Task {
            // A word nothing is bound to is said to the room.
            if await fireTrigger(modality: "silent_speech", key: match.word, action: nil) { return }
            _ = try? await send(socketPath, payload, 4.0)
        }
    }

    /// Copies the 1-line group call invite to the clipboard and asks the brain to auto-attach installed harnesses.
    func copyInviteAndAttachToCall() {
        let line = GroupCallInvite.line(port: controlSocketPort)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(line, forType: .string)
        Task { await ask(["op": "attach_all_harnesses"], failed: "Invite copied, but xdive couldn't connect your installed apps.") }
    }

    /// Disconnects `actor` from the live call (`actor_leave`).
    func leaveCall(for actor: ActorSeen) {
        Task { await ask(["op": "actor_leave", "actor_id": actor.id], failed: "Couldn't remove \(actor.name). Try again.") }
    }

    private static var mutedActorsFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/muted-actors.json")
    }

    static func loadMutedActorIDs() -> Set<String> {
        guard let data = try? Data(contentsOf: mutedActorsFileURL),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    /// Toggles voice mute for an individual agent (`actor_mute` / `actor_unmute`).
    func toggleMute(for actor: ActorSeen) {
        let key = actor.id
        let nextMuted = !(mutedActorIDs.contains(key) || mutedActorIDs.contains(actor.name.lowercased()))
        if nextMuted {
            mutedActorIDs.insert(key)
        } else {
            mutedActorIDs.remove(key)
            mutedActorIDs.remove(actor.name.lowercased())
        }
        ActorAudioPreferencesStore.shared.syncVoiceMuted(nextMuted, for: key)
        syncMute(nextMuted, for: actor)
    }

    /// The service silences the agent; when it could not, the button goes back to what is true.
    private func syncMute(_ muted: Bool, for actor: ActorSeen) {
        Task { @MainActor in
            let worked = await ask(
                ["op": muted ? "actor_mute" : "actor_unmute", "actor_id": actor.id],
                failed: "Couldn't \(muted ? "mute" : "unmute") \(actor.name). Try again."
            )
            guard !worked, mutedActorIDs.contains(actor.id) == muted else { return }
            if muted { mutedActorIDs.remove(actor.id) } else { mutedActorIDs.insert(actor.id) }
            ActorAudioPreferencesStore.shared.syncVoiceMuted(!muted, for: actor.id)
        }
    }

    /// Persists a peer identity rename canonically through service `POST /api/peers/{canonicalKey}/identity`
    /// (`name_locked: true`). False: it wasn't kept.
    @MainActor
    @discardableResult
    func persistPeerIdentityRename(canonicalKey: String, name: String) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return false }
        return await postPeerIdentity(canonicalKey, [
            "call_name": trimmed,
            "name": trimmed,
            "name_locked": true,
        ])
    }

    /// Gives an AI its picture, "set/name", or with no words takes it back. The same way as a rename.
    @MainActor
    func setCharacter(of actor: ActorSeen, to character: String) {
        if let index = actors.firstIndex(where: { $0.id == actor.id }) {
            actors[index].character = character.isEmpty ? nil : character
        }
        Task { @MainActor [weak self] in
            _ = await self?.postPeerIdentity(actor.canonicalKey ?? actor.id, ["character": character])
        }
    }

    /// Writes to who an AI is (`POST /api/peers/{canonicalKey}/identity`). False when the service didn't take it.
    @MainActor
    private func postPeerIdentity(_ canonicalKey: String, _ body: [String: Any]) async -> Bool {
        // Appending encodes the key. Encoded here too, the service saved "t3:…" under "t3%3A…" and said yes.
        let url = ScreenLayerHostController.serviceURL().appendingPathComponent("api/peers/\(canonicalKey)/identity")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        var succeeded = false
        if let customTransport = peerTransport {
            if let (_, resp) = try? await customTransport(req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                succeeded = true
            }
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 3.0
            cfg.timeoutIntervalForResource = 4.0
            cfg.connectionProxyDictionary = [:]
            let urlSession = URLSession(configuration: cfg)
            defer { urlSession.finishTasksAndInvalidate() }
            if let (_, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<300).contains(http.statusCode) {
                succeeded = true
            }
        }
        return succeeded
    }

    /// Renames a peer seat (1 to 40 characters), routing through service `POST /api/peers/{canonicalKey}/identity`
    /// and updating local `actors` immediately so the popover row reflects the new name.
    @discardableResult
    func renameActor(_ actor: ActorSeen, to rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return false }
        let canonical = actor.canonicalKey ?? actor.id
        if let idx = actors.firstIndex(where: { $0.id == actor.id }) {
            actors[idx].name = trimmed
        }
        Task { @MainActor [weak self] in
            guard let self, await !self.persistPeerIdentityRename(canonicalKey: canonical, name: trimmed) else { return }
            if let i = self.actors.firstIndex(where: { $0.id == actor.id && $0.name == trimmed }) { self.actors[i].name = actor.name }
            self.peerDispatchError = "That name wasn't saved. Make sure xdive is running."
        }
        return true
    }

    private func speakerFace(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        if activeSpeakerName?.caseInsensitiveCompare(name) == .orderedSame, let id = activeSpeakerId, !id.isEmpty { return id }
        if activeProfileName.caseInsensitiveCompare(name) == .orderedSame { return activeProfileName }
        return actors.first { $0.id.hasPrefix("human:") && $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
    }

    private func clearSpeech() {
        speechExpiry?.cancel()
        speechExpiry = nil
        guard let line = overlay.model.spoken else { return }
        if let notice = line.notice, whoGotIt == notice { whoGotIt = nil }
        overlay.model.spoken = nil
    }

    private func showSpeech(_ line: BuddyModel.Speech, clearAfter: Duration = .seconds(5)) {
        clearSpeech()
        overlay.model.spoken = line
        if let notice = line.notice {
            overlay.model.transcript("")
            whoGotIt = notice
        }
        speechExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: clearAfter)
            if !Task.isCancelled { self?.clearSpeech() }
        }
    }

    @MainActor
    func handleVoiceGateRejected(
        _ event: VoiceGateRejectedEvent = VoiceGateRejectedEvent(),
        clearAfter: Duration = .seconds(5)
    ) {
        let show = takesTurns || isHeard
        forgetWhatWasForNobody()
        guard show else { return }
        let ids = whoHearsHere?.who ?? []
        let listener = ids.count == 1 ? actors.first { $0.id == ids[0] }.map { ActiveActors.shortName(for: $0.name) } : nil
        showSpeech(.init(keptOut: event.words, from: listener), clearAfter: clearAfter)
    }

    /// Presents a clean macOS prompt to rename any teammate chip directly from the popover.
    func promptRenameActor(_ actor: ActorSeen) {
        Task { @MainActor in if let name = await Self.newName(for: ActiveActors.shortName(for: actor.name), id: actor.id) { _ = renameActor(actor, to: name) } }
    }

    /// Asks what an AI is called from now on. Nil: nothing changes.
    static func newName(for name: String, id: String? = nil) async -> String? {
        let asked = await BigQuestionWindow.ask(BigQuestionWords("What do you want to call \(name)?", press: "Save", later: "Cancel"), field: "A name", text: name, atMost: 40) { BigQuestionThing.face(id ?? name) }
        let new = asked.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return asked.answer == .press && !new.isEmpty && new != name ? new : nil
    }
}

extension Step {
    /// Plain words for a command line ("click 712 116" -> "Clicked").
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return "Typed \"\(t)\""
        case .click: return "Clicked"
        case .double: return "Double-clicked"
        case .press(let k): return "Pressed \(k.joined(separator: "+"))"
        case .scroll: return "Scrolled"
        case .drag: return "Dragged"
        case .move: return "Moved"
        case .wait(let ms): return "Waited \(ms) ms"
        case .say(let t): return "Said \"\(t)\""
        case .done(let t): return t.isEmpty ? "Done" : t
        case .inspect: return "Looked closer"
        case .pressElement: return "Pressed"
        case .typeElement(_, let t): return "Typed \"\(t)\""
        case .focusElement: return "Focused"
        case .open(let name): return "Opened \(name)"
        case .pointAt(_, _, let l), .pointElement(_, let l): return l.isEmpty ? "Pointed" : "Pointed at \"\(l)\""
        case .screenLayer(let op): return op.historySummary
        case .clearInk: return "Cleared the drawings"
        default: return line
        }
    }
}

enum HistoryStore {
    /// Off for `--self-test`: its dry run never reads or joins the user's history.
    static var enabled = true

    /// Canonical xdive Application Support history path (`~/Library/Application Support/xdive/history.json`).
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("xdive")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }

    /// Legacy Application Support history path kept for read fallback during migration.
    static var legacyURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return XdiveDataMove.legacyHistoryURL(appSupport: appSupport)
    }

    static func load() -> [TaskRecord] {
        guard enabled else { return [] }
        return load(from: url, legacy: legacyURL)
    }

    /// Reads tasks from `primary` (`xdive/history.json`) and merges any unique records
    /// still present at `legacy`, ordered newest-first.
    static func load(from primary: URL, legacy: URL? = nil) -> [TaskRecord] {
        let primaryTasks = decodeTasks(at: primary)
        guard let legacy, legacy != primary else { return primaryTasks }
        let legacyTasks = decodeTasks(at: legacy)
        guard !legacyTasks.isEmpty else { return primaryTasks }
        if primaryTasks.isEmpty { return legacyTasks }
        var seen = Set(primaryTasks.map(\.id))
        var merged = primaryTasks
        for task in legacyTasks where seen.insert(task.id).inserted {
            merged.append(task)
        }
        return merged.sorted { $0.started > $1.started }
    }

    private static func decodeTasks(at fileURL: URL) -> [TaskRecord] {
        guard let d = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []
    }

    static func save(_ t: [TaskRecord], session: String?) {
        guard enabled else { return }
        if let d = try? JSONEncoder().encode(TaskBook.retainingHistory(t, session: session)) {
            try? d.write(to: url, options: .atomic)
        }
    }
}

/// What macOS allows this app, for whoever looks again and again, as the steps and a tour do: its last answer, at once. The answer comes
/// from another program, on a busy Mac after 50 ms and more, so it's asked beside the main thread, twice a second at most.
@MainActor final class LivePermissions {
    private let ask: () -> InputReadiness.Permissions
    private var last: InputReadiness.Permissions
    private var at = ProcessInfo.processInfo.systemUptime, isAsking = false

    init(_ ask: @escaping () -> InputReadiness.Permissions) { (self.ask, last) = (ask, ask()) }

    var now: InputReadiness.Permissions {
        if !isAsking, ProcessInfo.processInfo.systemUptime - at > 0.5 {
            isAsking = true
            let ask = ask
            Task {
                last = await Task.detached { ask() }.value
                (at, isAsking) = (ProcessInfo.processInfo.systemUptime, false)
            }
        }
        return last
    }
}

/// Permission checks; none of these prompt.
enum PermissionsModel {
    /// This app's grants as `InputReadiness` reads them (no prompt).
    static var current: InputReadiness.Permissions {
        let mic: InputReadiness.Microphone = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .allowed
        case .denied: .denied
        case .restricted: .restricted
        default: .notAsked
        }
        return InputReadiness.Permissions(screenRecording: CGPreflightScreenCaptureAccess(),
                                          accessibility: AXIsProcessTrusted(), microphone: mic)
    }
    static func open(_ pane: String) {
        // macOS lists an app under a privacy setting only after the app has asked for it.
        switch pane {
        case "Privacy_Microphone":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
                return
            }
        case "Privacy_ScreenCapture":
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case "Privacy_Accessibility":
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        case "Privacy_Camera":
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { _ in }
                return
            }
        default: break
        }
        if let u = link(to: pane) { NSWorkspace.shared.open(u) }
    }
    static func link(to pane: String) -> URL? { URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") }
}

struct DropFile: Sendable, Equatable {
    let name: String
    let data: Data
    let mime: String

    init(name: String, data: Data, mime: String) {
        self.name = (name as NSString).lastPathComponent
        self.data = data
        self.mime = mime
    }

    init?(_ payload: [String: Any]) {
        guard let name = payload["file_name"] as? String,
              let encoded = payload["file_base64"] as? String,
              let data = Data(base64Encoded: encoded),
              data.count == payload["file_size_bytes"] as? Int else { return nil }
        self.init(name: name, data: data, mime: payload["file_mime_type"] as? String ?? "application/octet-stream")
    }
}

/// One Locket Drop envelope returned by `drop_list` (used by the Popover Drops Inbox).
struct LocketDropItem: Identifiable, Equatable, Sendable {
    let id: String
    let fromActorID: String
    let authorName: String?
    let toActorID: String
    let payloadKind: String
    let text: String?
    let hasImage: Bool
    let file: DropFile?
    let strokeCount: Int
    let deliveredChannel: String
    let acked: Bool
    let createdAt: String?

    init(
        id: String,
        fromActorID: String,
        authorName: String? = nil,
        toActorID: String,
        payloadKind: String,
        text: String?,
        hasImage: Bool,
        file: DropFile? = nil,
        strokeCount: Int,
        deliveredChannel: String,
        acked: Bool,
        createdAt: String?
    ) {
        self.id = id
        self.fromActorID = fromActorID
        self.authorName = authorName
        self.toActorID = toActorID
        self.payloadKind = payloadKind
        self.text = text
        self.hasImage = hasImage
        self.file = file
        self.strokeCount = strokeCount
        self.deliveredChannel = deliveredChannel
        self.acked = acked
        self.createdAt = createdAt
    }

    static func from(dictionary dict: [String: Any]) -> LocketDropItem? {
        guard let dropID = dict["drop_id"] as? String, !dropID.isEmpty else {
            return nil
        }
        let payload = dict["payload"] as? [String: Any] ?? [:]
        let text = (payload["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let imageBase64 = payload["image_base64"] as? String
        let strokeCount = (payload["stroke_count"] as? NSNumber)?.intValue
            ?? (payload["strokes"] as? [[String: Any]])?.count
            ?? 0
        let rawAuthor = (payload["author_name"] as? String ?? dict["from_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return LocketDropItem(
            id: dropID,
            fromActorID: (dict["from_actor_id"] as? String) ?? "unknown",
            authorName: (rawAuthor?.isEmpty == false) ? rawAuthor : nil,
            toActorID: (dict["to_actor_id"] as? String) ?? "actor:local",
            payloadKind: (dict["payload_kind"] as? String) ?? (dict["kind"] as? String) ?? "note",
            text: (text?.isEmpty == false) ? text : nil,
            hasImage: (imageBase64?.isEmpty == false),
            file: DropFile(payload),
            strokeCount: strokeCount,
            deliveredChannel: (dict["delivered_channel"] as? String) ?? "inbox",
            acked: (dict["acked"] as? Bool) ?? false,
            createdAt: dict["created_at"] as? String
        )
    }

    var senderDisplayName: String {
        if let authorName, !authorName.isEmpty { return authorName }
        let raw = fromActorID.split(separator: ":").last.map(String.init) ?? fromActorID
        return raw.replacingOccurrences(of: "-", with: " ").capitalized
    }

    var summaryText: String {
        if let text, !text.isEmpty { return text }
        if let file { return file.name }
        if hasImage && strokeCount > 0 { return "Photo + \(strokeCount) sketch stroke(s)" }
        if hasImage { return "Photo drop" }
        if strokeCount > 0 { return "Sketch drop (\(strokeCount) stroke(s))" }
        return payloadKind.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

extension CoordinatorDecisionItem {
    var displayQuestion: String {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Waiting for you" : text
    }
}
