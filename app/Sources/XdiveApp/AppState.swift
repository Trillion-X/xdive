import AppKit
import AVFoundation
import Combine
import XdiveClient
import XdiveCore
import Security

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
    var replay = false
    init(text: String, replay: Bool = false) {
        self.text = text
        self.replay = replay
    }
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
    /// Where task memory lives; `--self-test` points it at its own folder.
    static var memoryDirectory = MemoryStore.defaultDirectory
    static let shared = AppState(memory: MemoryStore(directory: memoryDirectory))

    @Published var mode: InputMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "mode")
            if mode != oldValue, let active = session {
                active.close()
                session = nil
                status = .off
                cancelFirstLook("Stopped: the mode changed.")
                // Live sends no request that would reconnect: without a new
                // session its open mic would stream to nothing.
                if live { connect() }
            }
        }
    }
    @Published var brainURL: String { didSet { defaults.set(brainURL, forKey: "brainURL") } }
    @Published var provider: String {
        didSet {
            defaults.set(provider, forKey: "provider")
            if !pickingFirstModel { providerPickedForMe = false }  // the user chose: never picked again
        }
    }
    @Published var model: String {
        didSet {
            defaults.set(model, forKey: "model")
            if !pickingFirstModel { providerPickedForMe = false }  // a typed model is kept at the next launch too
        }
    }
    /// The provider came from `ModelChoice.firstWorking`, not from the user,
    /// so a better one found later (a Codex sign-in, a pulled Ollama model)
    /// may replace it. Any choice the user makes clears it.
    var providerPickedForMe: Bool {
        get { defaults.object(forKey: "providerPickedForMe") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "providerPickedForMe") }
    }
    var pickingFirstModel = false
    @Published var driveConsent: Bool { didSet { defaults.set(driveConsent, forKey: "driveConsent"); if !driveConsent && mode == .drive { mode = .background } } }
    /// Ask before sending, deleting, paying or entering credentials (default
    /// on). Off: xdive asks only before quitting an app or closing a window
    /// or tab. Sent to the brain in session.create.
    @Published var confirmRisky: Bool { didSet { defaults.set(confirmRisky, forKey: "confirmRisky"); captureChanged(oldValue != confirmRisky) } }
    @Published var countdown: Int {
        didSet {
            let clamped = min(10, max(1, countdown))
            if clamped != countdown {
                countdown = clamped
                return
            }
            defaults.set(countdown, forKey: "countdown")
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
    /// bundled `screen-look-presets.json`). Switching updates Popover, Settings, Onboarding,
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
                window.contentView?.needsDisplay = true
                window.contentView?.layoutSubtreeIfNeeded()
                window.viewsNeedDisplay = true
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
    /// Source-compatible alias for `showFloatingVoiceOrb`.
    var showBuddy: Bool {
        get { showFloatingVoiceOrb }
        set { showFloatingVoiceOrb = newValue }
    }
    @Published var followCursor: Bool { didSet { defaults.set(followCursor, forKey: "followCursor"); overlay.model.followPointer = followCursor } }
    @Published var speed: Double { didSet { defaults.set(speed, forKey: "speed") } }
    @Published var letModelSeeXdive: Bool { didSet { defaults.set(letModelSeeXdive, forKey: "seeXdive") } }
    /// Screen Layer (Settings > General): the model may draw marks on screen, sees
    /// the Screen Layer in full-screen frames (on by default), and the companion glides at this speed.
    @Published var drawingOn: Bool {
        didSet { defaults.set(drawingOn, forKey: "drawingOn"); overlay.screenLayer.setPaused(!drawingOn) }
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
    @Published var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    /// `screen` (default): the whole display goes to the model. `app`: Private
    /// mode, only `privateApp`'s windows.
    @Published var captureMode: CaptureMode { didSet { defaults.set(captureMode.rawValue, forKey: "captureMode"); captureChanged(oldValue != captureMode) } }
    @Published var privateApp: String { didSet { defaults.set(privateApp, forKey: "privateApp"); captureChanged(oldValue != privateApp && captureMode == .app) } }
    /// The companies the user accepted in the disclosure (what xdive
    /// sends, and to whom). Stored as a set, so turning Live on or switching
    /// the model to a company not in it asks again before any frame or audio
    /// goes there.
    @Published var consent: Disclosure.Consent {
        didSet { defaults.set(consent.stored, forKey: "disclosureRecipients") }
    }
    /// Live was asked for, but its company is not accepted yet: the
    /// disclosure names it, and accepting turns Live on.
    @Published var wantsLive = false
    /// Who receives data right now (with the Live model while Live is on or asked for).
    var shownRecipients: [String] { recipients(includeLive: live || wantsLive) }
    /// Accepted, and the acceptance covers everyone who would receive data now.
    /// No frame is sent before this (connect() waits for it).
    var disclosureAccepted: Bool { consent.covers(shownRecipients) }
    /// Set when something wanted to connect before the disclosure was accepted.
    @Published var needsDisclosure = false
    /// Shows the disclosure window (set by the app delegate).
    var showDisclosure: () -> Void = {}

    @Published var autoStartBrain: Bool { didSet { defaults.set(autoStartBrain, forKey: "autoStartBrain") } }
    /// Settings > Startup: check GitHub for a signed newer release once a day.
    /// Off by default: until it is on, or the user clicks "Check for Updates...",
    /// xdive makes no update request. It only tells; it never downloads by itself.
    @Published var updateDaily: Bool { didSet { defaults.set(updateDaily, forKey: "updateDailyCheck") } }
    /// Set by the update controller: one line in the popover when the daily check found a release.
    @Published var updateNote: String?
    /// Told after each brain start (updates: two failures in a row offer the previous version).
    var brainHealth: (Bool) -> Void = { _ in }
    /// The popover's "Download…" on the update note (set by the app delegate).
    var openUpdate: () -> Void = {}
    /// "Voice stays on this Mac": speech-to-text on a local Whisper server (README: Voice that stays on your Mac).
    @Published var voiceLocal: Bool { didSet { defaults.set(voiceLocal, forKey: "voiceLocal") } }
    /// Spoken language, ISO 639-1 ("" = detect).
    @Published var voiceLanguage: String { didSet { defaults.set(voiceLanguage, forKey: "voiceLanguage") } }
    /// "Only my voice" speaker-ID lock in Always-On Live mode (synced with brain `voice_gate_set`).
    @Published var voiceGateEnabled: Bool { didSet { defaults.set(voiceGateEnabled, forKey: "voiceGateEnabled") } }
    /// Display name of the active personal profile (Settings > Profiles).
    @Published var activeProfileName: String { didSet { defaults.set(activeProfileName, forKey: "activeProfileName") } }
    /// How much pointer motion counts as "you took control" in Drive and Dry-run.
    @Published var pointerTolerance: PointerTolerance {
        didSet {
            defaults.set(pointerTolerance.rawValue, forKey: "pointerTolerance")
            if pointerTolerance != oldValue, session != nil { connect() }  // the input tap reads it at session start
        }
    }

    // Spoken replies (Settings > Voice). Applied to the next session.
    @Published var voiceOn: Bool { didSet { defaults.set(voiceOn, forKey: "voiceOn"); speechChanged() } }
    @Published var voiceEngine: SpeechSettings.Engine { didSet { defaults.set(voiceEngine.rawValue, forKey: "voiceEngine"); speechChanged() } }
    @Published var voiceName: String { didSet { defaults.set(voiceName, forKey: "voiceName"); speechChanged() } }
    @Published var voiceRate: Double { didSet { defaults.set(voiceRate, forKey: "voiceRate"); speechChanged() } }

    /// The Live model's voice plays only with Speak replies on (opt-in, off by
    /// default) and never in a quiet session.
    var liveVoice: Bool { voiceOn && !quietSessions }

    var speechSettings: SpeechSettings {
        SpeechSettings(enabled: voiceOn, engine: voiceEngine, voice: voiceName.isEmpty ? nil : voiceName, rate: voiceRate)
    }

    /// The running session keeps its engine; swap it for the new settings.
    func speechChanged() {
        session?.speakLive = liveVoice
        session?.setSpeech(speechSettings, key: { KeychainStore.read(account: "OPENAI_API_KEY") })
    }

    /// "Play a test reply" (onboarding and Settings > Voice): one fixed line in
    /// the picked voice. No microphone, no brain. The cloud voice sends only
    /// this line to OpenAI, and only with its key saved; otherwise it plays on this Mac.
    static let testReplyText = "Hi, I'm xdive. Hold the talk keys and tell me what to do."
    var testVoice: SpeechEngine?

    func playTestReply(_ text: String = AppState.testReplyText) {
        testVoice?.stop()
        var s = speechSettings
        s.enabled = true
        testVoice = Speech.make(s, openAIKey: { KeychainStore.read(account: "OPENAI_API_KEY") })
        testVoice?.speak(text)
    }

    /// Opens onboarding again (Settings > General). Set by the app delegate.
    var runOnboarding: () -> Void = {}

    /// Opens the interactive guided tour (Settings > General). Set by the app delegate.
    var openInteractiveGuide: () -> Void = {}

    /// Opens the Drawing & Layers toolbar (⌘⇧D). Set by the app delegate.
    var openDrawingAndLayersToolbar: () -> Void = {}

    /// Handles chrome/host trigger operations (`undock`, `dock`, `toggle_dock`, `show_everyone`, `view_surfaces`).
    var onChromeTrigger: ((String, [String: JSONValue]) -> Void)?

    /// Opens the `1 / K / All` live actor surface viewer window for the given actors (empty = All).
    var onOpenSurfaceViewer: (([ActorSeen]) -> Void)?

    /// Opens or focuses the floating Coordinator Desk panel (`⌘⇧K` or menu bar).
    var onOpenCoordinatorDesk: (() -> Void)?

    /// Streams live voice transcripts, coordinator replies, and typed turns into Coordinator Desk.
    var onDeskTranscript: ((_ role: String, _ text: String, _ partial: Bool, _ modality: String) -> Void)?

    /// Live pending Coordinator decisions auto-polled from `GET /api/decisions` (L083).
    @Published var pendingDecisions: [CoordinatorDecisionItem] = []
    @Published var respondingDecisionIDs: Set<String> = []
    var decisionsBaseURLOverride: URL?
    var decisionsTransport: ((URLRequest) async throws -> (Data, URLResponse))?
    var decisionPollIntervalSeconds: TimeInterval = 5.0
    var coordinatorDecisionPollTask: Task<Void, Never>?

    /// Active layer selected in the Space Layers switcher (V80-2).
    @Published var activeSpaceLayerID: String?

    /// Brief, non-intrusive 2.5 s notice shown when `Only my voice` filters an unmatched utterance.
    @Published var voiceGateNotice: String?
    private var voiceGateNoticeTask: Task<Void, Never>?

    /// Live AI-conjured moment tour launch status (V80-3).
    @Published var isStartingMomentTour: Bool = false
    @Published var momentTourNote: String?

    /// Shared Space Layers (V80-2), Live Screen Sharing (V80-22), and Phase S2 Isolated Actor Surface Streaming Hub.
    @MainActor lazy var spaceLayers: SpaceLayersController = SpaceLayersController(appState: self)
    @MainActor lazy var surfaceShare: LiveSurfaceShareController = LiveSurfaceShareController(appState: self)
    @MainActor lazy var actorSurfaceHub: ActorSurfaceStreamHub = .shared

    /// Plan 2 thin open-DATA controllers (Party presence, Profile triggers, Chimes & schedules, 3-state Gate & spend, Spatial chrome placement).
    @MainActor lazy var partyPresence: PartyPresenceController = PartyPresenceController { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }
    @MainActor lazy var profileTriggers: ProfileTriggersStore = ProfileTriggersStore { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }
    @MainActor lazy var chimesAndSchedules: ChimesAndSchedulesStore = ChimesAndSchedulesStore { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }
    @MainActor lazy var permissionsAndSpend: PermissionsAndSpendStore = PermissionsAndSpendStore { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }
    lazy var surfacePlacementStore: SurfacePlacementStore = SurfacePlacementStore { [weak self] payload in
        guard let self else { return [:] }
        return try await self.controlSocketSend(self.controlSocketPath, payload, 4.0)
    }

    /// Shortcuts, microphone and memory (one JSON value in UserDefaults).
    @Published var companion: CompanionSettings {
        didSet {
            companion.save(to: defaults)
            if companion.talk != oldValue.talk || companion.stop != oldValue.stop || companion.open != oldValue.open {
                shortcutsChanged?()
            }
            if companion.memoryEnabled != oldValue.memoryEnabled { sendMemory() }
            if companion.talkMode != oldValue.talkMode { talkModeChanged(from: oldTalkMode(oldValue)) }
            if companion.agentVoices != oldValue.agentVoices { sendAgentVoices() }
        }
    }

    private func talkModeChanged(from old: TalkMode) {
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
        switch TalkModes.action(event, mode: talkMode, listening: listening) {
        case .start: startListening()
        case .stop: stopListening()
        case .none: if event == .keyDown { session?.stopSpeaking() }  // the talk shortcut still silences xdive
        }
    }

    /// The voices the brain's voice server speaks in (session.created `voices`); empty when the brain speaks nothing.
    @Published var voices: [VoiceChoice] = []
    /// The agents the brain reports (agents.updated), by the name each goes by.
    @Published var agentNames: [String] = [] {
        didSet { syncOverlayActors() }
    }
    /// The seat each connected agent sits in, by the name the menu lists it under (seats.set edits it).
    @Published var seatsByAgent: [String: SeatSeen] = [:] {
        didSet { syncOverlayActors() }
    }
    /// Every actor row the brain reports (actors.updated), in the order sent: the Teammates list.
    @Published var actors: [ActorSeen] = [] {
        didSet { syncOverlayActors() }
    }
    /// Injectable local brain control socket transport (defaults to `BrainControlSocketClient.send`).
    var controlSocketSend: (_ socketPath: String, _ payload: [String: Any], _ timeoutSeconds: Double) async throws -> [String: Any] = BrainControlSocketClient.send

    var connectedActorNames: Set<String> {
        Set(agentNames).union(seatsByAgent.keys)
    }

    var controlSocketPort: Int {
        if let port = brain.listeningPort { return port }
        if let port = URL(string: brainURL)?.port { return port }
        return 8765
    }

    var controlSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/control-\(controlSocketPort).sock").path
    }

    private func syncOverlayActors() {
        let connected = connectedActorNames
        if overlay.model.connectedActorNames != connected {
            overlay.model.connectedActorNames = connected
        }
        if overlay.model.activeActors != actors {
            overlay.model.activeActors = actors
        }
        overlay.floatingActorActions.syncActors(actors, connectedNames: connected)
    }
    /// xdive's own planner speaks under this name (the brain's PLANNER_NAME), so it has a voice of its own too.
    static let ownAgentName = "xdive"
    /// Every agent the menu offers a voice for: xdive itself, the ones there now, and any with a saved voice.
    var agentsWithVoices: [String] {
        var out = [Self.ownAgentName]
        for name in agentNames + (companion.agentVoices ?? [:]).keys.sorted() where !out.contains(name) { out.append(name) }
        return out
    }
    /// The voice an agent speaks in: its pick, else the server's default.
    func voice(of agent: String) -> String? {
        companion.agentVoices?[agent] ?? voices.first { $0.default }?.id
    }
    func setVoice(_ voice: String, of agent: String) {
        var picks = companion.agentVoices ?? [:]
        picks[agent] = voice
        companion.agentVoices = picks
    }
    func sendAgentVoices() { session?.setVoices(companion.agentVoices ?? [:]) }

    private func startIfAlwaysListening() {
        if status == .connected, !listening { talk(.connected) }
    }

    /// The Mac woke, its default microphone changed, or the open microphone stopped delivering sound: a talk mode
    /// that opens on `woke` opens the microphone again, so hands-free never stays closed without the person asking.
    func microphoneMayWorkAgain() {
        if status == .connected, !live { talk(.woke) }
    }
    /// Set by the app delegate: re-register the global shortcuts.
    var shortcutsChanged: (() -> Void)?
    /// A shortcut another app or macOS already holds, in plain words.
    @Published var shortcutNote: String?
    /// Why the open shortcut does not work on this Mac (set when shortcuts
    /// are registered); nil when it works. Settings and onboarding show it.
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
    let memory: MemoryStore
    let loginItem: LaunchAtLogin
    let microphones: AudioInputListing
    var pasteboard: PasteboardWriting = SystemPasteboard()

    @Published var status: ConnectionStatus = .off
    @Published var label: BuddyState = .idle
    @Published var tasks: [TaskRecord] = []
    @Published var draft = ""
    @Published var listening = false
    @Published var live = false
    @Published var liveDetail: String?
    /// The model that transcribes on this Mac (LocalSpeechModel id); "" = in the cloud.
    @Published var speechModel: String {
        didSet {
            guard speechModel != oldValue else { return }
            defaults.set(speechModel, forKey: "speechModel")
            brainSettingsChanged()
        }
    }
    @Published var liveProvider: String { didSet { defaults.set(liveProvider, forKey: "liveProvider") } }
    /// One line about the brain: who runs it, or what went wrong, in plain words.
    @Published var brainNote: String?
    /// "Use my ChatGPT plan": is the user's Codex CLI there and signed in (category only).
    @Published var chatgptSignIn: ChatGPTPlan.SignIn = .unchecked
    /// Onboarding's "Signed in on this Mac": each agent CLI's own status check (category only).
    @Published var agentAccounts: [AgentCLI: AgentAccount] = [:]
    /// The onboarding page a first run left off on (`OnboardingStep.key`), so a
    /// relaunch (macOS asks to quit and reopen after Screen Recording) resumes there.
    var onboardingResumeStep: String? {
        get { defaults.string(forKey: "onboardingStep") }
        set { defaults.set(newValue, forKey: "onboardingStep") }
    }
    /// The first-run dry run: nil = not run, else what happened.
    @Published var demo: DemoState = .idle
    /// The first look (onboarding's agent page): running now. While it is,
    /// sessions capture nothing and the brain runs the Demo model with no key.
    var firstLook = false
    /// What the first look did, for the agent page.
    @Published var firstLookState: DemoState = .idle
    /// Milliseconds from the button to the task's end, shown on the agent page.
    @Published var firstLookMS: Int?
    var firstLookTaskID: String?
    var firstLookStarted: TimeInterval?

    enum DemoState: Equatable { case idle, running, done(planned: Int, said: String), failed(String) }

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
    /// Is a key saved for this account (existence only); `--shot` answers without the Keychain.
    var keyIsSaved: (String) -> Bool = { AppState.keyPresence.has($0) }
    /// Remembered for a few seconds: the popover's model card asks on every redraw.
    static let keyPresence = KeyPresence(lookup: { KeychainStore.has(account: $0) })
    /// This app's own grants, read without prompting; replaced in tests.
    var readPermissions: () -> InputReadiness.Permissions = { PermissionsModel.current }
    /// Models Ollama has pulled on this Mac (loopback only, no proxy); replaced in tests.
    lazy var listOllamaModels: (@escaping ([String]) -> Void) -> Void = { [unowned self] done in
        AppState.pulledOllamaModels(baseURL: self.localBaseURL, done: done)
    }
    /// `codex login status` into `chatgptSignIn`; replaced in tests (no process runs).
    lazy var checkCodexSignIn: (@escaping () -> Void) -> Void = { [unowned self] done in
        self.checkChatGPTPlan(then: done)
    }
    /// "Sign in with ChatGPT": where `codex login` stands.
    @Published var chatgptSigningIn: ChatGPTPlan.SignInProgress = .idle
    var cancelChatGPTSignIn: (() -> Void)?
    /// Runs `codex login`; replaced in tests (no process, no browser). Calls
    /// `page` with a sign-in link it printed and `done(exit code, timed out)`
    /// on the main queue; returns a cancel action.
    lazy var runCodexLogin: (CodexLaunch, @escaping (URL) -> Void, @escaping (Int32?, Bool) -> Void) -> () -> Void
        = { launch, page, done in AppState.codexLogin(launch, page: page, done: done) }
    /// Where `codex` is and what it runs with; nil when it is not installed. Replaced in tests.
    lazy var findCodex: () -> CodexLaunch? = { AppState.codexLaunch() }
    /// Restart our brain so its Codex app-server reads a new sign-in; replaced in tests.
    lazy var restartBrainForNewSignIn: () -> Void = { [unowned self] in
        DispatchQueue.global().async { [self] in
            brain.stop()
            DispatchQueue.main.async { self.connect() }  // connect() still waits for the disclosure
        }
    }
    /// Writes what the app found for `xdive-client doctor`; replaced in tests so no file is written.
    var recordReadiness: (InputReadiness.Status) -> Void = { InputReadiness.write($0) }
    /// `--self-test` sessions: no screen capture (plain gray frames instead),
    /// no input tap, no Drop flight and no voice, so its dry run asks for no
    /// permission, records nothing, draws nothing on screen and stays silent.
    var quietSessions = false
    var pendingText: [PendingText] = []
    var forcedMode: InputMode?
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
    private var audioWarningShowing = false
    static let noAudioWarning = "No microphone audio"
    var confirmStarted: [String: Date] = [:]
    /// The brain session task and command ids belong to (set on connect).
    var brainSession: String?

    /// `store`: where settings persist (default: `AppState.store`, read once here).
    init(store: UserDefaults = AppState.store, memory: MemoryStore = MemoryStore(),
         loginItem: LaunchAtLogin = LaunchAtLogin(), microphones: AudioInputListing = CoreAudioInputs(),
         mic: any MicrophoneStreaming = MicStreamer()) {
        self.defaults = store
        self.overlay = OverlayController(model: BuddyModel(defaults: store))
        self.memory = memory
        self.loginItem = loginItem
        self.microphones = microphones
        self.mic = mic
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
        if let saved = d.string(forKey: "provider") {
            provider = saved
            model = d.string(forKey: "model") ?? BrainLaunch.provider(named: saved).defaultModel
        } else if Self.existingInstall(d) {
            // An install from before the first-model pick saved the provider
            // only when it changed: its implicit choice was OpenAI. Keep it
            // (and save it), so the consent it gave names the same company.
            let kept = d.string(forKey: "model") ?? "gpt-6-luna"
            provider = "OpenAI"
            model = kept
            d.set("OpenAI", forKey: "provider")
            d.set(kept, forKey: "model")
        } else {
            // Never chosen: the first model that works with what is already on
            // this Mac (saved keys now; the Codex and Ollama checks refine it
            // in pickFirstModel). Nothing is sent before the disclosure names
            // this provider's company.
            let first = ModelChoice.firstWorking(keySaved: { AppState.keyPresence.has($0) }, chatgpt: .unchecked,
                                                 ollamaModels: [])
            provider = first.provider
            model = first.model
            // didSet does not run in init: save the pick, or the next launch
            // would see an existing install and fall back to OpenAI.
            d.set(first.provider, forKey: "provider")
            d.set(first.model, forKey: "model")
            d.set(true, forKey: "providerPickedForMe")
        }
        driveConsent = d.bool(forKey: "driveConsent")
        confirmRisky = d.object(forKey: "confirmRisky") as? Bool ?? true
        let storedCountdown = d.object(forKey: "countdown") as? Int ?? 3
        countdown = min(10, max(1, storedCountdown))
        appearanceMode = AppAppearanceMode(rawValue: d.string(forKey: "appearanceMode") ?? "") ?? .system
        let storedLook = d.string(forKey: "screenLookID") ?? ScreenLookCatalog.defaultLookID
        screenLookID = Theme.preset(id: storedLook)?.id ?? ScreenLookCatalog.defaultLookID
        showFloatingVoiceOrb = d.object(forKey: "showFloatingVoiceOrb") as? Bool ?? false
        followCursor = d.object(forKey: "followCursor") as? Bool ?? false
        speed = d.object(forKey: "speed") as? Double ?? 0.5
        letModelSeeXdive = d.object(forKey: "seeXdive") as? Bool ?? d.bool(forKey: "seeOwnWindows")
        drawingOn = d.object(forKey: "drawingOn") as? Bool ?? true
        drawingsVisible = d.object(forKey: "drawingsVisible") as? Bool ?? true
        cursorSpeed = Theme.Buddy.Speed(rawValue: d.string(forKey: "cursorSpeed") ?? "") ?? .normal
        onboarded = d.bool(forKey: "onboarded")
        captureMode = CaptureMode(rawValue: d.string(forKey: "captureMode") ?? "") ?? .defaultMode
        privateApp = d.string(forKey: "privateApp") ?? ""
        consent = Disclosure.Consent()
        speechModel = LocalSpeechModel.named(d.string(forKey: "speechModel"))?.id ?? ""
        liveProvider = LiveProviders.forApp(d.string(forKey: "liveProvider"))
        autoStartBrain = d.object(forKey: "autoStartBrain") as? Bool ?? true
        updateDaily = d.bool(forKey: "updateDailyCheck")  // off unless turned on
        voiceLocal = d.bool(forKey: "voiceLocal")
        voiceLanguage = d.string(forKey: "voiceLanguage") ?? ""
        voiceGateEnabled = d.object(forKey: "voiceGateEnabled") as? Bool ?? true
        activeProfileName = d.string(forKey: "activeProfileName") ?? ""
        // Answers are written on screen; speaking them is opt-in (off until turned on).
        voiceOn = d.object(forKey: "voiceOn") as? Bool ?? false
        voiceEngine = SpeechSettings.Engine(rawValue: d.string(forKey: "voiceEngine") ?? "") ?? .voiceServer  // cloud is opt-in
        voiceName = d.string(forKey: "voiceName") ?? ""
        voiceRate = d.object(forKey: "voiceRate") as? Double ?? 0.5
        pointerTolerance = PointerTolerance(rawValue: d.string(forKey: "pointerTolerance") ?? "") ?? .standard
        tasks = HistoryStore.load()
        // Before the set existed a plain flag was stored. An old `true`
        // counts as accepted for the current recipients (Live off): turning
        // Live on, or a new company, asks again.
        consent = Disclosure.Consent.load(stored: d.stringArray(forKey: "disclosureRecipients"),
                                          legacyAccepted: d.bool(forKey: "disclosureAccepted"),
                                          legacyRecipients: { self.recipients(includeLive: false) })
        if d.object(forKey: "disclosureAccepted") != nil {
            d.set(consent.stored, forKey: "disclosureRecipients")
            d.removeObject(forKey: "disclosureAccepted")
        }
        if talkMoved { talkMovedNote = SystemShortcuts.movedNote() }
        Theme.Buddy.speed = cursorSpeed  // didSet does not run in init
        overlay.model.visible = showFloatingVoiceOrb
        overlay.model.followPointer = followCursor
        let initialPreset = Theme.selectLook(screenLookID, notify: false)
        overlay.screenLayer.setTheme(Theme.webThemePayload(for: initialPreset.id, isDark: effectiveIsDark))
        overlay.screenLayer.setVisibleToModel(drawingsVisible)
        if !drawingOn { overlay.screenLayer.setPaused(true) }
        overlay.screenLayer.onBridgeEvent = { [weak self] type, payload in
            guard let self else { return }
            if type == "decision:respond" {
                if (payload["choice_kind"] as? String) == "jump_to_worker",
                   let workerID = payload["worker_id"] as? String,
                   !workerID.isEmpty {
                    let matched = self.actors.first(where: {
                        $0.id.caseInsensitiveCompare(workerID) == .orderedSame
                            || $0.name.caseInsensitiveCompare(workerID) == .orderedSame
                    })
                    self.onOpenSurfaceViewer?(matched.map { [$0] } ?? self.actors)
                }
                Task { @MainActor [weak self] in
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

    var providerSpec: String { BrainLaunch.spec(provider: provider, model: model) }

    /// Voice flags for the brain we start (a brain someone else runs keeps its own).
    /// The voice is set to stay on this Mac: the Whisper server or a speech
    /// model downloaded in Settings > Voice. Live, which streams the mic, stays off.
    var voiceKeptLocal: Bool { voiceLocal || !speechModel.isEmpty }
    var brainArguments: [String] {
        BrainLaunch.Voice(local: voiceLocal, language: voiceLanguage, model: speechModel,
                          answerRoutes: BrainLaunch.bundledAnswerRoutesFile(
                              bundlePath: Bundle.main.bundlePath,
                              exists: { FileManager.default.fileExists(atPath: $0) }) ?? "").serveArguments
    }

    /// What the connected brain says about its speech-to-text
    /// (`session.created.voice_local`); nil before it says so or for an older brain.
    @Published var brainReportsVoiceLocal: Bool?
    /// The planner, safety check and speech-to-text the connected brain
    /// reported (`session.created`; speech-to-text only when it leaves the
    /// Mac). A brain the app did not start can use other companies than the
    /// settings say, so the disclosure names these too (public #1250).
    @Published var brainReportsSpecs: [String] = []

    /// True only when the connected brain reported that the voice stays on
    /// this Mac: what the disclosure says, and what drops the Live model's
    /// company from the recipients. The setting alone never counts.
    var voiceStaysLocal: Bool { BrainLaunch.Voice.staysLocal(brainReported: brainReportsVoiceLocal) }

    /// "Voice stays on this Mac" turned on or off: Live streams the microphone
    /// to its model, so turning it on ends Live; then restart our brain.
    func setVoiceLocal(_ on: Bool) {
        voiceLocal = on
        if on && live { endLive(notify: true) }
        brainSettingsChanged()
    }

    // MARK: - What leaves the Mac

    /// Who receives data: the model's company, the Live model's (only while
    /// Live is on), OpenAI when its key is saved (speech-to-text and the
    /// safety check), and whoever the connected brain reported it uses.
    func recipients(includeLive: Bool) -> [String] {
        Disclosure.recipients(provider: provider, model: model, liveProvider: includeLive ? LiveProviders.forApp(liveProvider) : nil,
                              openAIKey: KeychainStore.has(account: "OPENAI_API_KEY"), localBaseURL: localBaseURL,
                              voiceLocal: voiceStaysLocal, decider: deciderSpec,
                              brainSpecs: brainReportsSpecs,
                              baseURL: { self.brainBaseURL(vendor: $0) })
    }

    /// Where the Local (Ollama) model runs, as the brain will read it.
    var localBaseURL: String? { brainBaseURL(vendor: "ollama") }

    /// What the connected brain says its safety checker is
    /// (`session.created.decider`); nil before it says so.
    @Published var brainReportsDecider: String?

    /// The safety checker: what the connected brain reported, else what the
    /// brain the app starts will read (environment, then its config file).
    var deciderSpec: String? {
        if let reported = brainReportsDecider { return reported }
        return Disclosure.deciderSpec(env: ProcessInfo.processInfo.environment, configText: brainConfigText)
    }

    var brainConfigText: String? {
        let primary = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/config.toml")
        if let text = try? String(contentsOf: primary, encoding: .utf8) { return text }
        let legacy = XdiveDataMove.legacyConfigURL(fileName: "config.toml")
        return try? String(contentsOf: legacy, encoding: .utf8)
    }

    /// A vendor's custom base URL as the brain will read it (environment, then
    /// its config file); nil for the company's own API. The onboarding key
    /// check sends the key there, as the brain will.
    func brainBaseURL(vendor: String) -> String? {
        Disclosure.baseURL(vendor: vendor, env: ProcessInfo.processInfo.environment, configText: brainConfigText)
    }

    /// Who receives per-app notes (the planner only), named like the disclosure.
    var notesRecipient: String? {
        Disclosure.notesRecipient(provider: provider, model: model, localBaseURL: localBaseURL)
    }

    var disclosureText: String {
        Disclosure.firstRun(recipients: shownRecipients, voiceLocal: voiceStaysLocal, memoryOn: companion.memoryEnabled)
    }

    /// The app Private mode shares, nil when none is picked.
    var sharedApp: String? { privateApp.isEmpty ? nil : privateApp }

    var menuBarActivity: MenuBarActivity {
        MenuBarActivity(label: status == .connected ? label : .idle, microphoneOpen: listening || live)
    }

    /// The streaming indicator line, while connected.
    var sendingText: String {
        Disclosure.indicator(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                             active: menuBarActivity.isActive, voiceLocal: voiceStaysLocal)
    }

    /// Apps Private mode can share: running apps with a Dock icon, not xdive.
    static func shareableApps() -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        let names = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != own }
            .compactMap(\.localizedName)
        return Array(Set(names)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A capture change takes effect on a fresh session.
    func captureChanged(_ changed: Bool) {
        guard changed, session != nil else { return }
        connect()
    }

    func acceptDisclosure() {
        let wanted = needsDisclosure  // something tried to connect before
        let liveWanted = wantsLive
        consent.accept(shownRecipients)
        needsDisclosure = false
        wantsLive = false
        if liveWanted {
            setLive(true)  // connects too when needed
        } else if wanted || !pendingText.isEmpty || demo == .running {
            connect()
        }
    }

    /// Shown under the disclosure when it comes back: the companies added
    /// since the user last agreed (nil on the first run).
    var disclosureNewLine: String? {
        consent.accepted == nil ? nil : Disclosure.newRecipientsLine(consent.unaccepted(shownRecipients))
    }

    var menuBarTitle: String {
        Disclosure.menuBarTitle(capture: captureMode, targetApp: sharedApp, recipients: recipients(includeLive: live),
                                active: menuBarActivity.isActive)
    }

    /// What the session gets: Demo forces dry run whatever the mode switch says.
    var effectiveMode: InputMode {
        BrainLaunch.effectiveMode(requested: forcedMode ?? mode, provider: provider, driveConsent: driveConsent)
    }

    /// Keychain accounts handed to the brain we start, as environment variables
    /// of that process only: the selected provider's, the Live model's, and
    /// OpenAI's (speech-to-text, safety checker). Read only for our own brain.
    var keyAccountsForBrain: [String] {
        BrainLaunch.brainKeyAccounts(provider: provider, liveProvider: LiveProviders.forApp(liveProvider))
    }

    /// What to say when the app uses a brain it did not start.
    var externalBrainNote: String {
        let account = BrainLaunch.provider(named: provider).keyAccount
        return BrainLaunch.externalBrainNote(brainURL: brainURL, provider: provider,
                                             keySaved: account.map { KeychainStore.has(account: $0) } ?? false)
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
        let account = BrainLaunch.provider(named: provider).keyAccount
        let key = account.map { keyIsSaved($0) ? "saved" : "missing" } ?? "not-needed"
        recordReadiness(InputReadiness.Status(checkedAt: Date(), appPath: Bundle.main.bundlePath,
                                              permissions: permissions ?? currentPermissions(), provider: provider,
                                              modelKey: key, talkShortcutProblem: shortcutNote))
    }

    /// Plain-words check before a real run: does the picked provider have a key?
    var missingKey: String? {
        let p = BrainLaunch.provider(named: provider)
        guard let account = p.keyAccount, !KeychainStore.has(account: account) else { return nil }
        return "\(p.name) needs a key. Paste it in Settings > Models."
    }

    var current: TaskRecord? { tasks.first { $0.state == "active" } }
    var recent: [TaskRecord] { Array(tasks.filter { $0.state != "active" }.prefix(3)) }

    // MARK: - Session

    private var connectionAttempt = UUID()

    /// Start the local brain if needed (and allowed), then open the session.
    func connect() {
        reconnectWork?.cancel()  // a connect now replaces a scheduled retry
        reconnectWork = nil
        let attempt = UUID()
        connectionAttempt = attempt
        session?.close()
        session = nil
        brainReportsVoiceLocal = nil  // the next brain says for itself
        brainReportsSpecs = []
        brainReportsDecider = nil
        // Nothing is captured or sent before the user accepted the disclosure.
        // The first look is the one exception: it captures nothing, its brain
        // runs the Demo model with no keys on this Mac (OnboardingFlow.firstLookAllowed).
        guard disclosureAccepted || firstLook else {
            status = .off
            needsDisclosure = true
            showDisclosure()
            return
        }
        guard let url = BrainLaunch.sessionURL(brainURL) else {
            let why = "Enter a valid ws:// or wss:// address in Settings > Brain."
            status = .unreachable(why)
            brainNote = why
            failPending(why)
            endLiveWithoutSession()
            return
        }
        if firstLook, !OnboardingFlow.firstLookAllowed(autoStartBrain: autoStartBrain, brainURL: url.absoluteString,
                                                       sessionOpen: false) {
            status = .off
            failPending("The first look needs xdive to start its own brain on this Mac (Settings > Brain).")
            return
        }
        status = .connecting
        guard autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil else {
            brainNote = brain.running ? nil : externalBrainNote  // keys are never pushed to a brain we did not start
            openSession(at: url)
            return
        }
        brainNote = brain.running ? nil : "Starting the brain"
        ensureBrain(url.absoluteString) { [weak self] outcome in
            // A newer connect() owns the session now; this completion is stale.
            guard let self, self.connectionAttempt == attempt else { return }
            if case .failed = outcome { self.brainHealth(false) } else if outcome == .started { self.brainHealth(true) }
            switch outcome {
            case .started:
                self.brainNote = self.brain.movedNote  // nil unless another program held the port
                self.openSession(at: url)
            case .alreadyRunning where !self.brain.running:
                // Something this app did not start holds the brain's port: it
                // could be another user's process or a sandboxed app, so it
                // gets no session. A brain the user runs
                // on purpose works with "Start the brain automatically" off.
                let why = BrainLaunch.foreignListenerNote(url: url.absoluteString)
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
        let accounts = self.brainAccounts
        let read = self.brainKeys
        self.brain.ensure(brainURL: url, providerSpec: self.brainProviderSpec, arguments: self.brainArguments,
                          keys: { read(accounts) }, done: done)
    }

    /// No session can open (the brain did not start, for example after a
    /// mode change reconnected Live): Live turns off and closes the mic
    /// instead of showing Listening with audio going nowhere.
    private func endLiveWithoutSession() {
        guard live else { return }
        endLive(notify: false)
        overlay.model.showError("No brain to talk to: Live is off")
    }

    /// A key or the model changed: restart the brain we started so it picks them up.
    func brainSettingsChanged() {
        // Before the consent (a brain left from the first look), never connect:
        // connect() would ask for the disclosure, and accepting it would start
        // a capturing session before the permissions page. Stop the brain; the
        // first connect after the consent starts it with the chosen model.
        if !disclosureAccepted && !firstLook {
            if brainIsRunning() { stopOwnBrain() }
            return
        }
        switch BrainLaunch.settingsChange(brainRunning: brainIsRunning(), sessionOpen: session != nil) {
        case .nothing:
            return
        case .reconnect:
            connect()  // re-apply the effective mode (Demo = dry run)
        case .restart:
            DispatchQueue.global().async { [self] in
                brain.stop()
                DispatchQueue.main.async { self.connect() }
            }
        }
    }

    /// Is the brain this app started running; replaced in tests.
    lazy var brainIsRunning: () -> Bool = { [unowned self] in self.brain.running }
    /// Stops the brain this app started, off the main thread; replaced in tests.
    lazy var stopOwnBrain: () -> Void = { [unowned self] in
        DispatchQueue.global().async { self.brain.stop() }
    }

    /// Applies a provider or model change; replaced in tests to count calls.
    lazy var applyBrainSettings: () -> Void = { [unowned self] in self.brainSettingsChanged() }

    /// Onboarding's model cards. On Run onboarding again while connected, the
    /// running brain and session switch to the new model at once, so frames
    /// never keep going to the old company while the menu bar names the new
    /// one; on a first run nothing is connected yet and nothing else happens.
    /// ChatGPT plan restarts through `setUseChatGPTPlan`.
    func chooseModel(_ name: String) {
        providerPickedForMe = false  // the user chose, even the card the app had picked
        if name == ChatGPTPlan.providerName { setUseChatGPTPlan(true); return }
        guard provider != name else { return }
        if name == "Demo" {
            useDemoModel()
        } else {
            provider = name
            model = ModelChoice.preselectedModel(provider: name)
        }
        applyBrainSettings()
    }

    func failPending(_ why: String) {
        pendingText.removeAll()
        if firstLook {
            firstLookState = .failed(why)
            endFirstLook()
            return
        }
        if demo == .running {
            demo = .failed(why)
            forcedMode = nil  // the next session uses the mode the user picked
        }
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
        cfg.confirmCountdown = Double(countdown)
        cfg.captureEnabled = disclosureAccepted
        cfg.pointerTolerance = pointerTolerance
        cfg.capture.includeOwnWindows = letModelSeeXdive
        overlay.setVisibleToCapture(letModelSeeXdive)
        cfg.drawingsVisible = drawingsVisible
        overlay.screenLayer.setVisibleToModel(drawingsVisible)
        cfg.speakLive = liveVoice
        cfg.endOnSilenceMs = talkMode.end_on_silence_ms
        cfg.addressedOnly = talkMode.addressed_only == true
        cfg.speech = speechSettings
        // Read only when the cloud voice is picked; it stays in this process.
        cfg.speechKey = { KeychainStore.read(account: "OPENAI_API_KEY") }
        // Push to talk's last path: Apple's speech, on this Mac only.
        cfg.onDeviceSpeech = AppleOnDeviceSpeech()
        cfg.speechLocale = SpeechFallback.locale(voiceLanguage: voiceLanguage)
        if quietSessions || firstLook {
            cfg = Self.withoutCapture(cfg, drawOnScreen: !quietSessions)
        }
        let s = ClientSession(config: cfg, overlay: overlay)
        wire(s)
        status = .connecting
        session = s
        s.start()
    }

    /// What the app does with a session's events. Separate from opening it,
    /// so tests can drive a session that never connects anywhere.
    func wire(_ s: ClientSession) {
        s.events.connected = { [weak self, weak s] created in
            guard let self, let s, self.session === s else { return }
            self.status = .connected
            self.brainSession = created.session
            self.brainReportsVoiceLocal = created.voice_local
            self.brainReportsDecider = created.decider
            // An older brain reports its planner and checker but not `stt`:
            // its speech-to-text is named as unknown unless the voice stays here.
            let reportsJobs = created.provider != nil || created.decider != nil
            let stt = created.voice_local == true
                ? nil : created.stt ?? (reportsJobs ? Disclosure.unknownSpeechSpec : nil)
            self.brainReportsSpecs = [created.provider, created.decider, stt].compactMap { $0 }
            // The brain sends screen, text or audio to a company the user
            // has not accepted (a hand-started brain with a key in its shell,
            // or a safety checker set outside the config file the app reads):
            // close before anything is sent, and ask with that company named.
            // Queued requests wait for the answer.
            guard self.disclosureAccepted else {
                s.close()
                self.session = nil
                self.status = .off
                if self.live { self.endLive(notify: false) }
                self.needsDisclosure = true
                self.showDisclosure()
                return
            }
            self.rememberedTaskIDs.removeAll()
            self.watchLinks.removeAll()  // task ids restart with each brain session
            if !self.firstLook { self.sendMemory() }  // before any queued request, so its plan gets it
            self.voices = created.speaks == true ? created.voices ?? [] : []
            self.sendAgentVoices()
            self.startIfAlwaysListening()
            let queued = self.pendingText
            self.pendingText.removeAll()
            queued.forEach { self.session?.sendText($0.text, replay: $0.replay) }
            self.replayUtterance(to: s)
            if self.reconnectAttempt > 0 {  // back after a drop: say so
                self.reconnectAttempt = 0
                self.notify(.reconnected, state: .done)
            }
            // A reconnect keeps Live on across both cloud realtime_native and local cascaded_duplex transports.
            if self.live {
                let localCascaded = self.voiceKeptLocal || self.voiceStaysLocal
                s.startLive(provider: localCascaded ? nil : LiveProviders.forApp(self.liveProvider))
            }
            Task { @MainActor [weak self] in
                await self?.refreshPendingDecisions()
            }
        }
        s.events.disconnected = { [weak self, weak s] why in
            // A session we closed on purpose (reconnect, demo) reports late; ignore it.
            guard let self, let s, self.session === s else { return }
            // Only a connection that was up, or a retry, recovers by itself:
            // a session refused before it opened (Drive without Input
            // Monitoring) would only fail again.
            let lost = self.status == .connected || self.reconnectAttempt > 0
            self.status = .unreachable(why)
            self.failPending(why)
            if self.live { self.endLive(notify: false) }
            if lost { self.recover(after: why) }
        }
        s.events.liveState = { [weak self, weak s] l in
            guard let self, let s, self.session === s else { return }
            self.liveDetail = l.error ?? l.provider.map { "\($0.split(separator: ":").last ?? "") · \(Int((l.fps ?? 1).rounded())) fps" }
            if !l.on && self.live { self.endLive(notify: false) }
        }
        s.events.liveTranscript = { [weak self, weak s] t in
            guard let self, let s, self.session === s else { return }
            let partial = !(t.final ?? true)
            self.onDeskTranscript?(t.role, t.text, partial, "voice")
            self.postDeskEventToDaemon(role: t.role, text: t.text, modality: "voice", partial: partial)
        }
        s.events.say = { [weak self] text in
            self?.demoSaid = text
            self?.showAnswer(text)
            self?.onDeskTranscript?("assistant", text, false, "voice")
            self?.postDeskEventToDaemon(role: "assistant", text: text, modality: "voice", partial: false)
        }
        s.events.label = { [weak self] l in
            let next = BuddyState(label: l.label)
            if self?.label != next { self?.label = next }
        }
        // The agents connected now, by the name each answers to (else what its client calls itself): the Voices menu.
        s.events.agents = { [weak self, weak s] agents in
            guard let self, let s, self.session === s else { return }
            let nextNames = agents.map { $0.name ?? $0.kind ?? $0.id }
            if self.agentNames != nextNames { self.agentNames = nextNames }
            var seats: [String: SeatSeen] = [:]
            for agent in agents { if let seat = agent.seat { seats[agent.name ?? agent.kind ?? agent.id] = seat } }
            if self.seatsByAgent != seats { self.seatsByAgent = seats }
            // The cursor shows the names of the AIs connected now.
            let nextSeatLabel = agents.compactMap { $0.seat?.name }.joined(separator: "  ·  ")
            if self.overlay.model.seatLabel != nextSeatLabel {
                self.overlay.model.seatLabel = nextSeatLabel
            }
        }
        s.events.actors = { [weak self, weak s] actors in
            guard let self, let s, self.session === s else { return }
            if self.actors != actors {
                self.actors = actors
            }
        }
        // The brain ended an utterance on silence: the talk mode keeps the mic open for the next one, or closes it.
        s.events.audioEnded = { [weak self, weak s] in
            guard let self, let s, self.session === s, self.listening, self.talkMode.keeps_listening != true else { return }
            self.recovery.finish()  // the brain ended the utterance itself: it has all of it
            self.closeMicrophone()
        }
        // The companion shows the brain's resting Listening only while the
        // mic is open; the stall stop (`checkMicrophoneAudio`) closes it too.
        s.microphoneOpen = { [weak self] in self.map { $0.listening || $0.live } ?? false }
        s.events.task = { [weak self] t in self?.taskUpdated(t) }
        s.events.watchLink = { [weak self] w in self?.watchLink(w) }
        s.events.commandDone = { [weak self] c, out in
            if c.line.hasPrefix("type ") { self?.insertFinished(ok: out.ok, dryRun: c.mode == InputMode.dryRun.rawValue) }
            self?.commandDone(c, out)
        }
        s.events.error = { [weak self] e in
            if e.code == "insert" || e.code == "bad_event" { self?.insertFinished(ok: false, dryRun: false) }
            // The overlay shows the short line (ClientSession); when that
            // line could not say it all, the card has the whole reason.
            let n = CompanionNotice.error(code: e.code, message: e.message)
            if n.full != n.short { self?.showProblem(n.full) }
        }
        s.events.clock = { [weak self] c in self?.clock(c) }
        s.events.voiceGateRejected = { [weak self] event in
            DispatchQueue.main.async {
                self?.handleVoiceGateRejected(event)
            }
        }
        s.events.triggerOperation = { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                let op = event.resolvedOperation
                if op.hasPrefix("party_set_mode:") {
                    let mode = String(op.dropFirst("party_set_mode:".count))
                    Task { @MainActor in await self.partyPresence.setMode(mode) }
                    return
                }
                self.onChromeTrigger?(op, event.args ?? [:])
            }
        }
        s.events.log = { NSLog("xdive: %@", $0) }
    }

    /// `replay`: History's "Replay in Dry-run". The title may have been written
    /// by the model or the Live model, so the brain starts it as a model task
    /// (origin "model") and it never becomes a remembered task or preference.
    func ask(_ text: String, replay: Bool = false) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        // Name a missing permission now, instead of sending a request no frame can follow.
        if let problem = checkReadiness(for: .typed) {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            return  // the draft stays, so the request can be sent again once it is fixed
        }
        if let session, status == .connected, disclosureAccepted {
            session.sendText(t, replay: replay)  // also resumes input after a stop
        } else {
            // Sent once the session is up (the brain may take a few seconds to start).
            pendingText.append(PendingText(text: t, replay: replay))
            if status != .connecting { connect() }
        }
        onDeskTranscript?("user", t, false, "typed")
        postDeskEventToDaemon(role: "user", text: t, modality: "typed", partial: false)
        draft = ""
    }

    private func postDeskEventToDaemon(role: String, text: String, modality: String, partial: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let endpoint = ScreenLayerHostController.daemonURL().appendingPathComponent("v1/desk/events")
        let payload: [String: Any] = [
            "role": role,
            "mine": role == "user",
            "modality": modality,
            "text": trimmed,
            "partial": partial,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.0
        cfg.timeoutIntervalForResource = 1.5
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { _, _, _ in
            session.finishTasksAndInvalidate()
        }
        task.resume()
    }

    // MARK: - First-run dry run

    var demoSaid = ""
    var demoTaskID: String?

    /// Onboarding's "Use the Demo model": the scripted model, no key, no network.
    func useDemoModel() {
        provider = "Demo"
        model = BrainLaunch.provider(named: "Demo").defaultModel
    }

    /// A safe first run: a dry-run session (nothing is posted to any app) with
    /// the picked model, or the scripted Demo model when no key is set.
    func runDemo() {
        if let missing = missingKey {
            demo = .failed(missing + " Or go back and pick the Demo model.")
            return
        }
        demo = .running
        demoInstant = false
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = ["Find the most obvious button on screen and say what it does. Dry run: do not change anything."]
        connect()
    }

    /// The first value moment, before any key: an instant command in a dry
    /// run. The brain matches "scroll down" before any model call, so it
    /// works with no model key and makes no network call.
    var demoInstant = false
    static let instantDemoText = "scroll down"

    func runInstantDemo() {
        demo = .running
        demoInstant = true
        demoSaid = ""
        demoTaskID = nil
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    // MARK: - First look (agent page, before the disclosure)

    /// Offered when the app can start its own brain on this Mac and nothing is connected.
    var firstLookAvailable: Bool {
        OnboardingFlow.firstLookAllowed(autoStartBrain: autoStartBrain, brainURL: brainURL, sessionOpen: session != nil)
    }

    /// Keychain accounts read for the brain we start: none during the first look.
    var brainAccounts: [String] { firstLook ? [] : keyAccountsForBrain }

    /// The model spec the brain we start gets: the Demo model during the first look.
    var brainProviderSpec: String {
        firstLook ? BrainLaunch.spec(provider: OnboardingFlow.firstLookProvider, model: "") : providerSpec
    }

    /// A session that captures nothing: plain gray frames, no input tap, no
    /// voice and no Keychain read. `drawOnScreen`: the companion may still
    /// show where it would act (the first look); the self-test draws nothing.
    static func withoutCapture(_ base: SessionConfig, drawOnScreen: Bool) -> SessionConfig {
        var cfg = base
        cfg.captureEnabled = false
        cfg.blankFrames = true
        cfg.inputTap = false
        cfg.flyToTargets = drawOnScreen && base.flyToTargets
        cfg.speakLive = false
        cfg.speech = nil  // silent: no spoken `say`, no Keychain read for a cloud voice
        cfg.speechKey = { nil }
        cfg.onDeviceSpeech = nil
        return cfg
    }

    /// "See it work first": "scroll down" as a dry run, before any key,
    /// consent or permission. The brain matches it before any model call.
    func runFirstLook() {
        guard firstLookAvailable, !firstLook else { return }
        firstLook = true
        firstLookState = .running
        firstLookMS = nil
        firstLookTaskID = nil
        firstLookStarted = audioClock()
        forcedMode = .dryRun
        pendingText = [PendingText(text: Self.instantDemoText)]
        connect()
    }

    /// Closes the first look's session, and stops its brain while the consent
    /// is not given. After the consent the next connect restarts the brain
    /// with the chosen model and its keys (BrainProcess.ensure restarts on a
    /// new model spec or new keys).
    func endFirstLook() {
        firstLook = false
        forcedMode = nil
        pendingText.removeAll()
        session?.close()
        session = nil
        status = .off
        // No Demo brain stays behind before the consent; after it, the next
        // connect restarts the brain with the chosen model anyway.
        if !disclosureAccepted && brainIsRunning() { stopOwnBrain() }
    }

    /// Called from task updates; finishes the demo and returns to the chosen mode.
    func demoProgress(_ t: TaskUpdated) {
        if firstLook {
            if firstLookTaskID == nil { firstLookTaskID = t.task_id }
            guard t.task_id == firstLookTaskID, t.state == "done" || t.state == "stopped" else { return }
            firstLookMS = firstLookStarted.map { Int(((audioClock() - $0) * 1000).rounded()) }
            firstLookState = t.state == "done" ? .done(planned: 0, said: "")
                : .failed(t.notes?.last ?? "The first look stopped before it finished.")
            endFirstLook()
            return
        }
        guard demo == .running else { return }
        if demoTaskID == nil { demoTaskID = t.task_id }
        guard t.task_id == demoTaskID, t.state == "done" || t.state == "stopped" else { return }
        let key = TaskBook.run(session: brainSession, task: t.task_id)
        let planned = tasks.first { $0.run == key }?.steps.count ?? 0
        demo = t.state == "done" ? .done(planned: planned, said: demoSaid)
            : .failed(t.notes?.last ?? "The dry run stopped before it finished.")
        forcedMode = nil
        connect()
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
        let tier = overlay.model.confirm?.confirmationTier ?? .standard
        let summary = pendingApprovalSummary ?? "Sensitive action"
        let authorized = await biometricGate.authorize(tier: tier, summary: summary)
        guard authorized else { return false }
        return approvePendingAction(source: source)
    }

    /// Whether the active task or overlay currently awaits the user's explicit confirmation.
    var hasPendingApproval: Bool {
        if overlay.model.confirm != nil { return true }
        return current?.steps.contains(where: { $0.status == .waiting }) ?? false
    }

    /// Plain-language summary of the action currently awaiting the user's OK, if any.
    var pendingApprovalSummary: String? {
        if let summary = overlay.model.confirm?.summary.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary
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
        pendingText.removeAll()  // a request still waiting for the brain is dropped too
        session?.userStop()
        cancelFirstLook("Stopped before it finished.")
    }

    /// Ends a first look that did not finish (Stop, a mode change).
    func cancelFirstLook(_ why: String) {
        guard firstLook else { return }
        firstLookState = .failed(why)
        endFirstLook()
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
                self.overlay.model.setMicLevel(lv)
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
                self.overlay.model.setMicBands(bands)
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
            if requiresLive && !self.live { return }
            self.audioSeq &+= 1
            self.recovery.append(c)
            self.session?.sendAudio(c, seq: self.audioSeq)
            self.noteAudio(gen, at: self.audioClock())
        }
        stopAudioWatch?()
        stopAudioWatch = startAudioWatch { [weak self] in self?.checkMicrophoneAudio() }
    }

    private func endAudioCapture() {
        stopAudioWatch?()
        stopAudioWatch = nil
        audioWarningShowing = false
        audioWatchLock.lock()
        audioGeneration &+= 1
        audioWatch.stop()
        audioWatchLock.unlock()
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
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
        audioWatchLock.lock()
        let stalled = audioWatch.check(now: now)
        let stalledFor = audioWatch.stalledFor(now: now)
        audioWatchLock.unlock()
        if let stalledFor, stalledFor >= Self.micStopAfter {
            if live {
                endLive(notify: true)
                overlay.model.showError(Self.liveMicStopped)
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
        if stalled { audioWarningShowing = true }
        if audioWarningShowing, stalledFor != nil, pillShowsMicState, overlay.model.labelText != Self.noAudioWarning {
            overlay.model.showError(Self.noAudioWarning)
        }
    }

    // MARK: - Live

    /// Live on: the mic streams continuously to the live model, which watches
    /// the screen and acts through the same safety gate and modes.
    func setLive(_ on: Bool) {
        if !on {
            wantsLive = false
            if live { endLive(notify: true) }
            if handsFree {
                setHandsFree(false)
            } else if listening {
                stopListening()
            }
            return
        }
        if live { return }
        // Decoupled transport: when local STT is active (e.g. parakeet:v3), Live runs local
        // `cascaded_duplex` (EarlybirdStream + hands-free silence_vad) without streaming mic audio to cloud.
        let localCascaded = voiceKeptLocal || voiceStaysLocal
        // Cloud realtime Live requires consent for the live provider; local cascaded_duplex streams no voice to cloud.
        if !localCascaded {
            guard consent.covers(recipients(includeLive: true)) else {
                wantsLive = true
                needsDisclosure = true
                showDisclosure()
                return
            }
        }
        if listening { stopListening() }
        mic.deviceID = chosenMicrophone
        beginAudioCapture(requiresLive: true)
        do { try mic.start() } catch {
            endAudioCapture()
            overlay.model.showError("Microphone unavailable")
            return
        }
        live = true
        liveDetail = localCascaded ? "Cascaded Duplex" : "Starting"
        let provider: String? = localCascaded ? nil : LiveProviders.forApp(liveProvider)
        if let session, status == .connected { session.startLive(provider: provider) } else if status != .connecting { connect() }
        overlay.model.set(state: .listening)
    }

    /// The talk mode keeps the microphone open between utterances (no key needed).
    var handsFree: Bool { talkMode.keeps_listening == true }
    /// Hands-free on: the first hands-free row that answers everything; off: the first row the talk key starts.
    /// Ensures the microphone actively opens (with live `mic.onLevel` metering) even when the talk mode
    /// was already set to a hands-free row (e.g. after Stop or reconnect).
    /// Ensures the microphone actively opens (with live `mic.onLevel` + `mic.onBands` metering)
    /// when hands-free always-listening mode is active and connected (never overriding explicit pause).
    func ensureHandsFreeMicActive() {
        guard handsFree, status == .connected, !listening, !live, session?.micPaused != true else { return }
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

    func endLive(notify: Bool) {
        guard live else { return }
        live = false
        liveDetail = nil
        mic.stop()
        endAudioCapture()
        if notify { session?.stopLive() }
        overlay.model.setMicLevel(0)
        overlay.model.setMicBands([])
        overlay.model.set(state: .idle)
    }

    /// Push to talk: hold ⌃⌥ (or the user's chosen shortcut). In Live mode the mic is already open.
    func startListening() {
        session?.stopSpeaking()  // the talk shortcut silences xdive at once
        guard !listening, !live else { return }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        // A denied microphone records silence: say so instead of showing Listening.
        if let problem = checkReadiness(for: .spoken) {
            notify(CompanionNotice(short: problem.short, full: problem.full), state: .error)
            return
        }
        if session == nil || status != .connected { connect() }
        session?.resumeInput()
        mic.deviceID = chosenMicrophone
        recovery.begin()
        beginAudioCapture(requiresLive: false)
        do {
            try mic.start()
            listening = true
            overlay.model.set(state: .listening)
        } catch {
            endAudioCapture()
            overlay.model.showError("Microphone unavailable")
        }
    }

    func stopListening() {
        guard listening, !live else { return }
        closeMicrophone()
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
        guard listening, !live else { return }
        mic.stop()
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
        guard recovery.open else { return }
        let audio = recovery.snapshot()
        if !audio.isEmpty {
            audioSeq &+= 1
            s.sendAudio(audio, seq: audioSeq)
        }
        if recovery.ended {
            s.endAudio()
            recovery.finish()
        }
    }

    /// The microphone stops; the utterance already went to the brain (talk keys or its silence ending).
    func closeMicrophone() {
        mic.stop()
        endAudioCapture()
        listening = false
        overlay.model.set(state: .thinking)
    }

    // MARK: - Companion: microphone, answer, memory

    /// The saved microphone when it is connected; nil = system default.
    var chosenMicrophone: UInt32? {
        guard companion.microphoneUID != nil else { return nil }
        return MicrophoneChoice.resolve(uid: companion.microphoneUID, in: microphones.inputDevices())?.id
    }

    func showAnswer(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, forcedMode == nil else { return }  // the first-run dry run shows its own result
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
            answerNote = "Not connected to the brain."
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

    /// Task ids of this session already in memory (ids restart per brain session).
    var rememberedTaskIDs = Set<String>()
    /// Live-watch page of each job the brain has announced and that has not finished (task id -> URL).
    var watchLinks: [Int: String] = [:]
    /// The page of the newest job still running, for the menu bar's "Watch live"; nil when none runs.
    var liveWatchURL: String? { watchLinks.max { $0.key < $1.key }?.value }

    func watchLink(_ w: WatchLink) { watchLinks[w.task_id] = w.url }

    func remember(task: String) {
        memory.record(task: task)
        sendMemory()
    }

    /// The planner context for the brain: the memory when on, else "".
    var memoryContext: String { companion.memoryEnabled ? memory.context() : "" }

    func sendMemory() {
        guard status == .connected else { return }
        session?.setMemory(memoryContext)
    }

    func clearMemory() {
        try? memory.clear()
        sendMemory()
        objectWillChange.send()
    }

    // MARK: - Task bookkeeping

    func taskUpdated(_ t: TaskUpdated) {
        if t.state == "done" || t.state == "stopped", let id = Int(t.task_id) { watchLinks.removeValue(forKey: id) }
        TaskBook.update(t, session: brainSession, mode: effectiveMode.rawValue, in: &tasks)
        // Task ids restart with each brain session; this set is cleared on connect.
        if MemoryPolicy.remembers(t, memoryOn: companion.memoryEnabled, firstRun: forcedMode != nil),
           rememberedTaskIDs.insert(t.task_id).inserted {
            remember(task: t.title)
        }
        HistoryStore.save(tasks, session: brainSession)
        demoProgress(t)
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

    /// Opens `actor` inside a specific installed harness (`actor_open_in`), non-blocking.
    func openActor(_ actor: ActorSeen, in harness: InstalledHarnessItem) {
        let socketPath = controlSocketPath
        let send = controlSocketSend
        var payload: [String: Any] = [
            "op": "actor_open_in",
            "actor_id": actor.id,
            "actor_name": actor.name,
            "harness_id": harness.id,
        ]
        if let provider = actor.provider {
            payload["provider"] = provider
        }
        Task {
            _ = try? await send(socketPath, payload, 5.0)
        }
    }

    /// Sends an inline text steering message to `actor` via `actor_steer` (non-blocking).
    func steerActor(_ actor: ActorSeen, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let socketPath = controlSocketPath
        let payload: [String: Any] = [
            "op": "actor_steer",
            "actor_id": actor.id,
            "text": trimmed,
            "modality": "text",
        ]
        let reply = try? await controlSocketSend(socketPath, payload, 5.0)
        return (reply?["ok"] as? Bool) ?? false
    }

    /// Sends a quick Locket note and/or inline surface drawing drop to `actor` via `drop_send`,
    /// falling back cleanly to `actor_steer` if an older brain rejects `drop_send`.
    func sendQuickDrop(to actor: ActorSeen, text: String, strokes: [[String: Any]] = []) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !strokes.isEmpty else { return false }

        let socketPath = controlSocketPath
        let payloadKind: String = {
            if !trimmed.isEmpty && !strokes.isEmpty { return "annotated_note" }
            return strokes.isEmpty ? "note" : "drawing"
        }()

        var dropPayload: [String: Any] = [
            "actor_name": actor.name,
            "layer_path": "/surfaces/\(actor.id)",
        ]
        if !trimmed.isEmpty {
            dropPayload["text"] = trimmed
        }
        if !strokes.isEmpty {
            dropPayload["strokes"] = strokes
            dropPayload["stroke_count"] = strokes.count
        }

        let payload: [String: Any] = [
            "op": "drop_send",
            "from_actor_id": "actor:local",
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

        // Graceful fallback to direct `actor_steer` if the running brain does not accept local `drop_send` yet.
        let fallbackText: String = {
            if !trimmed.isEmpty && !strokes.isEmpty {
                return "[Surface drop + \(strokes.count) sketch stroke(s)] \(trimmed)"
            }
            if !strokes.isEmpty {
                return "[Surface sketch drop: \(strokes.count) stroke(s)]"
            }
            return trimmed
        }()
        var steerPayload: [String: Any] = [
            "op": "actor_steer",
            "actor_id": actor.id,
            "text": fallbackText,
            "modality": strokes.isEmpty ? "text" : "gesture",
        ]
        if !strokes.isEmpty {
            steerPayload["gesture"] = [
                "kind": "surface_drop_sketch",
                "stroke_count": strokes.count,
                "strokes": strokes,
            ]
        }
        let reply = try? await controlSocketSend(socketPath, steerPayload, 5.0)
        return (reply?["ok"] as? Bool) ?? false
    }

    /// Copies the 1-line group call invite to the clipboard and asks the brain to auto-attach installed harnesses.
    func copyInviteAndAttachToCall() {
        let line = GroupCallInvite.line(port: controlSocketPort)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(line, forType: .string)
        let socketPath = controlSocketPath
        let send = controlSocketSend
        Task {
            _ = try? await send(socketPath, ["op": "attach_all_harnesses"], 4.0)
        }
    }

    /// Disconnects `actor` from the live call (`actor_leave`).
    func leaveCall(for actor: ActorSeen) {
        let socketPath = controlSocketPath
        let send = controlSocketSend
        Task {
            _ = try? await send(socketPath, ["op": "actor_leave", "actor_id": actor.id], 4.0)
        }
    }

    /// Renames a teammate/actor seat (1 to 40 characters), syncing to the brain (`seats.set`)
    /// and updating local `actors` immediately so the popover chip reflects the new name.
    @discardableResult
    func renameActor(_ actor: ActorSeen, to rawName: String) -> Bool {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return false }
        let seatKey: String = {
            if let seat = seatsByAgent[actor.name] { return seat.key }
            if let seat = seatsByAgent[ActiveActors.shortName(for: actor.name)] { return seat.key }
            if let seat = seatsByAgent.values.first(where: { $0.name == actor.name || $0.key == actor.id }) {
                return seat.key
            }
            return actor.id
        }()
        session?.setSeat(seatKey, name: trimmed)
        if let idx = actors.firstIndex(where: { $0.id == actor.id }) {
            actors[idx].name = trimmed
        }
        return true
    }

    /// Displays a brief, borderless 2 s caption whenever `Only my voice` filters a background utterance.
    @MainActor
    func handleVoiceGateRejected(
        _ event: VoiceGateRejectedEvent = VoiceGateRejectedEvent(),
        clearAfter: Duration = .milliseconds(2000)
    ) {
        // Silently filter background voice without cluttering the popover waveform.
        voiceGateNoticeTask?.cancel()
        voiceGateNotice = nil
    }

    /// Invokes V80-3 AI-conjured live moment tour (`moment_tour_brief` → `moment_tour_publish` with `start_now: true`),
    /// falling back cleanly to the quickstart tour if dynamic tour generation is unavailable.
    @MainActor
    @discardableResult
    func startMomentTour(activeApp: String? = nil) async -> Bool {
        guard !isStartingMomentTour else { return false }
        isStartingMomentTour = true
        momentTourNote = nil
        defer { isStartingMomentTour = false }

        let frontApp: String = {
            if let activeApp, !activeApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return activeApp.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let front = NSWorkspace.shared.frontmostApplication?.localizedName,
               !front.isEmpty,
               front.lowercased() != "xdive" {
                return front
            }
            return "your screen"
        }()

        let socketPath = controlSocketPath
        let send = controlSocketSend

        do {
            let briefReply = try await send(
                socketPath,
                [
                    "op": "moment_tour_brief",
                    "current_context": [
                        "active_app": frontApp,
                        "goal": "Walk me through what I'm looking at right now",
                    ],
                    "max_demos": 3,
                ],
                8.0
            )
            let brief = briefReply["brief"] as? [String: Any]
            let capabilities = brief?["installed_capabilities"] as? [[String: Any]] ?? []
            let steps = Self.buildMomentTourSteps(activeApp: frontApp, capabilities: capabilities)
            let publishPayload: [String: Any] = [
                "op": "moment_tour_publish",
                "authored_by": "xdive",
                "start_now": true,
                "demonstrate": true,
                "spec": [
                    "title": "Walkthrough for \(frontApp)",
                    "summary": "Live guided steps tailored to \(frontApp).",
                    "category": "onboarding",
                    "steps": steps,
                ],
            ]
            let pubReply = try await send(socketPath, publishPayload, 8.0)
            if (pubReply["ok"] as? Bool) == true || pubReply["tour_id"] != nil {
                momentTourNote = "Started walkthrough for \(frontApp)"
                return true
            }
        } catch {
            // Fall through to standard interactive tour fallback below.
        }

        if let fallback = try? await send(
            socketPath,
            [
                "op": "tour",
                "action": "start",
                "tour_id": "xdive-quickstart",
                "demonstrate": true,
            ],
            5.0
        ), (fallback["ok"] as? Bool) == true {
            momentTourNote = "Started guided walkthrough"
            return true
        }

        momentTourNote = "Connect xdive first to start a live walkthrough."
        return false
    }

    static func buildMomentTourSteps(activeApp: String, capabilities: [[String: Any]]) -> [[String: Any]] {
        let picked = capabilities.prefix(2).compactMap { cap -> (title: String, body: String)? in
            let name = (cap["name"] as? String ?? cap["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (cap["summary"] as? String ?? cap["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let cleanBody = summary.isEmpty
                ? "Try \(name) right here in \(activeApp)."
                : summary
            return (title: name, body: cleanBody)
        }

        var steps: [[String: Any]] = [
            [
                "id": "moment-overview",
                "title": "Look at \(activeApp) together",
                "body": "Ask xdive about anything visible in \(activeApp), or tap Next to see what you can do right here.",
                "advance_condition": ["op": "tap-next", "args": [:]],
            ],
        ]

        if picked.isEmpty {
            steps.append([
                "id": "moment-try-voice",
                "title": "Speak or point hands-free",
                "body": "Hold your talk shortcut and ask xdive to highlight, explain, or help with \(activeApp).",
                "advance_condition": ["op": "tap-next", "args": [:]],
            ])
        } else {
            for (index, item) in picked.enumerated() {
                steps.append([
                    "id": "moment-cap-\(index + 1)",
                    "title": item.title,
                    "body": item.body,
                    "advance_condition": ["op": "tap-next", "args": [:]],
                ])
            }
        }

        return steps
    }

    /// Presents a clean macOS prompt to rename any teammate chip directly from the popover.
    func promptRenameActor(_ actor: ActorSeen) {
        let currentName = ActiveActors.shortName(for: actor.name)
        let alert = NSAlert()
        alert.messageText = "Rename \(currentName)"
        alert.informativeText = "Choose the name this teammate goes by in the popover, cursor, and voice (1 to 40 characters)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = currentName
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            _ = renameActor(actor, to: field.stringValue)
        }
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

/// Permission checks; none of these prompt.
final class PermissionsModel: ObservableObject {
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    // Microphone state lives in MicrophonePermission (XdiveClient/Audio.swift).
    private var timer: Timer?

    func poll() {
        stopPolling()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
    func refresh() {
        screen = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }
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
    /// Accessibility, Screen Recording and Microphone are all allowed (no prompt).
    static var allGranted: Bool {
        AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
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
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}
