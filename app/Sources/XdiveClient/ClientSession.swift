import AppKit
import Combine
import Foundation
import XdiveCore
import struct XdiveRoomKit.RoomCursorFrame // by name: the room kit has its own JSONValue

public struct SessionConfig {
    public var brainURL = URL(string: Xdive.defaultBrainURL)!
    /// Background (acting, pointer untouched) by default; Dry-run on request.
    public var mode: InputMode = .background
    public var driveConsent = false
    /// The owner token of the brain the app started (BrainProcess), proved
    /// (never sent) in session.create so that brain honors the user's Drive
    /// consent, confirmations and Live provider, and required back from it
    /// before anything else leaves the app. nil for any other brain: there
    /// the brain's own settings decide and this client can only be stricter.
    public var ownerToken: String?
    public var targetApp: String?
    /// `screen` (default): stream the whole display. `app`: Private mode.
    public var captureMode: CaptureMode = .defaultMode
    /// Ask before sending, deleting, paying or entering credentials. Off: ask
    /// only before quitting an app or closing a window or tab.
    public var confirmations = true
    /// How long the confirmation pill waits before answering no. The brain's
    /// countdown is a backstop (it keeps the request open longer); Settings
    /// picks this shorter one. 10 matches the old hard cap.
    public var confirmCountdown: Double = 10
    public var capture = CaptureOptions()
    /// Private mode: frames, element tables, AX answers and the reported
    /// frontmost app stay limited to the one app the person picked.
    public var isPrivate: Bool { captureMode == .app }
    /// The app AIs may read and act in, nil for whichever it is. In Private mode with none picked yet, a name no app has.
    public var onlyApp: String? { isPrivate ? targetApp ?? "" : targetApp }
    public var captureEnabled = true
    /// Without an overlay (xdive-client), confirmations are answered by this policy.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// Preview the target during safety checks and put the visible tip there before input.
    public var flyToTargets = true
    /// How long the screen gets to settle after an action before the next step (Settings > Action speed).
    public var settleMs = 0
    /// Stop a running command when the user touches the mouse or keyboard.
    /// nil = by mode: on for drive and dry-run, off for background (the user
    /// keeps working while xdive acts inside another app; Esc twice still
    /// stops everything).
    public var interruptOnUserInput: Bool? = nil
    /// Guide never acts, so the user's own clicks (following the pointer)
    /// never stop it.
    public var interruptsOnInput: Bool { interruptOnUserInput ?? (mode != .background && mode != .guide) }
    /// How much pointer motion counts as a takeover (Settings > Safety).
    /// Applies in Drive and Dry-run; Background keeps Standard.
    public var pointerTolerance: PointerTolerance = .standard
    public var takeoverTolerance: PointerTolerance { pointerTolerance.effective(for: mode) }
    /// Live mode: play the agent's voice (brain -> client PCM). Off for xdive-client.
    public var speakLive = false
    /// This client streams the microphone (the app). The command-line client
    /// streams none, so its overlay never shows Listening: Live sees the
    /// screen there but hears nothing (public #1182).
    public var sendsMicrophone = true
    /// Install the listen-only takeover tap. Drive always installs it; only
    /// the app's `--self-test` (a dry run) turns it off, so the test never
    /// asks for Input Monitoring.
    public var inputTap = true
    /// With capture off: send a plain gray frame twice a second instead of
    /// the screen. Only the app's `--self-test` uses it, with the scripted
    /// Demo model (which never looks at the frame), so the test proves the
    /// brain and the session without recording anything.
    public var blankFrames = false
    /// The model sees its own drawings in the frames (Settings > Drawings,
    /// on by default). Full-screen capture only: Private mode frames never
    /// hold the drawing layer.
    public var drawingsVisible = true
    /// The talk mode asks the brain to end each utterance after this much silence (TalkMode.end_on_silence_ms).
    public var endOnSilenceMs: Int?
    /// The talk mode answers only speech that names a listening agent (TalkMode.addressed_only).
    public var addressedOnly = false
    /// Active acoustic echo-cancellation backend (`"voice-processing-io"` or `"software-ducking-only"`),
    /// matching rows in `tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json`.
    public var vqeBackend: String = VoiceProcessingPolicy.softwareDuckingBackend
    /// This session is one AI's own desktop, not the person's screen.
    public var desktopID: String?
    public init() {}
}

/// Where Guide showed something, in global points (for logs and tests).
public struct GuideMark: Equatable, Sendable {
    public var kind: String  // point | clear | a draw shape (box, circle, arrow, step, answer...)
    public var point: CGPoint?
    public var rect: CGRect?
    public var label: String?
    public init(kind: String, point: CGPoint? = nil, rect: CGRect? = nil, label: String? = nil) {
        self.kind = kind
        self.point = point
        self.rect = rect
        self.label = label
    }
}

/// What the UI (or xdive-client) hears about. All callbacks run on the main queue.
public struct SessionEvents {
    public var log: (String) -> Void = { _ in }
    public var connected: (SessionCreated) -> Void = { _ in }
    public var disconnected: (String) -> Void = { _ in }
    public var label: (LabelUpdated) -> Void = { _ in }
    /// The brain ended an utterance on silence and is transcribing it.
    public var audioEnded: () -> Void = {}
    /// The actor rows as they are now (sent on connect and whenever one changes).
    public var actors: ([ActorSeen]) -> Void = { _ in }
    /// Canonical screen-layer placed items (persistent on-screen text, badges, cards).
    public var placed: ([PlacedItem]) -> Void = { _ in }
    public var userSettingsUpdated: @MainActor (JSONValue) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    public var watchLink: (WatchLink) -> Void = { _ in }
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var voiceSubstitution: (VoiceSubstitution) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    /// An AI was held back by the mode the person picked (with the actor that tried, when known).
    public var modeHeld: (String?) -> Void = { _ in }
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
    public var liveRequest: (String, String, Bool, Bool) -> Void = { _, _, _, _ in }
    public var dictationRequest: (String, Bool) -> Void = { _, _ in }
    public var captureStopped: () -> Void = {}
    public var liveState: (LiveState) -> Void = { _ in }
    public var liveTranscript: (LiveTranscript) -> Void = { _ in }
    public var liveActivity: (LiveActivity) -> Void = { _ in }
    public var axQuery: (AXQuery, Int, Double) -> Void = { _, _, _ in }  // (query, elements, ms)
    /// A point or ink line was shown on the overlay.
    public var guide: (GuideMark) -> Void = { _ in }
    /// Speech was heard while `Only my voice` was on, but it did not match the enrolled voiceprint.
    public var voiceGateRejected: (VoiceGateRejectedEvent) -> Void = { _ in }
    /// Open trigger-dispatched chrome/host operation (`undock`, `dock`, `show_everyone`, etc.).
    public var triggerOperation: (TriggerOperationEvent) -> Void = { _ in }
    public init() {}
}

/// The client half of PROTOCOL.md: streams frames up, runs commands down,
/// acknowledges every line, NACKs on user input, releases held input on stop.
public final class ClientSession {
    public var config: SessionConfig
    /// Pill timeout, copied from `config` so Settings can change it on the
    /// session that is already open.
    public var confirmCountdown: Double
    /// Live voice playback, copied from `config` so turning spoken replies off
    /// in Settings silences the session that is already open.
    public var liveOutputAllowed: () -> Bool = { true }
    public var speakLive: Bool { didSet { if oldValue, !speakLive { voice.flush() } } }
    public var events = SessionEvents()
    public let clock = SessionClock()
    public let executor: Executor
    public let connection: BrainConnection
    public let overlay: OverlayController?
    public private(set) var sessionID: String?
    public private(set) var busy = false
    public private(set) var stopped = false
    private var planning = false
    private var takeoverPending = false
    var acceptsTakeover: Bool {
        config.interruptsOnInput && !takeoverPending && !stopped &&
            (planning || busy || !executor.held.isEmpty)
    }
    var capturer: ScreenCapturer?
    var tap: UserInputTap?
    var history: FrameHistory
    var frames: [UInt32: Mapping] = [:]
    var latest: Mapping?
    /// The screen in memory that the service on this computer looks at. Nil: pictures are sent to it.
    private(set) var liveScreen: LiveScreen?
    private var liveLine: LiveLine?
    /// No AI sees, reads or touches an app that keeps the person's passwords, unless they picked it themself for "One app".
    func isClosed(_ app: pid_t) -> Bool { picked.captureMode != .app && isManager(app) }
    /// Replaceable in tests.
    var isManager: (pid_t) -> Bool = { !PasswordManagers.among([$0]).isEmpty }
    /// Runs dry-run commands. Internal so tests can read what it recorded.
    let simulation = Executor(mode: .dryRun)
    /// What the person picked in Settings. Another choice of theirs begins a new session, and no message goes beyond this one.
    let picked: SessionConfig
    /// Changes on every stop. A command checks it on the executor queue right
    /// before it runs, and `halt` changes it before it waits on that queue,
    /// so a command still queued when the user stops never posts input.
    private var generation: UUID {
        get { generationLock.withLock { _generation } }
        set { generationLock.withLock { _generation = newValue } }
    }
    private var _generation = UUID()
    private let generationLock = NSLock()

    func backend(for command: WireCommand) -> Executor? {
        guard !stopped else { return nil }
        if command.mode == InputMode.dryRun.rawValue { return simulation }
        guard command.mode == config.mode.rawValue,
              config.mode != .drive || config.driveConsent else { return nil }
        return executor
    }

    var queue: [WireCommand] = []
    var inFlight: WireCommand?
    private var lastCommand: (by: String, at: Double)?
    /// Optional per-command AX post-action verification specs (`expected_text`, `expected_role`, `verify_timeout_ms`).
    public struct AXVerifyRequest: Equatable, Sendable {
        public let expectedText: String
        public let expectedRole: String?
        public let timeoutMs: Int
        public init(expectedText: String, expectedRole: String? = nil, timeoutMs: Int = 0) {
            self.expectedText = expectedText
            self.expectedRole = expectedRole
            self.timeoutMs = timeoutMs
        }
    }
    var pendingVerifications: [String: AXVerifyRequest] = [:]
    /// Injectable AX post-action verifier seam (defaults to live `AXTextVerifier.verify`).
    public var axVerifier: (AXVerifyRequest, AXTextVerifier.Place) -> AXVerificationResult = { request, place in
        AXTextVerifier.verify(app: place.app.map { AXNode.application(pid: $0) }, on: place.screen, expectedText: request.expectedText,
                              expectedRole: request.expectedRole, timeoutMs: request.timeoutMs)
    }
    /// Input this session started and has not finished: a command queued or
    /// running, or a key or mouse button still held. Stop clears all of it.
    public var inputUnfinished: Bool { inFlight != nil || !queue.isEmpty || !executor.held.isEmpty }
    let work = DispatchQueue(label: "xdive.exec")
    let axWork = DispatchQueue(label: "xdive.ax")
    public private(set) var live: LiveState?
    /// Whether the app's microphone is capturing right now (push to talk
    /// held, or Live on). The app owns the microphone, so it answers; nil
    /// counts Live alone. Read on the main thread, where brain events land.
    public var microphoneOpen: (() -> Bool)?
    /// The microphone stays open between two thoughts, so the companion goes on saying Listening while an AI thinks.
    public var staysListening: (() -> Bool)?
    lazy var voice = VoicePlayer()
    var lastState: ClientState?
    var lastFocus: (role: String, title: String, context: String)?
    var lastFocusAfter: String?  // the last command run when `lastFocus` was read
    var lastRanCmd: String?  // cmd_id of the last command this client finished
    var seenCmds = SeenCommands()  // each cmd_id runs once per session
    var readingFocus = false
    var stateTimer: Timer?
    /// The brain answered session.created and, for the brain the app
    /// started, proved it holds the owner token. Until then nothing leaves
    /// this client but session.create, and nothing the brain sends runs.
    var brainVerified = false
    /// The owner proof the brain must send back (nil: no owner token, any brain).
    var expectedBrainProof: String?
    /// Events, frames, audio and state may go to the brain, and its events
    /// run. With an owner token only once the brain proved it; a brain the
    /// user chose (no token) as before, though capture still waits for
    /// session.created.
    var mayReach: Bool { brainVerified || config.ownerToken == nil }
    /// Frames, audio and spoken words go out only while the mic is open (R146: paused sends no frame).
    var mayTalk: Bool { !micPaused && mayReach }
    /// The brain's mic state (mic.state). Paused: no frame or audio leaves this client, and the brain hears nothing. What other
    /// AIs do goes on, so their answers still go out.
    public private(set) var micPaused = false
    /// Called with the mic state whenever it changes (true: paused).
    public var onMicState: ((Bool) -> Void)?
    /// Called with the exact configured resume phrase matched while muted so the app can fire
    /// ALL operations bound to that phrase (unmute + any sibling actions).
    public var onResumePhraseMatched: ((String) -> Void)?
    /// The resume phrases the brain sent (mic.state); the app listens on this device for them while paused.
    var micResumePhrases: [String] = []
    let spotter = ResumeSpotter()

    /// Pause (true) or resume (false) the mic. Applied here at once, so no frame leaves while the brain answers.
    public func setMicPaused(_ paused: Bool) {
        applyMicPaused(paused)
        send(EventType.micSet, MicState(state: paused ? "paused" : "open", how: "app"))
    }

    /// Update the on-device resume phrases immediately (e.g. when the user saves `~/.xdive/triggers.json`
    /// while muted). Stops the recognizer immediately if the list becomes empty while paused.
    public func updateResumePhrases(_ phrases: [String]) {
        micResumePhrases = phrases
        if micPaused {
            bindResumeSpotter()
            spotter.start(phrases: micResumePhrases)
        }
    }

    /// Paused: the local resume spotter listens (no frame leaves). Resumed: it stops.
    func applyMicPaused(_ paused: Bool) {
        micPaused = paused
        onMicState?(paused)
        if paused {
            bindResumeSpotter()
            spotter.start(phrases: micResumePhrases)
        } else {
            spotter.stop()
        }
    }

    private func bindResumeSpotter() {
        spotter.onMatchPhrase = { [weak self] matched in
            guard let self else { return }
            self.setMicPaused(false)
            self.onResumePhraseMatched?(matched)
        }
        spotter.onMatch = nil
    }

    /// Silences whoever speaks (Esc).
    public var beQuiet: () -> Void = {}

    /// What is black in the pictures of this screen: passwords, and what marks cover. A seam for tests.
    var mask = SecureFieldMask.shared

    /// For a mark at a point: the window under it and the password fields of
    /// the app to check (frames only). Tests replace it so they never read the real screen.
    public var drawLookup: (_ at: CGPoint, _ pid: pid_t?, _ window: Bool) -> (window: (id: UInt32, origin: CGPoint, pid: pid_t)?, fields: [CGRect]) = { p, pid, window in
        let win = window ? ScreenLayerHostController.window(at: p) : nil
        let owner = pid ?? win?.pid
        return (win, owner.map { SecureFields.rects(pid: $0) } ?? [])
    }

    public convenience init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.init(config: config, overlay: overlay, poster: nil)
    }

    init(config: SessionConfig, overlay: OverlayController?, poster: EventPoster?) {
        self.config = config
        picked = config
        confirmCountdown = config.confirmCountdown
        speakLive = config.speakLive
        self.overlay = overlay
        executor = Executor(mode: config.mode, poster: poster, clock: clock)
        if config.desktopID != nil {
            let displayID = config.capture.displayID
            executor.desktop = { ScreenPlaces().windows(on: displayID) }
        }
        connection = BrainConnection(url: config.brainURL)
        history = FrameHistory(staleMs: config.staleMs)
        keepHandsInTheApp()
        let browser: () -> URL? = { [weak self] in
            guard let self, let target = self.config.targetApp else { return nil }
            let bound = self.capturer?.bound
            guard !self.config.isPrivate || bound != nil,
                  let bundle = AXSearch.app(target: target, bound: bound)?.bundleURL?.standardizedFileURL else { return nil }
            // Only an app registered for both web schemes, never an arbitrary URL handler.
            for scheme in ["https", "http"] {
                guard let sample = URL(string: "\(scheme)://example.com"),
                      NSWorkspace.shared.urlsForApplications(toOpen: sample).contains(where: { $0.standardizedFileURL == bundle })
                else { return nil }
            }
            return bundle
        }
        executor.targetBrowser = browser
        // Private Drive types only while the app capture is bound to is in front.
        executor.boundTarget = { [weak self] in
            guard let self, self.config.isPrivate else { return nil }
            return self.capturer?.bound
        }
        simulation.targetBrowser = browser
        for hands in [executor, simulation] { hands.isClosed = { [weak self] in self?.isClosed($0) ?? true } }
    }

    /// One Esc: stop talking and leave drawing, or take off the marks the AIs show you. What was put on the drawing panel stays.
    /// Esc twice still stops everything.
    func escapePressed() { escapePressed(nil) }

    func escapePressed(_ keyTime: UInt64?) {
        if overlay?.screenLayer.escapePutsInkBack(keyTime) == true { return }
        beQuiet()
        if overlay?.screenLayer.escapeLeaves(keyTime) != true { takeMarksOff() }
    }

    private func takeMarksOff() {
        guard let overlay else { return }
        overlay.model.clearInk()
        Task { @MainActor in
            overlay.marks.clearAll(butCovers: true)
            _ = await overlay.screenLayer.clearInk("", ids: [], area: nil)
        }
    }

    /// What this client tells the brain it can do.
    var capabilities: [String] {
        var c = Xdive.capabilities
        if overlay != nil {
            c.append("draw")
            if config.drawingsVisible && config.captureMode == .screen { c.append("draw.visible") }
        }
        return c
    }

    // MARK: - Lifecycle

    public func start() {
        KeyboardLayout.shared.warmUp()
        connection.onOpen = { [weak self] in self?.opened() }
        connection.onEvent = { [weak self] in self?.handle($0) }
        connection.onMedia = { [weak self] m in
            guard let self, self.mayTalk, m.kind == .voice, self.speakLive, !self.stopped else { return }
            // A quiet window can start after live mode has connected.
            guard self.liveOutputAllowed() else { self.voice.stop(); return }
            self.voice.play(m.payload)
        }
        connection.onClose = { [weak self] why in
            self?.events.disconnected(why)
            self?.close()
        }
        // Connect only after the takeover tap is installed in drive mode.
        if config.inputTap || config.mode == .drive {
            let t = UserInputTap(clock: clock)
            t.tolerance = config.takeoverTolerance
            t.agentBusy = { [weak self] in self?.acceptsTakeover ?? false }
            t.onDecision = { [weak self] d, _ in
                DispatchQueue.main.async { self?.userInput(d) }
            }
            t.onEscape = { [weak self] keyTime in
                DispatchQueue.main.async { self?.escapePressed(keyTime) }
            }
            if !t.start() {
                if config.mode == .drive {
                    events.disconnected("Drive requires Input Monitoring")
                    return
                }
                events.log("input tap unavailable; user takeover detection is off")
            }
            tap = t
        } else {
            events.log("input tap off for this session")
        }
        connection.connect()
        overlay?.model.onStop = { [weak self] in self?.userStop() }
        if overlay?.model.onResume == nil {
            overlay?.model.onResume = { [weak self] in self?.setMicPaused(false) }
        }
        overlay?.model.onLog = { [weak self] line in self?.events.log(line) }
        overlay?.model.onConfirm = { [weak self] id, ok in
            self?.send(EventType.confirmReply, ConfirmReply(confirmID: id, approved: ok))
        }
        if config.desktopID == nil { installCrashRelease() }
    }

    private func dropStickers() {
        guard config.desktopID == nil else { return }  // the person's screen has them
        if Thread.isMainThread { MainActor.assumeIsolated { StickerDirectOverlayController.shared.clearAll() } }
    }

    public func close() {
        dropStickers()
        stopped = true
        DirectPlaneRuntime.shared.revokeAllLeases(resetRound: true)
        connection.onEvent = nil
        connection.onOpen = nil
        connection.onClose = nil
        desktopsWatch = nil
        Array(desktopSessions.keys).forEach(rest)
        halt(nack: nil)
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        capturing = true  // no more retries
        capturer?.stop()
        liveScreen?.isFor(nil)
        liveLine?.close()
        // Electron apps and browsers asked for their accessibility tree go
        // back as they were: here, not on a capture restart inside the session.
        if capturer != nil, config.desktopID == nil { SecureFieldMask.restoreManualAccessibility() }
        tap?.stop()
        stateTimer?.invalidate()
        blankTimer?.invalidate()
        connection.close()
    }

    func opened() {
        let displays = Displays.all().map(Displays.info)
        let create = SessionCreate(displays: displays, mode: config.mode, offered: InputMode.offered(accessibility: AXIsProcessTrusted()),
                                   inputBackend: executor.inputBackend, targetApp: config.targetApp,
                                   capture: config.captureMode, confirmations: config.confirmations, capabilities: capabilities)
        var data = (try? JSONValue.from(create)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            o["vqe_backend"] = .string(config.vqeBackend)
            if let id = config.desktopID { o["desktop"] = .string(id) }
            if let ms = config.endOnSilenceMs { o["end_on_silence_ms"] = .number(Double(ms)) }
            if config.addressedOnly { o["addressed_only"] = .bool(true) }
            if let token = config.ownerToken {
                // Prove the token without sending it, and ask the brain to prove it too.
                let nonce = BrainLaunch.newOwnerToken()
                o["owner_nonce"] = .string(nonce)
                o["owner_proof"] = .string(BrainLaunch.ownerProof(token: token, role: .app, nonce: nonce))
                expectedBrainProof = BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)
            }
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.sessionCreate, ts: clock.now(), data: data))
        events.log("connected to brain, mode \(config.mode.rawValue)")
        // A listener that never answers session.created gets nothing either;
        // the session ends instead of waiting forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + createdTimeout) { [weak self] in
            guard let self, !self.brainVerified, !self.stopped else { return }
            self.events.log("no session.created in time; closing")
            self.events.disconnected(Self.noAnswer)
            self.close()
        }
    }

    /// How long the brain has to answer session.create.
    var createdTimeout: Double = 10
    public static let noAnswer = "xdive's service did not answer in time, so nothing was sent to it."

    /// session.created arrived. The brain the app started must prove it holds
    /// the owner token first; anything else listening on its port gets no
    /// frame, no state and no input.
    func created(_ c: SessionCreated) -> Bool {
        if let expected = expectedBrainProof {
            guard let proof = c.owner_proof, BrainLaunch.proofsMatch(proof, expected) else {
                events.log("brain did not prove it is the one this app started; closing")
                overlay?.model.showError("Another program answered as xdive")
                events.disconnected(Self.unverifiedBrain)
                close()
                return false
            }
        }
        brainVerified = true
        if config.desktopID == nil { ClientSession.current = self }
        if config.captureEnabled {
            if let path = c.live_picture, isOnThisComputer, LiveScreen.canShow { showLive(at: path, to: c.session) } else { startCapture() }
        } else if config.blankFrames {
            startBlankFrames()
        }
        watchDesktops()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
        return true
    }

    public static let unverifiedBrain = "Another program answers on xdive's port and could not prove that it is xdive. Nothing was sent to it."

    private var isOnThisComputer: Bool { ["127.0.0.1", "localhost", "::1", "[::1]"].contains(config.brainURL.host ?? "") }

    /// The service is on this computer, so it looks at the screen in this app's memory, over a line of its own. Without that
    /// line it gets pictures sent, as anywhere else. When the line ends before the session does, it is opened again.
    private func showLive(at path: String, to session: String) {
        let token = config.ownerToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let line = LiveLine.open(path, session: session, token: token)
            DispatchQueue.main.async {
                guard let self, self.connection.isOpen else { return }
                let again = { [weak self] in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self?.connection.isOpen == true { self?.showLive(at: path, to: session) } }
                }
                guard let line else {
                    if self.capturer == nil { self.startCapture() } else if self.liveScreen != nil { again() }
                    return
                }
                let screen = self.liveScreen ?? LiveScreen(after: self.lastFrameSeq)
                (self.liveScreen, self.liveLine) = (screen, line)
                screen.isFor(line.give)
                line.listen(screen.want) {
                    screen.isFor(nil)
                    again()
                }
                if self.capturer == nil { self.startCapture() }
            }
        }
    }

    /// A capturer for this session. A restart (Private mode retry) continues
    /// the numbering: the brain refuses a frame whose seq is not above the
    /// last one it has.
    func newCapturer() -> ScreenCapturer {
        let c = ScreenCapturer(options: configCapture(), clock: clock, live: liveScreen) { [weak self] f in
            DispatchQueue.main.async {
                self?.noteScreenFrame()
                self?.sendFrame(f)
            }
        }
        if brainVerified, config.desktopID == nil, ClientSession.current === self,
           config.ownerToken != nil, config.captureMode == .screen, config.targetApp == nil,
           let endpoint = BrainLaunch.localEndpoint(config.brainURL.absoluteString),
           endpoint.host == "127.0.0.1", endpoint.port == OmniUnitClient.port {
            let capture = OmniCapture { [weak self] unit, capture in
                guard let self else { return }
                await DirectPlaneRuntime.shared.submitOmniCapture(unit, capture: capture, session: self)
            }
            c.omniCapture = capture
            MainActor.assumeIsolated { DirectPlaneRuntime.shared.attachOmniCapture(capture) }
        }
        c.seq = max(c.seq, lastFrameSeq)
        c.onShown = { [weak self] look, mapping in
            DispatchQueue.main.async {
                guard let self, self.connection.isOpen else { return }
                (self.capturing, self.showsLive) = (true, true)
                self.sees(look, mapping)
            }
        }
        c.onFailure = { [weak self, weak c] error in
            DispatchQueue.main.async { if let c { self?.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission) } }
        }
        return c
    }

    func startCapture() {
        showsLive = false
        let c = newCapturer()
        c.onLog = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        c.onHold = { [weak self] why, since in
            DispatchQueue.main.async { self?.heldFrames(why, since: since) }
        }
        c.onError = { [weak self] e in
            DispatchQueue.main.async {
                self?.events.log(e)
                if e.contains("target app exited") { self?.capturing = false }
                if e == ScreenCapturer.needsAccessibility {
                    self?.overlay?.model.showError("Allow Accessibility to share the screen")
                    self?.events.error(ErrorEvent(code: "accessibility", message: e))
                }
            }
        }
        capturer = c
        capturing = true
        Task {
            do { try await c.start() } catch {
                await MainActor.run {
                    self.captureStartFailed(c, error: error, permitted: ScreenCapturer.hasPermission)
                }
            }
        }
        watchTargetApp()
    }

    private var lastCaptureFailure: String?

    /// The socket can be healthy even when capture never produced a frame.
    /// Keep system error text and private app names out of the overlay.
    func captureStartFailed(_ source: ScreenCapturer, error: Error, permitted: Bool) {
        guard capturer === source, !source.stopped else { return }
        (capturing, showsLive) = (false, false)
        let cause = error as NSError
        let message: String
        if !permitted {
            message = "Check Screen Recording permission"
        } else if cause.domain == "xdive", cause.code == 2 {
            message = source.options.targetApp == nil ? "Choose an app to share" : "Show the shared app's window"
        } else {
            message = "Screen capture failed. Try reconnecting."
        }
        events.log("capture failed: \(cause.domain) (\(cause.code))")
        // Launching any app can trigger a retry in Private mode.
        guard lastCaptureFailure != message else { return }
        lastCaptureFailure = message
        overlay?.model.showError(message)
        events.error(ErrorEvent(code: "capture_start", message: message))
    }

    /// False when target-app capture refused (app not on screen yet) or the
    /// bound process exited.
    var capturing = false
    var appObservers: [NSObjectProtocol] = []

    /// Private mode: when the target app launches (or relaunches) after the
    /// session started, or the user switches Space, try capture again. Each
    /// start() binds to the new process instance (pid + start time) from scratch.
    func watchTargetApp() {
        guard config.isPrivate, config.targetApp != nil, appObservers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let retry: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.connection.isOpen, !self.capturing else { return }
                self.capturer?.stop()
                self.events.log("capture: retrying target app")
                self.startCapture()
            }
        }
        appObservers = [
            ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: retry),
            ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication).map { self?.capturer?.ended($0.processIdentifier) }
            },
        ]
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        o.targetApp = config.targetApp
        o.mode = config.captureMode
        o.isOnlyThatDisplay = config.desktopID != nil
        o.isPickedByThem = picked.captureMode == .app
        if config.desktopID == nil, o.mode == .screen, let d = Displays.containing(Displays.pointer) {
            // Screen mode: the display the user is working on (the pointer's).
            o.displayID = d.id
        }
        return o
    }

    private func report(_ actorID: String, surface: String, displayID: CGDirectDisplayID, frame: CGRect, app: String? = nil, placed: Bool? = nil, error: String? = nil) {
        send(EventType.sessionSurface, SessionSurfaceReport(
            actor_id: actorID, surface: surface, display_id: displayID, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height,
            available: CoreGraphicsVirtualDisplayBackend.shared.isAvailable, placed_app: app, placed_ok: placed, error: error))
    }

    /// The AI asked for a desktop of its own, and perhaps an app on it. It gets the one it has, or a new one.
    @MainActor
    private func useOwnDesktop(_ actorID: String, _ c: SessionConfigure) async {
        let desktops = AIDesktops.shared
        if let old = desktops.desktop(ownedBy: actorID, session: c.actor_session), case .failed = old.state { desktops.close(old.id) }
        let id = desktops.desktop(ownedBy: actorID, session: c.actor_session)?.id ?? desktops.open(
            name: nil, ownerID: actorID, ownerName: c.actor_name, session: c.actor_session, width: max(800, min(3840, c.virtual_width ?? 1280)), height: max(600, min(2160, c.virtual_height ?? 800)))
        guard let frame = await desktops.ready(id), let displayID = desktops[id]?.displayID else {
            var why = "Your desktop was closed before it was ready."
            if case .failed(let words)? = desktops[id]?.state { why = words }
            report(actorID, surface: "virtual_display", displayID: 0, frame: .zero, error: why)
            return
        }
        guard !stopped else { return }
        let app = c.place_app_on_virtual?.trimmingCharacters(in: .whitespacesAndNewlines)
        var why: String?
        if let app, !app.isEmpty {
            if c.create_new_window == true {
                // Never the person's own window: they were not asked for it.
                if case .app(let path)? = executor.resolveOpen(app) { why = await desktops.open(app: URL(fileURLWithPath: path), on: id) } else { why = "There is no app named \"\(app)\" on this computer." }
            } else if await !desktops.place(app: app, on: id) {
                why = "\(app) has no window that can move there. Ask for a new one with create_new_window."
            }
        }
        tellDesktops()
        report(actorID, surface: "virtual_display", displayID: displayID, frame: frame, app: app, placed: app?.isEmpty == false ? why == nil : nil, error: why)
    }

    // MARK: - The AIs' own desktops

    /// Each desktop is looked at over a session of its own, with its own pictures, numbers and hands. So this one always stays
    /// with the person's screen, and nothing an AI does on its desktop can land there.
    private var desktopSessions: [String: ClientSession] = [:]
    private var desktopsWatch: AnyCancellable?
    private var toldDesktops: [String: Told] = [:]
    private struct Told: Equatable { let of: [String], theirs: Bool }

    /// Tells the service which desktops there are and whose, whenever that changes.
    private func watchDesktops() {
        guard config.desktopID == nil else { return }
        MainActor.assumeIsolated {
            toldDesktops = ["": Told(of: [], theirs: false)]  // a new service knows nothing yet
            desktopsWatch = AIDesktops.shared.$all.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.tellDesktops() }
        }
    }

    private func tellDesktops() {
        let now: [String: Told] = MainActor.assumeIsolated {
            Dictionary(uniqueKeysWithValues: AIDesktops.shared.all.compactMap { desktop in
                if case .failed = desktop.state { return nil }
                return desktop.ownerID.map { (desktop.id, Told(of: [$0] + (desktop.ownerSession.map { [$0] } ?? []), theirs: desktop.isTheirs)) }
            })
        }
        guard now != toldDesktops, !stopped else { return }
        toldDesktops = now
        for gone in Array(desktopSessions.keys) where now[gone] == nil { rest(gone) }
        let rows: [JSONValue] = now.map { .object(["id": .string($0.key), "of": .array($0.value.of.map(JSONValue.string)), "theirs": .bool($0.value.theirs)]) }
        connection.send(Envelope(type: EventType.desktops, session: sessionID, ts: clock.now(), data: .object(["desktops": .array(rows)])))
    }

    /// An AI wants to see its desktop.
    @MainActor
    private func look(at id: String) async {
        guard desktopSessions[id] == nil, await AIDesktops.shared.ready(id) != nil, !stopped,
              desktopSessions[id] == nil, let displayID = AIDesktops.shared[id]?.displayID else { return }
        var its = SessionConfig()
        its.brainURL = config.brainURL
        its.ownerToken = config.ownerToken
        its.desktopID = id
        its.capture = config.capture
        its.capture.displayID = displayID
        its.captureMode = .screen
        its.captureEnabled = config.captureEnabled
        its.settleMs = config.settleMs
        its.flyToTargets = false
        its.inputTap = false
        its.sendsMicrophone = false
        let session = ClientSession(config: its)
        session.events.disconnected = { [weak self, weak session] _ in
            if let self, self.desktopSessions[id] === session { self.desktopSessions[id] = nil }
        }
        desktopSessions[id] = session
        session.start()
    }

    private func rest(_ id: String) { desktopSessions.removeValue(forKey: id)?.close() }

    /// The app with this name on an AI's desktop, or the front one there. On the person's screen as it always was.
    func appThere(target: String?, bound: ProcessIdentity?) -> NSRunningApplication? {
        let app: NSRunningApplication?
        if let there = executor.desktop {
            let window = there().first { target == nil || $0.appName.caseInsensitiveCompare(target!) == .orderedSame }
            app = window.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
        } else {
            app = AXSearch.app(target: target, bound: bound)
        }
        return app.flatMap { isClosed($0.processIdentifier) ? nil : $0 }
    }

    /// `open` on an AI's own desktop: the app gets a window there. What the person has open stays theirs.
    private func openThere(_ cmd: WireCommand, _ name: String, on id: String, ticket: UUID) {
        let isLink = (try? OpenTarget.linkURL(name)) ?? nil != nil
        let target = isLink ? nil : executor.resolveOpen(name)
        Task { @MainActor in
            var why: String? = isLink ? "On your own desktop, open a browser by its name, then type the address in it." : "open_not_found"
            if case .app(let path)? = target { why = await AIDesktops.shared.open(app: URL(fileURLWithPath: path), on: id) }
            guard self.generation == ticket else { return }
            self.finish(cmd, ExecOutcome(ok: why == nil, error: why, via: why == nil ? "workspace" : "none", postedAt: self.clock.now()))
        }
    }

    /// Where clicks and keys may go, in a dry run too.
    private func keepHandsInTheApp() { handsKept()() }

    /// The same for the queue of the steps: what holds now is read here, and applied there.
    private func handsKept() -> () -> Void {
        let app = config.onlyApp, restricts = config.captureMode.restrictsClicks(targetApp: app)
        return { [executor, simulation] in
            (executor.targetApp, simulation.targetApp) = (app, app)
            executor.restrictClicksToTarget = restricts
        }
    }

    func applySessionConfigure(_ asked: SessionConfigure) {
        // Drive moves the real pointer, Preview and Guide promise that nothing is clicked, and "One app" that nothing else is
        // seen: only the person's own setting changes that, never a message.
        var c = asked
        if let modeRaw = c.mode, let newMode = InputMode(rawValue: modeRaw), newMode != .drive || config.driveConsent,
           picked.mode.postsInput || newMode == picked.mode {
            config.mode = newMode
            executor.mode = newMode
            MainActor.assumeIsolated { DirectPlaneRuntime.shared.setKeepMouseEnforced(newMode != .drive) }
        }
        var captureNeedsRestart = false
        let actorID = (c.actor_id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        if picked.captureMode == .app {
            (c.target_app, c.clear_target_app, c.capture_mode) = (nil, nil, nil)
            if c.surface == "virtual_display" {
                c.surface = nil
                send(EventType.sessionSurface, SessionSurfaceReport(actor_id: actorID, surface: "virtual_display", display_id: 0, x: 0, y: 0, width: 0, height: 0,
                                                                    available: false, error: "only_one_app"))
            }
        }

        if c.detach_virtual == true {
            MainActor.assumeIsolated {
                guard let desktop = AIDesktops.shared.desktop(ownedBy: actorID, session: c.actor_session) else { return }
                AIDesktops.shared.close(desktop.id)
            }
            report(actorID, surface: "screen", displayID: CGMainDisplayID(), frame: CGDisplayBounds(CGMainDisplayID()))
        } else if c.surface == "virtual_display" {
            Task { @MainActor in await useOwnDesktop(actorID, c) }
            return
        }

        if c.clear_target_app == true {
            if config.targetApp != nil || config.captureMode != .screen {
                captureNeedsRestart = true
            }
            config.capture.displayID = CGMainDisplayID()
            config.targetApp = picked.targetApp
            config.captureMode = .screen
        } else if let appName = c.target_app?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            let nextMode: CaptureMode = (c.capture_mode == "screen") ? .screen : .app
            if config.targetApp != appName || config.captureMode != nextMode {
                captureNeedsRestart = true
            }
            config.targetApp = appName
            config.captureMode = nextMode
        } else if let cm = c.capture_mode, let parsed = CaptureMode(rawValue: cm), parsed != config.captureMode {
            config.captureMode = parsed
            captureNeedsRestart = true
        }
        let clears = c.clear_target_app == true, chooses = c.target_app?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if clears || chooses || c.capture_mode != nil {
            // In line behind a step that still runs, and before the next one: the screen never waits for it.
            let keep = handsKept(), owner = clears ? nil : c.actor_session
            work.async { [executor] in
                if clears || chooses {
                    executor.releaseAll()
                    executor.forgetWindows()
                    executor.targetOwner = owner
                }
                keep()
            }
        }
        if captureNeedsRestart, config.captureEnabled {
            lastCaptureFailure = nil
            appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
            appObservers.removeAll()
            capturer?.stop()
            capturer = nil
            capturing = false
            startCapture()
        }
        lastState = nil
        publishState(force: true)
    }

    // MARK: - Outgoing

    /// `isHeard`: it comes from the microphone, so it stays here while that is paused.
    func send<T: Encodable>(_ type: String, _ payload: T, isHeard: Bool = false) {
        guard isHeard ? mayTalk : mayReach, let data = try? JSONValue.from(payload) else { return }
        connection.send(Envelope(type: type, session: sessionID, ts: clock.now(), data: data))
    }

    public func resumeInput() {
        stopped = false
        tap?.resetKillSwitch()
    }

    public func sendText(_ text: String) {
        resumeInput()
        send(EventType.inputTextAppend, InputTextAppend(text: text))
    }

    /// Receives each room.message.out on the main actor, in the order the service sent them.
    public static var roomMessageOut: (@MainActor (RoomMessageOutData) -> Void)?
    /// A friend's cursor (room.cursor.show), leaving (room.cursor.forget), and approved control input (room.control.input).
    public static var roomCursorShow: (@MainActor (RoomCursorFrame) -> Void)?
    public static var roomCursorForget: (@MainActor (_ roomID: String, _ whose: String) -> Void)?
    public static var roomControlInput: (@MainActor (RoomControlInputFrame) -> Void)?
    /// Fired synchronously on global `Esc×2` (`KillSwitch.killAll`) so any active friend control halts instantly (H6).
    public static var onGlobalControlStop: (@MainActor () -> Void)?

    /// The room.cursor.show body as a RoomCursorFrame; nil when a field is missing or wrong.
    static func roomCursorFrame(_ value: JSONValue) -> RoomCursorFrame? {
        guard let data = try? JSONEncoder().encode(value),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return RoomCursorFrame(dict)
    }

    /// The owner's own item on the shared screen (room.item.local). The service seals it for the friends.
    public func sendRoomItem(_ body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        send(EventType.roomItemLocal, value)
    }

    /// Room frames (room.message.in, room.person.left) on this web socket. They go out while the mic is paused, like everything
    /// that doesn't come from it.
    public func sendRoomFrame(_ frame: RoomFrame) {
        switch frame {
        case let .messageIn(roomID, fromActor, payload):
            send(EventType.roomMessageIn, RoomMessageInData(room_id: roomID, from_actor: fromActor, payload: payload))
        case let .personLeft(roomID, actorID, removed):
            send(EventType.roomPersonLeft, RoomPersonLeftData(room_id: roomID, actor_id: actorID, removed: removed))
        }
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        if micPaused { spotter.feed(chunk); return }  // paused: on this device only, never to the brain
        guard mayTalk else { return }
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    /// Push to talk released. Carries the pointer at that moment, so a spoken
    /// "click" (an instant command) lands where the user points. Typed text
    /// carries none: the pointer is then on the popover, not on the app.
    public func endAudio() {
        let p = Displays.pointer
        send(EventType.inputAudioEnd, ["pointer": ClientState.Point(x: Double(p.x).rounded(), y: Double(p.y).rounded())], isHeard: true)
    }

    public func taskAction(_ type: String, id: String) { send(type, ["task_id": id]) }

    /// Name an agent ("": back to its own name); saying the name reaches it.
    public func nameAgent(id: String, name: String) {
        send(EventType.agentName, AgentName(id: id, name: name.prefixScalars(64)))  // the brain refuses longer
    }

    /// The voice each agent's `say` lines are spoken in, by the name the agent
    /// goes by ("xdive" = the planner): voice row ids from session.created
    /// `voices`. Replaces the last map; [:] clears it.
    public func setVoices(_ agents: [String: String]) {
        send(EventType.voicesSet, ["agents": agents])
    }

    /// Rename a seat (seats.set).
    public func setSeat(_ key: String, name: String) {
        send(EventType.seatsSet, ["key": key, "name": name])
    }

    /// Ask the brain to type `text` into the focused field. It runs as a
    /// `type` command through the safety gate in the session's mode, and
    /// comes back down as a normal command. False when there is nothing to type.
    @discardableResult
    public func insertAnswer(_ text: String) -> Bool {
        guard let t = AnswerText.forInsert(text) else { return false }
        resumeInput()
        insertPending = true
        send(EventType.answerInsert, ["text": t])
        return true
    }

    /// The key that was held back last, until the button it would press is judged.
    private var heldBack: (cmd: String, key: KeyOnButton)?
    private func judgedKey(for cmd: WireCommand) -> KeyOnButton? { heldBack.flatMap { $0.cmd == cmd.judged ? $0.key : nil } }

    /// Set while an Insert waits for its `type` line (the brain refuses an
    /// Insert while anything else runs, so the next `type` is the Insert's).
    var insertPending = false

    /// Tests replace this; the app asks macOS which app is frontmost.
    var targetFrontmostCheck: (() -> Bool)?

    func targetFrontmost() -> Bool {
        if let check = targetFrontmostCheck { return check() }
        guard let t = config.targetApp, let pid = capturer?.bound?.pid ?? Apps.find(t)?.processIdentifier else { return false }
        return Apps.frontmost?.processIdentifier == pid
    }

    /// Private mode: Insert types only into the shared app. Background mode
    /// already types into that app's process alone; Drive types into the
    /// frontmost app, so there the shared app must be frontmost. Nil = allowed.
    static func insertRefusal(mode: InputMode, targetApp: String?, targetFrontmost: Bool) -> String? {
        guard let app = targetApp, !app.isEmpty, mode == .drive, !targetFrontmost else { return nil }
        return "off_target_app: AIs may type only in \(app). Switch to it and try again"
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public var canRequestLive: Bool {
        brainVerified && config.ownerToken != nil && config.desktopID == nil && !stopped && !micPaused
    }

    public func startLive(provider: String? = nil, requestID: String? = nil) {
        if requestID == nil { resumeInput() } else if !canRequestLive { return }
        var start = LiveStart(provider: provider, speak: requestID == nil ? speakLive : nil)
        start.request_id = requestID
        send(EventType.liveStart, start)
    }

    /// A temporary output restriction must never change the preference sent with live.start.
    public func silenceLiveOutput() { voice.stop() }

    public func stopLive() {
        send(EventType.liveStop, [String: String]())
        voice.flush()
    }

    /// Answers `ax.query`: the things in the program it names, else in the session's target app, else on the whole screen (always
    /// for "*"). In Private mode only ever the process the capture is bound to. The things are numbered and kept, so a command can
    /// name a number later. Without permission to read names, it says so and lists nothing.
    func answerAX(_ q: AXQuery) {
        if waitsForTheScreens({ [weak self] in self?.answerAX(q) }) { return }
        let target = config.isPrivate ? config.onlyApp : q.app == "*" ? nil : q.app ?? config.targetApp
        let bound = config.isPrivate ? capturer?.bound : nil
        let mapping = latest ?? Displays.mapping(for: ownDisplay)
        let pointer = axPointer(on: mapping)
        let theirs = config.desktopID == nil ? mapping.toShot(Double(Displays.pointer.x), Double(Displays.pointer.y)).map { [$0.x, $0.y] } : nil
        let trusted = axTrusted
        let t0 = Date()
        // Whoever points at something for the person, or asks for xDive itself, hears of its own buttons too, and everybody does while the
        // person's pointer is in there. Somebody who only works doesn't need them.
        let mayShowOwn = !config.isPrivate && config.desktopID == nil
        let isOwn = mayShowOwn && target?.caseInsensitiveCompare(OwnThing.app) == .orderedSame
        let showsOwn = isOwn || mayShowOwn && (q.app == "*" || target == nil && MainActor.assumeIsolated { OwnControls.haveThePointer })
        let wakes = showsOwn && MainActor.assumeIsolated { OwnControls.wakes() }
        axWork.async { [weak self] in
            var reply = AXResult(queryID: q.query_id, app: nil, elements: [], frame: [mapping.shotW, mapping.shotH], pointer: pointer)
            reply.persons_pointer = theirs
            var part: AXSearch.ScreenPart?
            if isOwn {
                reply.app = OwnThing.app
            } else if !trusted() {
                reply.error = "accessibility_off"
            } else if target != nil {
                let app = self?.appThere(target: target, bound: bound)
                reply.app = app?.localizedName ?? target
                if let app {
                    part = AXSearch.collect(of: app, mapping: mapping, limit: 600, maxNodes: 4000, until: Date().addingTimeInterval(1.0))
                    // Its list has what is covered, too, and nobody points at that.
                    if !AXSearch.isOnTop(app.processIdentifier, at: Displays.pointer, mapping: mapping) { reply.persons_pointer = nil }
                    reply.windows = AXSearch.windowRects(of: app, mapping: mapping)
                    reply.keyboard = AXSearch.keyboard(of: app, mapping: mapping)
                }
            } else {
                let isClosed = { (app: pid_t) in self?.isClosed(app) ?? true }
                let whole = AXSearch.screen(mapping: mapping, isClosed: isClosed)
                part = whole.part
                (reply.windows, reply.closed) = (whole.windows.rects, whole.windows.closed.isEmpty ? nil : whole.windows.closed)
                reply.keyboard = Apps.frontmost.flatMap { isClosed($0.processIdentifier) ? nil : AXSearch.keyboard(of: $0, mapping: mapping) }
            }
            var entries = (part?.elements ?? []).map { item in
                ElementEntry(info: item.info, actionable: ElementReader.actionable.contains(item.info.role), snapshot: item.snapshot, ref: item.node)
            }
            if showsOwn, reply.error == nil {
                if wakes { Thread.sleep(forTimeInterval: max(0, OwnControls.wakesWithin + t0.timeIntervalSinceNow)) }
                entries += AsksItself.onMain(within: AsksItself.longest, otherwise: []) { MainActor.assumeIsolated { OwnControls.shown() } }.compactMap { AXSearch.own($0.thing, at: $0.frame, mapping: mapping) }
            }
            let (numbered, cut) = ElementOrdering.numbered(entries, limit: AXSearch.listed)
            reply.elements = numbered.map(\.info)
            reply.truncated = (part?.truncated ?? false) || cut ? true : nil
            reply.coming = part?.coming == true ? true : nil
            let listed = part != nil || !entries.isEmpty
            DispatchQueue.main.async {
                guard let self else { return }
                if listed { reply.table = self.tables.add(numbered) }
                self.send(EventType.axResult, reply)
                self.events.axQuery(q, reply.elements.count, Date().timeIntervalSince(t0) * 1000)
            }
        }
    }

    /// Where a press without a place would land, in picture pixels: the real pointer in Drive mode, else where the executor last
    /// acted. Nil when that is not on this display.
    func axPointer(on mapping: Mapping) -> [Int]? {
        let p = executor.mode == .drive ? Displays.pointer : executor.lastPoint
        guard let p, let s = mapping.toShot(Double(p.x), Double(p.y)) else { return nil }
        return [s.x, s.y]
    }

    /// The screen this session is about: an AI's own desktop, or the person's.
    var ownDisplay: DisplayGeometry {
        config.desktopID == nil ? Self.mainDisplay : Displays.geometry(for: config.capture.displayID ?? 0)
    }

    /// The main display, for a read before any picture exists: its shape only, no pixels. With no active display (screen locked
    /// and asleep, or a headless machine) it takes a fixed 1440 x 900 point shape instead.
    static var mainDisplay: DisplayGeometry {
        Displays.all().first ?? DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
    }

    var blankTimer: Timer?

    /// Gray frames shaped like the main display (no pixels from the screen).
    func startBlankFrames() {
        let display = ownDisplay
        let map = Displays.mapping(for: display)
        guard let jpeg = Self.grayJPEG(width: map.shotW, height: map.shotH) else { return }
        var seq: UInt32 = 0
        let tick = { [weak self] in
            guard let self, !self.stopped else { return }
            seq &+= 1
            self.sendFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: self.clock.now(), width: map.shotW, height: map.shotH,
                                         display: display))
        }
        tick()
        blankTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in tick() }
    }

    static func grayJPEG(width: Int, height: Int) -> Data? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func sendFrame(_ f: CapturedFrame) {
        guard connection.isOpen, mayTalk else { return }
        if let captured = f.screensCaptureTime {
            guard OwnWindows.publishScreenCapture(at: captured, {
                connection.send(media: MediaFrame(kind: .jpeg, ts: f.ts, seq: f.seq, payload: f.jpeg))
                return true
            }) == true else { return }
        } else {
            connection.send(media: MediaFrame(kind: .jpeg, ts: f.ts, seq: f.seq, payload: f.jpeg))
        }
        history.record(seq: f.seq, ts: f.ts, changedRect: f.changedRect)
        let observed = f.mapping
        frames[f.seq] = observed
        if frames.count > 64, let oldest = frames.keys.min() { frames[oldest] = nil }
        sees(f.seq, observed)
        send(EventType.mediaFrameMeta, f.meta)
        events.frame(f)
    }

    /// The service sees the screen as it was in this look, in memory or in a picture that goes out now.
    func sees(_ look: UInt32, _ mapping: Mapping) {
        lastCaptureFailure = nil
        lastFrameSeq = max(lastFrameSeq, look)
        // Whatever held pictures before (even a capture that was restarted while holding) is over.
        if framesHeld != nil { heldFrames(nil, since: 0) }
        latest = mapping
        refreshElements(seq: look, mapping: mapping)
    }

    /// How a spot in the picture an AI has becomes a place on the screen, as it was in that look.
    func mapping(of look: UInt32?) -> Mapping? {
        var its = look.flatMap { liveScreen?.mapping(of: $0) ?? frames[$0] } ?? latest
        // An AI's desktop may stand at another corner since that look. What is on it stands where it stood.
        if config.desktopID != nil, let id = its?.display.id, let now = ScreenPlaces().frame(displayID: id) {
            its?.display.x = now.minX
            its?.display.y = now.minY
        }
        return its
    }

    /// What a command means may be gone since the look it is about.
    func isStale(_ look: UInt32?, at point: (x: Int, y: Int)) -> Bool {
        // Too old to know which copy of the app it showed.
        if let look, mapping(of: nil)?.app != nil, liveScreen?.mapping(of: look) ?? frames[look] == nil { return true }
        return liveScreen?.isStale(look, at: point, ms: config.staleMs) ?? history.isStale(seq: look, now: clock.now(), point: point)
    }

    // MARK: element tables (ax.elements)

    var tables = ElementTableStore<AXNode>()
    /// Whether xDive may read names on screen. A seam for tests, like `drawLookup`.
    var axTrusted: () -> Bool = { AXPermission.trusted }
    var lastTable: (id: String, size: [Int])?
    var readingElements = false
    var pendingElements: (seq: UInt32, mapping: Mapping)?
    public private(set) var elementReads: [Double] = []  // ms per table read, for logs and benches

    /// After each frame, read the target app's element table for it and send
    /// it when it changed (else a short `unchanged` note, so the brain knows
    /// the table it has still holds for this frame). Only with a target app:
    /// the table holds that app's elements and nothing else (in Private mode,
    /// of the process instance the capture is bound to). One read at a time;
    /// the newest frame waiting goes next.
    func refreshElements(seq: UInt32, mapping: Mapping) {
        guard config.targetApp != nil, !stopped else { return }
        let bound = capturer?.bound
        if config.isPrivate && bound == nil { return }
        if readingElements {
            pendingElements = (seq, mapping)
            return
        }
        readingElements = true
        let target = config.targetApp
        axWork.async { [weak self] in
            let t0 = Date()
            let app = self?.appThere(target: target, bound: bound)
            let (entries, truncated) = ElementReader.table(of: app, mapping: mapping)
            let ms = Date().timeIntervalSince(t0) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.readingElements = false
                self.elementReads.append(ms)
                if self.elementReads.count > 200 { self.elementReads.removeFirst(100) }
                self.publishTable(seq: seq, mapping: mapping, entries: entries, truncated: truncated)
                if let next = self.pendingElements {
                    self.pendingElements = nil
                    self.refreshElements(seq: next.seq, mapping: next.mapping)
                }
            }
        }
    }

    func publishTable(seq: UInt32, mapping: Mapping, entries: [ElementEntry<AXNode>], truncated: Bool) {
        guard connection.isOpen else { return }
        let size = [mapping.shotW, mapping.shotH]
        let id = tables.add(entries)
        if let last = lastTable, last == (id, size) {
            send(EventType.axElements, AXElements(table: id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            return
        }
        lastTable = (id, size)
        send(EventType.axElements, AXElements(table: id, frameSeq: seq, frame: size, elements: entries.map(\.info),
                                              truncated: truncated ? true : nil))
    }

    /// The label the overlay shows for the brain's `label`. "Listening" is
    /// the brain's resting label: it sends it between tasks whether or not
    /// anything is heard. It shows only while this client's microphone is
    /// capturing, and as idle otherwise (public #1242). A client that
    /// streams no microphone never shows it (public #1182).
    static func shownLabel(_ label: String, microphoneOpen: Bool) -> String {
        !microphoneOpen && label == AgentLabel.listening.rawValue ? AgentLabel.idle.rawValue : label
    }

    /// This client's microphone is capturing now: the app's answer
    /// (`microphoneOpen`) when it gives one, else whether Live is on.
    var microphoneCapturing: Bool {
        config.sendsMicrophone && (microphoneOpen?() ?? (live != nil))
    }

    /// The frontmost app name the brain may see (it goes into the planner's
    /// context): in Private mode only the target's own name, never another
    /// app's; on the whole screen, whichever app is in front.
    static func reportedFrontmost(name: String?, pid: pid_t?, hasTarget: Bool, targetPID: pid_t?) -> String? {
        guard hasTarget else { return name }
        guard let pid, let targetPID, pid == targetPID else { return nil }
        return name
    }

    /// The front app's bundle id for client.state, only while a key line
    /// would go to that same app (`keysPID`: `Executor.targetPID(at: nil)`).
    /// In Background mode keys go to the app last acted on, which need not be
    /// in front: a Return for a chat window behind must not borrow the
    /// exemption of the editor in front. Unknown or over 255 characters: nil.
    static func reportedBundle(_ bundle: String?, frontPID: pid_t?, keysPID: pid_t?) -> String? {
        guard let bundle, bundle.count <= 255, let frontPID, let keysPID, frontPID == keysPID else { return nil }
        return bundle
    }

    /// Frames held for a while (SecureFieldMask): the brain pauses until they
    /// flow again, and the user sees why.
    var framesHeld: (why: SecureFieldMask.Hold, since: Double)?
    /// The last frame seq sent this session, across capture restarts.
    var lastFrameSeq: UInt32 = 0

    /// When ScreenCaptureKit last delivered a real frame (never the gray
    /// self-test frames). Proof that Screen Recording works even when
    /// `CGPreflightScreenCaptureAccess()` says it does not. The live screen is captured only while somebody looks, and until
    /// that fails it works.
    public var lastScreenFrameAt: Date? { showsLive ? Date() : lastSentFrameAt }
    private var lastSentFrameAt: Date?
    private var showsLive = false

    /// Called on the main queue for every captured screen frame.
    public func noteScreenFrame(at date: Date = Date()) {
        lastSentFrameAt = date
    }

    func heldFrames(_ why: SecureFieldMask.Hold?, since: Double) {
        framesHeld = why.map { ($0, since) }
        if let why {
            events.log("frames held for \(Int(clock.now() - since)) s: \(why.rawValue)")
            overlay?.model.showError(why.overlayText)
        } else {
            events.log("frames flow again")
        }
        lastState = nil  // report the change now
        publishState(force: true)
    }

    /// Report the live acoustic echo-cancellation backend (`"voice-processing-io"` vs `"software-ducking-only"`)
    /// to the Rust service so `echo-suppression.json` selects the exact matching policy row.
    public func updateVqeBackend(_ backend: String) {
        let trimmed = backend.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != config.vqeBackend else { return }
        config.vqeBackend = trimmed
        guard mayTalk else { return }
        lastState = nil
        publishState(force: true)
    }

    /// Also while the mic is paused: what an AI may press is judged by it.
    func publishState(force: Bool = false) {
        guard mayReach else { return }
        let front = config.desktopID == nil ? Apps.frontmost.flatMap { isClosed($0.processIdentifier) ? nil : $0 } : appThere(target: nil, bound: nil)
        let p = Displays.pointer
        guard !busy || force else { return }
        let targetPID = config.targetApp.flatMap { t in capturer?.bound?.pid ?? ScreenCapturer.targetProcess(t)?.processIdentifier }
        let frontName = Self.reportedFrontmost(name: front?.localizedName, pid: front?.processIdentifier,
                                               hasTarget: config.isPrivate, targetPID: targetPID)
        // What Space or Return would press, for the brain's safety gate: read
        // only from the app AX may read (the target, else the frontmost app),
        // off the main thread so an app that hangs cannot stall the client;
        // the next report carries it.
        // Each read carries the last command that had run when it started
        // (`after_cmd`): the brain discards a read that a later focus-moving
        // command may have made stale, however late the read arrives.
        if AXPermission.trusted, !readingFocus {
            readingFocus = true
            let app = appThere(target: config.onlyApp, bound: capturer?.bound)
            let after = lastRanCmd
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let f = AXSearch.focus(of: app)
                DispatchQueue.main.async {
                    self?.lastFocus = f
                    self?.lastFocusAfter = after
                    self?.readingFocus = false
                }
            }
        }
        let focus = lastFocus
        var s = ClientState(held: executor.held.names, frontmostApp: frontName, pointerX: p.x.rounded(), pointerY: p.y.rounded(),
                            axFocus: focus.map { ($0.role, $0.title) }, focusContext: focus?.context,
                            focusAfterCmd: lastFocusAfter)
        // Its bundle id under the same rule, and only while keys go to it:
        // the safety gate lets Return in a text area run only in a short list
        // of editor apps it names.
        s.frontmost_bundle = Self.reportedBundle(
            Self.reportedFrontmost(name: front?.bundleIdentifier, pid: front?.processIdentifier,
                                   hasTarget: config.isPrivate, targetPID: targetPID),
            frontPID: front?.processIdentifier, keysPID: config.targetApp == nil ? executor.targetPID(at: nil) : targetPID)
        s.frames_held = framesHeld?.why.rawValue
        s.frames_held_since = framesHeld?.since
        s.closed_apps = picked.captureMode == .app ? nil : OpenManagers.shared.names
        // Only on change, and the pointer only coarsely, to keep traffic low.
        var coarse = s
        coarse.pointer = .init(x: (p.x / 50).rounded() * 50, y: (p.y / 50).rounded() * 50)
        guard coarse != lastState else { return }
        lastState = coarse
        var data = (try? JSONValue.from(s)) ?? [:]
        if case .object(var o) = data {
            o["drive_consent"] = .bool(config.driveConsent)
            o["vqe_backend"] = .string(config.vqeBackend)
            data = .object(o)
        }
        connection.send(Envelope(type: EventType.clientState, session: sessionID, ts: clock.now(), data: data))
    }

    // MARK: - Incoming

    private func owner(of by: String?) -> ActorSeen? {
        guard let by, !by.isEmpty, by != "xdive", let overlay else { return nil }
        return MainActor.assumeIsolated { overlay.cursors.actors.first { $0.goes(by: by) } }
    }

    func handle(_ env: Envelope) {
        // Before the brain is verified only session.created counts: no
        // command, AX query or confirmation from it runs.
        guard mayReach || env.type == EventType.sessionCreated else { return }
        switch env.type {
        case EventType.micState:
            if let m = try? env.payload(MicState.self) {
                if let updated = m.resume_phrases {
                    micResumePhrases = updated
                }
                // Every new session starts "open" at the service; that never undoes a pause made here.
                if m.state == "paused" || m.how != "session.create" {
                    applyMicPaused(m.state == "paused")
                } else if micPaused {
                    // Refresh or stop the on-device spotter immediately if resume phrases changed while paused.
                    spotter.start(phrases: micResumePhrases)
                }
            }
        case EventType.sessionCreated:
            guard !brainVerified else { return }  // one per session
            if let c = try? env.payload(SessionCreated.self), created(c) {
                sessionID = c.session
                dropStickers()  // this session says its own
                seenCmds.reset()  // a new session numbers its commands from 1 again
                overlay?.screenLayer.loadLiveServiceIfReachable()
                events.connected(c)
            }
        case "sticker.show":
            // handle runs on the main queue (BrainConnection).
            MainActor.assumeIsolated { StickerDirectOverlayController.shared.show(env.data.anyValue as? [String: Any] ?? [:]) }
        case "sticker.clear":
            if let id = env.data["id"]?.string { MainActor.assumeIsolated { StickerDirectOverlayController.shared.clear(id: id) } }
        case EventType.labelUpdated:
            if let l = try? env.payload(LabelUpdated.self) {
                // The first response can take seconds. A confirmation
                // is waiting for the user to click or type.
                planning = l.label == "Thinking" || l.label == "Working"
                if l.label == "Paused" || l.label == "Listening" {
                    takeoverPending = false
                    halt(nack: nil)
                }
                let label = staysListening?() == true && ["Thinking", "Working", "Idle"].contains(l.label) ? "Listening" : l.label
                overlay?.model.setLabel(Self.shownLabel(label, microphoneOpen: microphoneCapturing), detail: l.detail, actor: owner(of: l.by))
                events.label(l)
            }
        case EventType.inputAudioEnded:
            events.audioEnded()
        case EventType.agentsUpdated:
            break  // actors.updated already carries the roster.
        case EventType.actorsUpdated:
            if let a = try? env.payload(ActorsUpdated.self) { events.actors(a.actors) }
        case EventType.triggerOperation, EventType.surfacePlacement:
            if let trig = try? env.payload(TriggerOperationEvent.self), !trig.resolvedOperation.isEmpty {
                events.triggerOperation(trig)
            } else if case .object(let map) = env.data,
                      case .string(let anchor) = map["anchor"] {
                let op = anchor == "floating" ? "undock" : "dock"
                events.triggerOperation(TriggerOperationEvent(operation: op, args: map))
            }
        case EventType.placedUpdated:
            if let p = try? env.payload(PlacedUpdated.self) {
                overlay?.screenLayer.syncPlacedItems(p.items)
                events.placed(p.items)
            }
        case EventType.commands:
            guard !takeoverPending else { return }  // old commands may still be in flight
            if let c = try? env.payload(CommandsEvent.self) {
                let verifyMap = Self.extractVerifyRequests(from: env.data)
                // A command delivered again never runs twice; the brain
                // already has (or will get) the first run's result.
                let fresh = c.cmds.filter { cmd in
                    if seenCmds.take(cmd.cmd_id) { return true }
                    events.log("cmd \(cmd.cmd_id): delivered again, not run")
                    return false
                }
                for cmd in fresh {
                    if let by = cmd.by, !by.isEmpty { lastCommand = (by, clock.now()) }
                    if let req = verifyMap[cmd.cmd_id] {
                        pendingVerifications[cmd.cmd_id] = req
                    }
                }
                queue += fresh.map { var w = $0; if w.frame_seq == nil { w.frame_seq = c.frame_seq }; return w }
                pump()
            }
        case EventType.markShow:
            if let marks = try? env.payload(MarkShow.self) { showMarks(marks) }
        case EventType.markClear:
            if let marks = try? env.payload(MarkClear.self) { clearMarks(marks) }
        case EventType.cursorChange:
            if let ask = try? env.payload(CursorChange.self) { changeCursors(ask) }
        case EventType.roomMessageOut:
            if let message = try? env.payload(RoomMessageOutData.self) {
                // handle runs on the main queue (BrainConnection), so the order the service sent them is kept.
                MainActor.assumeIsolated { ClientSession.roomMessageOut?(message) }
            }
        case EventType.roomCursorShow:
            if let frame = Self.roomCursorFrame(env.data) {
                MainActor.assumeIsolated { ClientSession.roomCursorShow?(frame) }
            }
        case EventType.roomCursorForget:
            if let room = env.data["room_id"]?.string, let whose = env.data["whose"]?.string {
                MainActor.assumeIsolated { ClientSession.roomCursorForget?(room, whose) }
            }
        case EventType.roomControlInput:
            if let frame = try? env.payload(RoomControlInputFrame.self) {
                MainActor.assumeIsolated { ClientSession.roomControlInput?(frame) }
            }
        case EventType.userSettingsUpdated:
            MainActor.assumeIsolated { events.userSettingsUpdated(env.data) }
        case EventType.windowPolicyUpdated:
            if let doc = try? env.payload(WindowPolicyDocument.self) {
                WindowPolicyStore.shared.applyRemote(doc)
            }
        case EventType.compiledBindingsUpdated:
            if let doc = try? env.payload(CompiledBindingsDocument.self) {
                CompiledBindingStore.shared.applyRemote(doc)
            }
        case EventType.compiledLeasesUpdated:
            if let snapshot = try? env.payload(CompiledLeasesSnapshot.self) {
                MainActor.assumeIsolated { DirectPlaneRuntime.shared.applyRemoteLeases(snapshot) }
            }
        case "computer.escalated":
            if case .object(let map) = env.data {
                let reason = map["escalation_reason"]?.string ?? "Needs review"
                overlay?.model.setLabel("Needs review", detail: reason)
                events.log("computer.escalated: \(reason)")
            }
        case EventType.safetyStarted, EventType.safetyFinished:
            if let s = try? env.payload(SafetyEvent.self) {
                if env.type == EventType.safetyStarted { preview(s) }
                events.safety(s, env.type == EventType.safetyFinished)
                if s.outcome == "block" || s.withdrawn == true {
                    if previewIDs[s.by] == s.cmd_id {
                        previewIDs[s.by] = nil
                        if let by = s.by { MainActor.assumeIsolated { overlay?.cursors.withdraw(by) } }
                    }
                    if s.by == nil || s.cmd_id == companionPreview { overlay?.model.cancelPreview() }
                    if s.outcome == "block" { refused(s.by, s.reason ?? "Blocked for safety") }
                }
            }
        case EventType.confirmRequest:
            guard !takeoverPending else { return }
            if let r = try? env.payload(ConfirmRequest.self) { confirm(r) }
        case EventType.confirmWithdrawn:
            if let id = env.data["confirm_id"]?.string { overlay?.model.withdrawQuestion(id) }
        case EventType.inkDraw:
            if let i = try? env.payload(InkDraw.self) { ink(i) }
        case EventType.say:
            if let s = try? env.payload(SayEvent.self) { say(s.text) }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if t.state == "done", overlay?.model.state != .error { overlay?.model.set(state: .done, actor: owner(of: t.by)) }
                events.task(t)
            }
        case EventType.watchLink:
            if let w = try? env.payload(WatchLink.self) { events.watchLink(w) }
        case EventType.sessionConfigure:
            if let cfg = try? env.payload(SessionConfigure.self) { applySessionConfigure(cfg) }
        case EventType.desktopLook:
            if let id = env.data["id"]?.string { Task { @MainActor in await look(at: id) } }
        case EventType.desktopRest:
            if let id = env.data["id"]?.string { rest(id) }
        case EventType.modeHeld:
            let recent = lastCommand.flatMap { clock.now() - $0.at < 5 ? $0.by : nil }
            let by = env.data["by"]?.string ?? env.data["actor_id"]?.string ?? inFlight?.by ?? recent
            events.modeHeld(by)
        case EventType.axQuery:
            if let q = try? env.payload(AXQuery.self) { answerAX(q) }
        case "live.request":
            guard brainVerified, config.ownerToken != nil, config.desktopID == nil,
                  let id = env.data["request_id"]?.string, let who = env.data["who"]?.string,
                  let targeted = env.data["targeted"]?.bool else { return }
            events.liveRequest(id, who, targeted, env.data["dictate"]?.bool == true)
        case "dictation.state":
            if brainVerified, let id = env.data["request_id"]?.string {
                events.dictationRequest(id, env.data["approved"]?.bool == true)
            }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                live = l.on ? l : nil
                if !l.on { voice.flush() }
                overlay?.model.set(state: l.on && config.sendsMicrophone ? .listening : .idle)
                if let e = l.message ?? l.error { overlay?.model.showError(e) }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            if let t = try? env.payload(LiveTranscript.self) {
                if t.role == "user" {
                    if let model = overlay?.model { model.transcript(model.hears == nil && !t.isPartial ? t.text : "") }
                } else { overlay?.model.say(t.text) }
                events.liveTranscript(t)
            }
        case EventType.liveActivity:
            if let a = try? env.payload(LiveActivity.self) {
                if a.interrupted == true { voice.flush() }
                if a.who == "user", a.active, !busy { overlay?.model.set(state: .listening) }
                events.liveActivity(a)
            }
        case EventType.clockReport:
            if let c = try? env.payload(ClockReport.self) { events.clock(c) }
        case EventType.voiceGateRejected, "voice.gate.rejected":
            let rejected = (try? env.payload(VoiceGateRejectedEvent.self)) ?? VoiceGateRejectedEvent()
            events.voiceGateRejected(rejected)
        case EventType.voiceSubstitution:
            if let change = try? env.payload(VoiceSubstitution.self), !change.key.isEmpty { events.voiceSubstitution(change) }
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.code == "insert" || e.code == "bad_event" { insertPending = false }  // that Insert will not come down
                // A plain line that fits; the app puts the whole reason in the answer card.
                let short = CompanionNotice.error(code: e.code, message: e.message).short
                // Nobody can speak, but what is being done goes on.
                if e.code == "voice" { overlay?.model.say(short) } else { overlay?.model.showError(short) }
                events.error(e)
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    private var companionPreview: String?
    private var previewIDs: [String?: String] = [:]

    /// Never borrow a position from a different desktop. The preview is speculative:
    /// look again for the actual command, since the person can switch spaces in between.
    private func inView(_ node: AXNode?, _ backend: Executor, then use: @escaping (Bool) -> Void) {
        guard let node, backend.mode == .background, backend.desktop == nil else { return use(true) }
        let ticket = generation
        work.async { [weak self] in
            guard self?.generation == ticket else { return }
            let visible = backend.windowOf(node)?.isInView == true
            DispatchQueue.main.async {
                guard self?.generation == ticket else { return }
                use(visible)
            }
        }
    }

    func preview(_ s: SafetyEvent) {
        guard !takeoverPending, !stopped, config.flyToTargets, overlay != nil,
              inFlight == nil || inFlight?.by != s.by else { return }
        let entry = s.element.flatMap { tables.lookup(table: $0.table, n: $0.n) }
        guard s.element == nil || entry != nil,
              let p = entry?.snapshot.center.map({ CGPoint(x: $0.x, y: $0.y) }) ?? Self.previewPoint(s, mapping: mapping(of: s.frame_seq)) else { return }
        previewIDs[s.by] = s.cmd_id
        inView(entry?.ref, executor) { [weak self] visible in
            guard let self, self.previewIDs[s.by] == s.cmd_id, visible, let o = self.overlay else { return }
            if let by = s.by, MainActor.assumeIsolated({ o.cursors.aim(by, at: p, touching: false) }) { return }
            self.companionPreview = s.cmd_id
            o.model.preview(to: p)
        }
    }

    /// The global point a `computer.safety.started` target names, or nil.
    static func previewPoint(_ s: SafetyEvent, mapping: Mapping?) -> CGPoint? {
        guard let t = s.target, let m = mapping, t.x.isFinite, t.y.isFinite else { return nil }
        let g = m.toGlobal(t.x, t.y)
        return CGPoint(x: g.x, y: g.y)
    }

    /// The pill waits the shorter of the brain's countdown and Settings.
    /// A missing or nonsense value falls back to the 10 s cap.
    static func confirmWait(requested: Double, limit: Double) -> Double {
        let cap = limit.isFinite && limit > 0 ? limit : 10
        let asked = requested.isFinite && requested > 0 ? requested : cap
        return min(asked, cap)
    }

    func confirm(_ r: ConfirmRequest) {
        if let o = overlay {
            o.model.requestConfirm(
                id: r.confirm_id,
                summary: r.summary,
                countdown: r.stays == true ? r.countdown_s : Self.confirmWait(requested: r.countdown_s, limit: confirmCountdown),
                confirmationTier: ConfirmationTier(rawTier: r.confirmation_tier),
                who: r.who,
                patience: r.countdown_s
            )
        } else {
            let ok = config.autoConfirm ?? false
            events.log("confirmation \(ok ? "approved" : "denied") by --confirm policy")
            send(EventType.confirmReply, ConfirmReply(confirmID: r.confirm_id, approved: ok))
        }
    }

    func ink(_ i: InkDraw) {
        guard let o = overlay, let m = latest else { return }
        let x = i.params["x"]?.double ?? 0, y = i.params["y"]?.double ?? 0
        let w = i.params["w"]?.double ?? i.params["r"].map { ($0.double ?? 10) * 2 } ?? 40
        let h = i.params["h"]?.double ?? w
        let a = m.toGlobal(x, y), b = m.toGlobal(x + w, y + h)
        let color = Theme.Palette.canopy
        o.model.draw(.init(shape: i.shape, rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), color: color,
                           until: BuddyModel.now + Double(i.ttl_ms ?? 1200) / 1000, text: i.params["text"]?.string,
                           clip: inkClip(m)))
    }

    /// A `say` line: the bubble. The service speaks it.
    func say(_ text: String) {
        overlay?.model.say(text)
        events.say(text)
    }

    /// Where ink may land: the target app's windows (the process the capture
    /// is bound to), else the frame's area. Global points.
    func inkClip(_ m: Mapping?) -> [CGRect]? {
        if config.targetApp != nil {
            guard let pid = capturer?.bound?.pid else { return m.map { [Self.area($0)] } ?? [] }
            // In view only: a mark for a window on another desktop would land on whatever is in view there.
            return ScreenCapturer.windowsInView(pid: pid).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        }
        return m.map { [Self.area($0)] }
    }

    static func area(_ m: Mapping) -> CGRect {
        CGRect(x: m.display.x, y: m.display.y, width: m.display.widthPt, height: m.display.heightPt)
    }

    /// Point and screen-layer lines: what they show, in global points (pure, testable).
    /// `area`: the element's frame for `#N` lines; `bounds`: its display.
    static func mark(for c: Command, mapping m: Mapping?, area: CGRect? = nil, at center: CGPoint? = nil,
                     bounds: CGRect? = nil) -> GuideMark? {
        func g(_ x: Double, _ y: Double) -> CGPoint? { m.map { let p = $0.toGlobal(x, y); return CGPoint(x: p.x, y: p.y) } }
        switch c {
        case .pointAt(let x, let y, let label):
            guard let p = g(Double(x), Double(y)) else { return nil }
            return GuideMark(kind: "point", point: p, rect: CGRect(origin: p, size: .zero), label: label)
        case .pointElement(_, let label):
            guard let p = center else { return nil }
            return GuideMark(kind: "point", point: p, rect: area ?? CGRect(origin: p, size: .zero), label: label)
        case .screenLayer(let op):
            if let area, op.element != nil {
                return GuideMark(kind: op.kind, point: CGPoint(x: area.midX, y: area.midY), rect: area, label: op.text ?? op.id)
            }
            if op.nums.count >= 4, let a = g(op.nums[0], op.nums[1]) {
                if op.kind == "arrow" || op.kind == "line", let b = g(op.nums[2], op.nums[3]) {
                    let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                    return GuideMark(kind: op.kind, point: b, rect: rect, label: op.text)
                }
                if let m {
                    let sx = m.display.widthPt / Double(max(1, m.shotW))
                    let sy = m.display.heightPt / Double(max(1, m.shotH))
                    let rect = CGRect(
                        x: m.display.x + op.nums[0] * sx,
                        y: m.display.y + op.nums[1] * sy,
                        width: op.nums[2] * sx,
                        height: op.nums[3] * sy
                    )
                    return GuideMark(kind: op.kind, point: CGPoint(x: rect.midX, y: rect.midY), rect: rect, label: op.text)
                }
            }
            if op.nums.count >= 2, let a = g(op.nums[0], op.nums[1]) {
                let r: CGRect
                if op.nums.count == 3, let m {
                    let radius = op.nums[2] * m.display.widthPt / Double(max(1, m.shotW))
                    r = CGRect(x: a.x - radius, y: a.y - radius, width: radius * 2, height: radius * 2)
                } else {
                    r = CGRect(origin: a, size: .zero)
                }
                return GuideMark(kind: op.kind, point: a, rect: r, label: op.text)
            }
            if op.kind == "answer" || op.kind == "erase" || op.kind == "card" || op.text != nil || op.id != nil {
                return GuideMark(kind: op.kind, label: op.text ?? op.id)
            }
            return nil
        case .clearInk:
            return GuideMark(kind: "clear")
        default:
            return nil
        }
    }

    /// Show a point or `clear`. The overlay flies, the real pointer never moves.
    /// Screen-layer ops go through `runScreenLayer`, which checks password fields and pause state.
    func show(_ c: Command, by: String?, mapping: Mapping?, outcome out: ExecOutcome) {
        guard let mark = Self.mark(for: c, mapping: mapping, area: out.area, at: out.cursor) else { return }
        events.guide(mark)
        guard let o = overlay else { return }
        switch mark.kind {
        case "clear":
            o.model.clearInk()
            o.screenLayer.takeAway([by ?? "agent:xdive"])
        case "point":
            guard let p = mark.point else { return }
            let named = MainActor.assumeIsolated { by.map { o.cursors.act(c.asAMove, at: p, by: $0) } == true }
            if !named { o.model.point(to: p) }
            if let r = mark.rect, r.width > 2, r.height > 2 {
                let padded = r.insetBy(dx: -4, dy: -4)
                o.screenLayer.pushMarkOperation([
                    "op": "add",
                    "kind": "box",
                    "tool": "box",
                    "made_by": by ?? "agent:xdive",
                    "color": colour(of: by) ?? "",
                    "layer_path": "layer:default",
                    "points": [[Double(padded.minX), Double(padded.minY)], [Double(padded.maxX), Double(padded.maxY)]],
                    "rect": [Double(padded.minX), Double(padded.minY), Double(padded.width), Double(padded.height)],
                ])
            }
            if let label = mark.label, !label.isEmpty {
                let below = max(p.y + 34, (mark.rect?.maxY ?? p.y) + 8)
                o.screenLayer.pushMarkOperation([
                    "op": "add",
                    "kind": "text",
                    "tool": "text",
                    "made_by": by ?? "agent:xdive",
                    "color": colour(of: by) ?? "",
                    "layer_path": "layer:default",
                    "text": label,
                    "points": [[Double(p.x), Double(below)]],
                ])
            }
        default:
            break
        }
    }

    /// What an AI draws has the colour of its cursor.
    private func colour(of by: String?) -> String? {
        guard let by, let overlay else { return nil }
        return MainActor.assumeIsolated { overlay.cursors.hex(of: by) }
    }

    /// Forward an open screen-layer operation into the canonical ScreenLayerHostController,
    /// enforcing pause and password-field safety before pushing to the JS bridge.
    func runScreenLayer(_ cmd: WireCommand, _ asked: ScreenLayerOp, mapping: Mapping?, element: (node: AXNode, frame: CGRect)?, ticket: UUID) {
        func done(_ out: ExecOutcome) { if generation == ticket { finish(cmd, out) } }
        guard let o = overlay else {
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        var op = asked
        op.params["by"] = op.params["by"] ?? cmd.by.map(JSONValue.string)
        op.params["color"] = op.params["color"] ?? colour(of: cmd.by).map(JSONValue.string)
        if op.kind == "erase" {
            o.screenLayer.applyScreenLayerOp(op, mapping: mapping, elementFrame: element?.frame)
            events.guide(GuideMark(kind: "erase", label: op.id))
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
        if o.screenLayer.isPaused {
            done(ExecOutcome(ok: false, error: "draw_paused: the user turned drawing off", via: "none"))
            return
        }
        let pointer = Displays.pointer
        let displays = Displays.all()
        let effectiveMapping: Mapping? = mapping ?? displays.first.map { d in
            Mapping(shotW: max(1, Int(d.widthPt.rounded())), shotH: max(1, Int(d.heightPt.rounded())), display: d)
        }
        let mark = Self.mark(for: .screenLayer(op), mapping: effectiveMapping, area: element?.frame)
        let targetRect = mark?.rect ?? CGRect(origin: pointer, size: .zero)
        let center = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let free = op.kind == "answer" && op.nums.isEmpty && element == nil
        let target = config.targetApp
        axWork.async { [weak self] in
            guard let self else { return }
            let pid = target.flatMap { Apps.find($0)?.processIdentifier } ?? element?.node.pid
            let found = free ? (window: nil, fields: []) : self.drawLookup(center, pid, element == nil)
            let covers = SecureFields.covers(targetRect, fields: found.fields)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if covers {
                    done(ExecOutcome(ok: false, error: "draw_secure_field: never drawn over a password field", via: "none"))
                    return
                }
                o.screenLayer.applyScreenLayerOp(op, mapping: effectiveMapping, elementFrame: element?.frame)
                self.events.guide(mark ?? GuideMark(kind: op.kind, point: center, rect: targetRect, label: op.text))
                done(ExecOutcome(ok: true, via: "overlay", postedAt: self.clock.now(), cursor: mark?.point ?? center))
            }
        }
    }

    // MARK: - Commands

    /// On an AI's desktop: while the screens move, nothing is where it was. `again` comes a moment later.
    private func waitsForTheScreens(_ again: @escaping () -> Void) -> Bool {
        guard config.desktopID != nil, MainActor.assumeIsolated({ AIDesktops.shared.isSettling }) else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: again)
        return true
    }

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard inFlight == nil, !queue.isEmpty else { return }
        if waitsForTheScreens({ [weak self] in self?.pump() }) { return }
        let cmd = queue.removeFirst()
        inFlight = cmd
        previewIDs[cmd.by] = nil
        busy = true
        if let desktop = config.desktopID, !MainActor.assumeIsolated({ AIDesktops.shared.mayAct(on: desktop) }) {
            finish(cmd, ExecOutcome(ok: false, error: AIDesktops.personIsIn, via: "none"))
            return
        }
        let mapping = mapping(of: cmd.frame_seq)
        let command: Command
        if let native = cmd.native {
            guard let seq = cmd.frame_seq, cmd.by?.isEmpty == false, cmd.element == nil, cmd.window_element == nil,
                  let seen = liveScreen?.mapping(of: seq) ?? frames[seq], let mapping, seen == mapping,
                  let event = native.command(in: mapping) else {
                finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
                return
            }
            command = event
        } else {
            let parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
            guard let legacy = parsed?.command else {
                var reason = "unparsed"
                if case .rejected(let r)? = parsed?.result { reason = r }
                finish(cmd, ExecOutcome(ok: false, error: "bad_command: \(reason)", via: "none"))
                return
            }
            command = legacy
        }
        if insertPending, case .type = command {
            insertPending = false
            let mode = cmd.mode.flatMap(InputMode.init(rawValue:)) ?? config.mode
            if let refusal = Self.insertRefusal(mode: mode, targetApp: config.targetApp, targetFrontmost: targetFrontmost()) {
                finish(cmd, ExecOutcome(ok: false, error: refusal, via: "none"))
                return
            }
        }
        guard let backend = backend(for: cmd) else {
            finish(cmd, ExecOutcome(ok: false, error: "mode_unavailable", via: "none"))
            return
        }
        let ticket = generation
        if command.element != nil {
            runElement(cmd, command, backend: backend, ticket: ticket)
            return
        }
        if case .copyRegion = command {
            // No screen point to act on, so no stale check: the picture is the
            // frame region the model chose, cut by the brain.
            finish(cmd, backend.copyPicture(cmd.image.flatMap { Data(base64Encoded: $0.png) }))
            return
        }
        // inspect posts no input, and the brain cuts its zoom from the turn's
        // own frame: a screen that changed since is not a reason to fail it
        // (public #938).
        let readsItsFrame: Bool = { if case .inspect = command { return true } else { return false } }()
        if !readsItsFrame, let pt = command.point, isStale(cmd.frame_seq, at: pt) {
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        if cmd.window_element != nil, command.point != nil, backend.mode == .background, backend.desktop == nil {
            runElement(cmd, command, backend: backend, ticket: ticket)
            return
        }
        if let desktop = config.desktopID, case .open(let name) = command {
            openThere(cmd, name, on: desktop, ticket: ticket)
            return
        }
        // Never block the serial input queue (and therefore Stop) on a wait.
        if case .wait(let ms) = command {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.finish(cmd, ExecOutcome(ok: true, via: "noop", postedAt: self.clock.now()))
            }
            return
        }
        if command.isShow {
            // Point and ink: the executor checks the mode (and posts nothing),
            // then the overlay shows it; the ack does not wait for the flight.
            let out = backend.execute(command, mapping: mapping)
            if out.ok, case .screenLayer(let op) = command {
                runScreenLayer(cmd, op, mapping: mapping, element: nil, ticket: ticket)
                return
            }
            if out.ok { show(command, by: cmd.by, mapping: mapping, outcome: out) }
            finish(cmd, out)
            return
        }
        let go: () -> Void = { [weak self] in
            self?.dispatch(cmd, command, backend, mapping, nil, ticket)
        }
        guard case .open = command else { return go() }
        Self.whenKnown(tries: 40, isComing: { [weak self] in
            guard let self, self.generation == ticket else { return nil }
            return self.config.isPrivate && self.capturing && self.capturer?.bound == nil
        }, go)
    }

    /// The app was chosen a moment ago and its picture is still starting: a web address waits for it, up to two seconds, instead
    /// of being refused because nobody knows yet which browser it is. `isComing` nil: it was stopped, nothing is done.
    static func whenKnown(tries: Int, isComing: @escaping () -> Bool?, _ go: @escaping () -> Void) {
        guard let waits = isComing() else { return }
        guard waits, tries > 0 else { return go() }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { whenKnown(tries: tries - 1, isComing: isComing, go) }
    }

    /// Give the view up to a second to draw this contact. A missing frame must not block the queue.
    @MainActor private func touch(_ cmd: WireCommand, _ command: Command, at point: CGPoint?, then send: @escaping () -> Void) {
        guard let o = overlay else { return send() }
        let by = cmd.by
        let named = by.map { o.cursors.aim($0, at: point, touching: true) } == true
        guard let point else { return send() }
        let request = CursorContact(point)
        let visible: () -> Bool, current: () -> Bool
        if named, let by {
            guard let cursor = o.cursors.shown.first(where: { o.cursors.goes($0, by: by) }) else { return send() }
            visible = { [weak o, weak cursor] in
                guard let o, let cursor, let screen = cursor.screen, screen.contains(point) else { return false }
                return cursor.here && o.cursors.away != screen && o.cursors.shown.contains { $0 === cursor }
            }
            guard cursor.place.tip == point, visible() else { return send() }
            cursor.place.contact = request
            current = { [weak cursor] in cursor?.place.contact === request && cursor?.place.tip == point }
        } else {
            companionPreview = nil
            o.model.arrive(at: point)
            visible = { [weak model = o.model] in
                guard let model else { return false }
                return model.visible && !model.hideForCapture && OverlayRootView.showsBuddyOrb(model)
            }
            guard visible() else { return send() }
            o.model.contact = request
            current = { [weak model = o.model] in model?.contact === request && model?.pose.tip == point }
        }
        guard let window = o.cursorWindow(point) else { return send() }
        let id = ObjectIdentifier(self)
        let deadline = DispatchTime.now() + .seconds(1)
        o.waitingForCursor[id] = { [weak self, weak o] in
            guard let o else { return }
            let hidden = !visible() || o.cursorWindow(point) == nil
            guard request.seen || hidden || !current() || DispatchTime.now() >= deadline else { return }
            o.waitingForCursor[id] = nil
            request.afterLayout = nil
            guard let self, self.inFlight?.cmd_id == cmd.cmd_id else { return }
            // Another session may have taken the cursor, or the picture may have changed while we waited.
            if !current() || command.point.map({ self.isStale(cmd.frame_seq, at: $0) }) == true {
                return self.finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            }
            if let desktop = self.config.desktopID, !AIDesktops.shared.mayAct(on: desktop) {
                return self.finish(cmd, ExecOutcome(ok: false, error: AIDesktops.personIsIn, via: "none"))
            }
            if request.seen { CATransaction.flush() }
            send()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.displayIfNeeded()
        request.afterLayout = { [weak o] in o?.waitingForCursor[id]?() }
        o.waitingForCursor[id]?()
        if request.afterLayout != nil {
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak request] in request?.afterLayout?() }
        }
    }

    private func refused(_ by: String?, _ words: String) {
        guard config.flyToTargets, let o = overlay else { return }
        if let by, MainActor.assumeIsolated({ o.cursors.receipt(by, move: nil, refusal: words) }) { return }
        o.model.showError(words)
    }

    static func refusal(_ error: String?) -> String {
        if error == PostError.noPostAccess.description { return "Input is blocked. Allow xDive in Accessibility." }
        if error == Executor.copyGone { return "That window is gone. Open it again." }
        if error == Executor.ownWindows || error?.hasPrefix("nothing was pressed: blocked by window policy") == true {
            return "Blocked by your protected apps & windows list."
        }
        if error == Executor.personIsThere || error == Executor.anotherIsThere { return "The app is busy. Try again in a moment." }
        switch error?.components(separatedBy: ":").first {
        case "covered", "off_target_window": return "Another window is in the way. Bring the target forward."
        case "window_unknown": return "I can’t tell which window to press. Check the window first."
        case "press_unsure": return "The app didn’t answer. Check whether it worked before pressing again."
        case "stale_target", "needs_a_look": return "The target changed. Check it before retrying."
        case "guide_mode": return "Guide only points. You can press it."
        case "password_manager": return "Only you can use the password manager."
        case "element_disabled": return "This control is disabled. Wait until it’s available."
        case "no_target_app", "off_target_element": return "I can’t find the window. Open it again."
        default: return "I couldn’t finish. Check the window before retrying."
        }
    }

    func runElement(_ cmd: WireCommand, _ command: Command, backend: Executor, ticket: UUID) {
        let reference = command.element == nil ? cmd.window_element : cmd.element
        guard let ref = reference, command.element == nil || ref.n == command.element, let entry = tables.lookup(table: ref.table, n: ref.n) else {
            // An unknown or dropped table: the brain replans on a newer one.
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        let mapping = latest ?? Displays.mapping(for: ownDisplay)
        inView(entry.ref, backend) { [weak self] visible in
            guard let self else { return }
            if !visible {
                if let by = cmd.by { MainActor.assumeIsolated { self.overlay?.cursors.withdraw(by) } }
                if self.companionPreview == cmd.cmd_id { self.overlay?.model.cancelPreview() }
            }
            self.dispatch(cmd, command, backend, mapping, entry, ticket, inView: visible)
        }
    }

    /// Both pixel and accessibility actions take this path. The executor still rechecks the
    /// target after contact. Never wait for verification or screen settling to show delivery.
    private func dispatch(_ cmd: WireCommand, _ command: Command, _ backend: Executor, _ mapping: Mapping?,
                          _ entry: ElementEntry<AXNode>?, _ ticket: UUID, inView: Bool = true) {
        let point = entry?.snapshot.center.map { CGPoint(x: $0.x, y: $0.y) }
            ?? command.point.flatMap { mapping?.toGlobal(Double($0.x), Double($0.y)) }.map { CGPoint(x: $0.x, y: $0.y) }
        let follows = config.flyToTargets && inView
        let judged = judgedKey(for: cmd), check = checkAfter(cmd)
        let input = DispatchWorkItem(qos: .userInitiated) { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            if case .drag = command, follows {
                backend.dragged = { [weak self] p in
                    DispatchQueue.main.async {
                        guard let self, self.generation == ticket, let o = self.overlay else { return }
                        if let by = cmd.by, o.cursors.aim(by, at: p, touching: true) { return }
                        o.model.arrive(at: p)
                    }
                }
            }
            if follows, backend.mode.postsInput, !command.isShow, let move = command.asAMove {
                backend.delivered = { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.generation == ticket, let o = self.overlay else { return }
                        if let by = cmd.by, o.cursors.receipt(by, move: move, refusal: nil) { return }
                        if move == "clicks" { o.model.triggerClickPress(at: o.model.pose.tip) }
                    }
                }
            }
            defer { backend.dragged = nil; backend.delivered = nil }
            let out = backend.inItsWindow(command, at: entry?.ref, mapping: mapping, judged: judged, by: cmd.by) {
                let result = entry.map {
                    backend.executeElement(command, node: $0.ref, expected: $0.snapshot, mapping: mapping, axOnly: cmd.ax_only == true)
                } ?? backend.execute(command, mapping: mapping)
                // Accessibility can finish without posting a single event.
                if result.ok, result.via != "noop" { backend.didDeliver() }
                return result
            }
            let verification = check(out)
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if out.ok, case .screenLayer(let op) = command, let entry, let area = out.area {
                    self.runScreenLayer(cmd, op, mapping: mapping, element: (entry.ref, area), ticket: ticket)
                    return
                }
                if inView, out.ok, command.isShow { self.show(command, by: cmd.by, mapping: mapping, outcome: out) }
                self.finishWhenSettled(cmd, out, verification: verification, ticket: ticket)
            }
        }
        let send = { [work] in work.async(execute: input) }
        if follows && !command.isShow && (point != nil || command.asAMove != nil) {
            MainActor.assumeIsolated { touch(cmd, command, at: point, then: send) }
        } else { send() }
    }

    static func extractVerifyRequests(from data: JSONValue) -> [String: AXVerifyRequest] {
        guard case .object(let root) = data,
              case .array(let cmds) = root["cmds"] else { return [:] }
        var out: [String: AXVerifyRequest] = [:]
        for item in cmds {
            guard case .object(let o) = item,
                  let cmdID = o["cmd_id"]?.string, !cmdID.isEmpty,
                  let expected = o["expected_text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !expected.isEmpty else { continue }
            let role = o["expected_role"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let timeoutMs = Int(o["verify_timeout_ms"]?.double ?? 0)
            out[cmdID] = AXVerifyRequest(
                expectedText: expected,
                expectedRole: (role?.isEmpty == false) ? role : nil,
                timeoutMs: max(0, min(timeoutMs, 15_000))
            )
        }
        return out
    }

    /// Where a check looks for the text it expects. Never in another app than the target, also when that one isn't running.
    static func checkedApp(_ target: String?, _ bound: ProcessIdentity?) -> NSRunningApplication? {
        AXSearch.app(target: target, bound: bound) ?? (target == nil ? Apps.frontmost : nil)
    }

    /// Looks for the text a step expects, once the step is done. On an AI's own desktop only there: the person may have the same app.
    func checkAfter(_ cmd: WireCommand) -> (ExecOutcome) -> AXVerificationResult? {
        guard let request = pendingVerifications.removeValue(forKey: cmd.cmd_id) else { return { _ in nil } }
        let target = config.onlyApp, bound = config.isPrivate ? capturer?.bound : nil, look = axVerifier
        let display = config.desktopID == nil ? nil : config.capture.displayID ?? kCGNullDirectDisplay
        return { [weak self] out in
            guard out.ok, let self else {
                return AXVerificationResult(verified: false, matchedText: nil, matchedRole: nil, elapsedMs: 0, nodesChecked: 0)
            }
            let its = display == nil ? Self.checkedApp(target, bound) : self.appThere(target: nil, bound: nil)
            let app = its.flatMap { self.isClosed($0.processIdentifier) ? nil : $0 }  // a password manager is closed to every AI
            let place = AXTextVerifier.Place(app: app?.processIdentifier, screen: display.map { ScreenPlaces().frame(displayID: $0) ?? .null })
            return look(request, place)
        }
    }

    func commandResult(_ cmd: WireCommand, _ out: ExecOutcome, verification: AXVerificationResult? = nil) -> CommandResult {
        var obs = out.observedJSON
        if case .object(var o) = obs {
            if !out.planned.isEmpty, config.mode == .dryRun {
                o["planned"] = .array(out.planned.prefix(12).map { .string($0.describe) })
            }
            if let v = verification {
                o["verified"] = .bool(v.verified)
                o["matched_text"] = v.matchedText.map { .string($0) } ?? .null
                o["verify_ms"] = .number(v.elapsedMs)
            }
            obs = .object(o)
        } else if let v = verification {
            obs = .object([
                "verified": .bool(v.verified),
                "matched_text": v.matchedText.map { .string($0) } ?? .null,
                "verify_ms": .number(v.elapsedMs),
            ])
        }
        return CommandResult(cmdID: cmd.cmd_id, ok: out.ok, at: out.postedAt ?? clock.now(), error: out.error, observed: obs)
    }

    /// The next step starts when this one is reported, so the wait goes here. Stop ends it at once.
    private func finishWhenSettled(_ cmd: WireCommand, _ out: ExecOutcome, verification: AXVerificationResult?, ticket: UUID) {
        let wait = out.ok ? config.settleMs : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.finish(cmd, out, verification: verification)
        }
    }

    func finish(_ cmd: WireCommand, _ out: ExecOutcome, verification: AXVerificationResult? = nil) {
        guard inFlight?.cmd_id == cmd.cmd_id else { return }  // NACKed meanwhile
        pendingVerifications.removeValue(forKey: cmd.cmd_id)
        inFlight = nil
        busy = !queue.isEmpty
        lastRanCmd = cmd.cmd_id
        heldBack = out.heldBack.map { (cmd.cmd_id, $0) }
        let res = commandResult(cmd, out, verification: verification)
        if let v = verification,
           mayTalk,
           var payload = try? JSONValue.from(CommandResults(results: [res])),
           case .object(var root) = payload,
           case .array(var arr) = root["results"],
           !arr.isEmpty,
           case .object(var first) = arr[0] {
            first["verified"] = .bool(v.verified)
            first["matched_text"] = v.matchedText.map { .string($0) } ?? .null
            first["verify_ms"] = .number(v.elapsedMs)
            arr[0] = .object(first)
            root["results"] = .array(arr)
            payload = .object(root)
            connection.send(Envelope(type: EventType.commandResults, session: sessionID, ts: clock.now(), data: payload))
        } else {
            send(EventType.commandResults, CommandResults(results: [res]))
        }
        if let said = out.axError { events.log("cmd \(cmd.cmd_id): the press by name failed with AXError \(said.rawValue)") }
        // The local note may name another app: log and show it, never send it.
        // While the model may see xdive the pill can land in a frame, so
        // it then shows the error without the name.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            if let o = overlay { o.model.showError(o.visibleToCapture ? "Blocked by another app" : note) }
        }
        if !out.ok, let action = cmd.native == nil ? CommandParser.parse(cmd.line)?.command : mapping(of: cmd.frame_seq).flatMap({ cmd.native?.command(in: $0) }), action.asAMove != nil {
            refused(cmd.by, Self.refusal(out.error))
        }
        events.commandDone(cmd, out)
        if !queue.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.pump() }
        }
    }

    // MARK: - Stop paths

    func userInput(_ d: InputArbiter.Decision) {
        switch d {
        case .ignore: return
        case .interrupt: halt(nack: .userInput)
        case .killAll:
            halt(nack: .escape)
            stopped = true
            overlay?.model.set(state: .paused, text: "Stopped")
            DispatchQueue.main.async { MainActor.assumeIsolated { ClientSession.onGlobalControlStop?() } }
        }
    }

    public func userStop() {
        stopped = true
        events.captureStopped()
        DirectPlaneRuntime.shared.revokeAllLeases(resetRound: false)
        halt(nack: .escape)
    }

    /// Cancel pending work, release held input, tell the brain.
    func halt(nack scope: NackScope?) {
        let interruptPlan = scope == .userInput && config.interruptsOnInput && planning && !takeoverPending
        planning = false
        if scope != nil || stopped { overlay?.model.dropQuestions() }
        if let overlay {
            MainActor.assumeIsolated {
                overlay.waitingForCursor[ObjectIdentifier(self)] = nil
                for case let by? in previewIDs.keys { overlay.cursors.withdraw(by) }
            }
        }
        previewIDs.removeAll()
        overlay?.model.cancelPreview()  // nothing previewed runs after a stop
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        pendingVerifications.removeAll()
        insertPending = false
        if scope == .escape {
            voice.flush()
            beQuiet()
            _ = overlay?.screenLayer.escapeLeaves()
            takeMarksOff()
        }
        inFlight = nil
        busy = false
        generation = UUID()
        let released = work.sync {
            simulation.releaseAll()
            executor.forgetWindows()
            return executor.releaseAll()
        }
        guard let scope else { return }
        if interruptPlan || !ids.isEmpty || scope == .escape || !released.isEmpty {
            if scope == .userInput { takeoverPending = true }
            send(EventType.inputNack, InputNack(scope: scope, cmdIDs: ids, released: released))
            events.log("nack \(scope.rawValue) cmds=\(ids) released=\(released)")
        }
    }

    /// Release held keys and buttons if the process dies with them down.
    func installCrashRelease() {
        ClientSession.current = self
        atexit { ClientSession.current?.executor.releaseAll() }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                ClientSession.current?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    /// The owner's session, set when the brain verifies it. Room frames go out on it (see sendRoomFrame).
    public nonisolated(unsafe) static weak var current: ClientSession?
}
