import AppKit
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
    /// Private mode with a target app: frames, element tables, AX answers and
    /// the reported frontmost app stay limited to that app.
    public var isPrivate: Bool { captureMode.guardsFrames(targetApp: targetApp) }
    public var captureEnabled = true
    /// Without an overlay (xdive-client), confirmations are answered by this policy.
    public var autoConfirm: Bool? = nil
    public var staleMs: Double = 1500
    /// The companion flies to each pointer or element action. It flies
    /// alongside the action: the action never waits for it to land.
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
    /// Spoken `say` lines (Settings > Voice). nil = silent (xdive-client default).
    public var speech: SpeechSettings?
    /// The OpenAI key for the optional cloud voice, read only when it is picked.
    public var speechKey: () -> String? = { nil }
    /// Push to talk's last speech path (OnDeviceSpeech.swift): nil = none
    /// (xdive-client). The app passes Apple's on-device recognizer.
    public var onDeviceSpeech: OnDeviceRecognizer?
    /// The language Apple's on-device speech listens for.
    public var speechLocale: Locale = .current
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
    /// The agents connected to the brain over MCP (sent on connect and whenever the list changes).
    public var agents: ([AgentSeen]) -> Void = { _ in }
    /// The actor rows as they are now (sent on connect and whenever one changes).
    public var actors: ([ActorSeen]) -> Void = { _ in }
    /// Canonical screen-layer placed items (persistent on-screen text, badges, cards).
    public var placed: ([PlacedItem]) -> Void = { _ in }
    public var task: (TaskUpdated) -> Void = { _ in }
    public var watchLink: (WatchLink) -> Void = { _ in }
    public var clock: (ClockReport) -> Void = { _ in }
    public var say: (String) -> Void = { _ in }
    public var error: (ErrorEvent) -> Void = { _ in }
    public var commandDone: (WireCommand, ExecOutcome) -> Void = { _, _ in }
    public var safety: (SafetyEvent, Bool) -> Void = { _, _ in }  // (event, finished)
    public var frame: (CapturedFrame) -> Void = { _ in }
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
    /// Runs dry-run commands. Internal so tests can read what it recorded.
    let simulation = Executor(mode: .dryRun)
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
    public var axVerifier: ((AXVerifyRequest) -> AXVerificationResult)?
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
    /// Frames, audio and the app's events go out only while the mic is open (R146: paused sends no frame).
    var mayTalk: Bool { !micPaused && mayReach }
    /// The brain's mic state (mic.state). Paused: no frame or audio leaves this client, and the brain hears nothing.
    public private(set) var micPaused = false
    /// Called with the mic state whenever it changes (true: paused).
    public var onMicState: ((Bool) -> Void)?
    /// The resume phrases the brain sent (mic.state); the app listens on this device for them while paused.
    var micResumePhrases: [String] = []
    let spotter = ResumeSpotter()

    /// Pause (true) or resume (false) the mic. Applied here at once, so no frame leaves while the brain answers.
    public func setMicPaused(_ paused: Bool) {
        applyMicPaused(paused)
        send(EventType.micSet, MicState(state: paused ? "paused" : "open", how: "app"), whilePaused: true)
    }

    /// Paused: the local resume spotter listens (no frame leaves). Resumed: it stops.
    func applyMicPaused(_ paused: Bool) {
        micPaused = paused
        onMicState?(paused)
        if paused {
            spotter.onMatch = { [weak self] in self?.setMicPaused(false) }
            spotter.start(phrases: micResumePhrases)
        } else {
            spotter.stop()
        }
    }

    /// Speaks `say` lines; nil = silent. Replaceable (tests use a fake).
    public var speaker: SpeechEngine?
    /// The brain speaks `say` lines itself (session.created `speaks`): `speaker` stays silent for them.
    public private(set) var brainSpeaks = false

    /// For a mark at a point: the window under it and the password fields of
    /// the app to check (frames only). Tests replace it so they never read the real screen.
    public var drawLookup: (_ at: CGPoint, _ pid: pid_t?, _ window: Bool) -> (window: (id: UInt32, origin: CGPoint, pid: pid_t)?, fields: [CGRect]) = { p, pid, window in
        let win = window ? ScreenLayerHostController.window(at: p) : nil
        let owner = pid ?? win?.pid
        return (win, owner.map { SecureFields.rects(pid: $0) } ?? [])
    }

    public init(config: SessionConfig, overlay: OverlayController? = nil) {
        self.config = config
        confirmCountdown = config.confirmCountdown
        speakLive = config.speakLive
        self.overlay = overlay
        executor = Executor(mode: config.mode, targetApp: config.targetApp, clock: clock)
        executor.restrictClicksToTarget = config.captureMode.restrictsClicks(targetApp: config.targetApp)
        simulation.targetApp = config.targetApp  // element commands check the target even in dry-run
        connection = BrainConnection(url: config.brainURL)
        history = FrameHistory(staleMs: config.staleMs)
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
        if let s = config.speech { setSpeech(s, key: config.speechKey) }
    }

    /// Swap the voice (Settings > Voice changed): stops the old one first.
    public func setSpeech(_ settings: SpeechSettings?, key: () -> String?) {
        speaker?.stop()
        speaker = settings.flatMap { Speech.make($0, openAIKey: key) }
        if let cloud = speaker as? OpenAISpeech {
            cloud.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
        if let server = speaker as? VoiceServerSpeech {
            server.onError = { [weak self] m in DispatchQueue.main.async { self?.events.log(m) } }
        }
    }

    /// Silence now (talk shortcut, Esc). Queued lines are dropped too.
    public func stopSpeaking() { speaker?.stop() }

    /// One Esc: stop talking, exit interactive screen-layer mode if active, and wipe marks.
    /// Esc twice still stops everything.
    func escapePressed() {
        stopSpeaking()
        overlay?.model.clearInk()
        if overlay?.screenLayer.isInteractive == true {
            overlay?.screenLayer.setInteractive(false)
        }
        overlay?.screenLayer.clear(byUser: true)
        if let marks = overlay?.marks {
            DispatchQueue.main.async { MainActor.assumeIsolated { marks.clearAll() } }
        }
    }

    /// What this client tells the brain it can do.
    var capabilities: [String] {
        var c = Xdive.capabilities
        if overlay != nil {
            c.append("draw")
            if config.drawingsVisible && config.captureMode == .screen && !config.isPrivate { c.append("draw.visible") }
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
            t.onEscape = { [weak self] in
                DispatchQueue.main.async { self?.escapePressed() }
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
        overlay?.screenLayer.onEvent = { [weak self] e in
            guard let self, !self.stopped else { return }
            self.send(EventType.drawEvent, e)
        }
        installCrashRelease()
    }

    private var virtualDisplays: [String: VirtualDisplayHandle] = [:]
    private var activeVirtualDisplayID: CGDirectDisplayID?
    private var activeVirtualActorID: String?

    public func close() {
        stopped = true
        connection.onEvent = nil
        connection.onOpen = nil
        connection.onClose = nil
        halt(nack: nil)
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        capturing = true  // no more retries
        capturer?.stop()
        detachAllVirtualDisplays()
        // Electron apps and browsers asked for their accessibility tree go
        // back as they were: here, not on a capture restart inside the session.
        if capturer != nil { SecureFieldMask.restoreManualAccessibility() }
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
    public static let noAnswer = "The brain did not answer in time, so nothing was sent to it."

    /// session.created arrived. The brain the app started must prove it holds
    /// the owner token first; anything else listening on its port gets no
    /// frame, no state and no input.
    func created(_ c: SessionCreated) -> Bool {
        if let expected = expectedBrainProof {
            guard let proof = c.owner_proof, BrainLaunch.proofsMatch(proof, expected) else {
                events.log("brain did not prove it is the one this app started; closing")
                overlay?.model.showError("Another program answered as the brain")
                events.disconnected(Self.unverifiedBrain)
                close()
                return false
            }
        }
        brainVerified = true
        ClientSession.current = self
        if config.captureEnabled {
            startCapture()
        } else if config.blankFrames {
            startBlankFrames()
        }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.publishState() }
        return true
    }

    public static let unverifiedBrain = "Another program is answering on the brain's port and could not prove it is the brain xdive started. Nothing was sent to it."

    /// A capturer for this session. A restart (Private mode retry) continues
    /// the numbering: the brain refuses a frame whose seq is not above the
    /// last one it has.
    func newCapturer() -> ScreenCapturer {
        let c = ScreenCapturer(options: configCapture(), clock: clock) { [weak self] f in
            DispatchQueue.main.async {
                self?.noteScreenFrame()
                self?.sendFrame(f)
            }
        }
        c.seq = max(c.seq, lastFrameSeq)
        return c
    }

    func startCapture() {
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
        capturing = false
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
        guard config.isPrivate, appObservers.isEmpty else { return }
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
        ]
    }

    func configCapture() -> CaptureOptions {
        var o = config.capture
        o.targetApp = config.targetApp
        o.mode = config.captureMode
        if let vdid = activeVirtualDisplayID {
            o.displayID = vdid
        } else if o.mode == .screen, let d = Displays.containing(Displays.pointer) {
            // Screen mode: the display the user is working on (the pointer's).
            o.displayID = d.id
        }
        return o
    }

    private func detachAllVirtualDisplays() {
        let all = Array(virtualDisplays.values)
        virtualDisplays.removeAll()
        activeVirtualDisplayID = nil
        activeVirtualActorID = nil
        for h in all {
            CoreGraphicsVirtualDisplayBackend.shared.destroyDisplay(h)
        }
    }

    /// Poll `CGDisplayBounds` after creating a virtual display so CoreGraphics has time to publish non-zero bounds.
    /// Polls every 50ms up to 1.5s by default until `bounds.width >= 100`.
    /// IMPORTANT (macOS 26.x / SkyLight): When called on the main thread inside an active AppKit `NSApplication`,
    /// blocking with `usleep()` freezes the main `CFRunLoop`, preventing CoreGraphics from processing WindowServer's
    /// display-reconfiguration Mach notification and leaving `CGDisplayBounds(displayID)` stuck at `0×0`.
    /// Pumping `CFRunLoopRunInMode(.defaultMode, ...)` allows SkyLight to refresh its display table immediately.
    static func waitForDisplayBounds(
        displayID: CGDirectDisplayID,
        maxWaitSeconds: Double = 1.5,
        pollIntervalUs: useconds_t = 50_000,
        boundsProvider: (CGDirectDisplayID) -> CGRect = { CGDisplayBounds($0) }
    ) -> CGRect {
        var bounds = boundsProvider(displayID)
        if bounds.width >= 100 { return bounds }
        let intervalSec = Double(max(1, pollIntervalUs)) / 1_000_000.0
        let attempts = max(1, Int((maxWaitSeconds * 1_000_000.0) / Double(max(1, pollIntervalUs))))
        for _ in 0..<attempts {
            if Thread.isMainThread {
                CFRunLoopRunInMode(.defaultMode, intervalSec, false)
            } else {
                usleep(pollIntervalUs)
            }
            bounds = boundsProvider(displayID)
            if bounds.width >= 100 { break }
        }
        return bounds
    }

    /// Non-blocking main-queue poll waiting for CoreGraphics/SkyLight to publish non-zero bounds
    /// for a freshly created `CGVirtualDisplay` without freezing the main `CFRunLoop`.
    private func waitForDisplayBoundsAsync(
        displayID: CGDirectDisplayID,
        deadline: DispatchTime,
        pollIntervalMs: Int = 25,
        completion: @escaping (CGRect) -> Void
    ) {
        let bounds = CGDisplayBounds(displayID)
        if bounds.width >= 100 || DispatchTime.now() >= deadline {
            completion(bounds)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(pollIntervalMs)) { [weak self] in
            guard let self else { return }
            self.waitForDisplayBoundsAsync(
                displayID: displayID,
                deadline: deadline,
                pollIntervalMs: pollIntervalMs,
                completion: completion
            )
        }
    }

    private func restartCaptureIfNeeded() {
        guard config.captureEnabled else { return }
        lastCaptureFailure = nil
        appObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        appObservers.removeAll()
        capturer?.stop()
        capturer = nil
        capturing = false
        startCapture()
    }

    /// Target window frame on a virtual display: inset 32pt below the top menu bar so macOS never clamps/rejects
    /// the AX move back onto Display 1.
    static func virtualDisplayWindowFrame(for bounds: CGRect, menuBarInset: CGFloat = 32) -> CGRect {
        let inset = max(0, menuBarInset)
        let origin = CGPoint(x: bounds.origin.x, y: bounds.origin.y + inset)
        let size = CGSize(
            width: max(640, bounds.width),
            height: max(480, bounds.height - inset)
        )
        return CGRect(origin: origin, size: size)
    }

    /// Score an AXMenuItem as a candidate for creating a new normal window without activating the app.
    /// Returns 0 for non-matches (including Private/Incognito/Tab/Profile items).
    static func newWindowMenuItemPriority(
        title: String,
        cmdChar: String?,
        cmdModifiers: Int?,
        topMenuTitle: String
    ) -> Int {
        let norm = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let menuNorm = topMenuTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let excluded = ["incognito", "private", "guest", "ephemeral", "inprivate", "tor", "tab", "profile"]
        if excluded.contains(where: { norm.contains($0) }) {
            return 0
        }

        if norm == "new window" {
            return (menuNorm == "file" || menuNorm == "shell") ? 100 : 90
        }
        if norm.hasPrefix("new ") && norm.hasSuffix(" window") {
            return (menuNorm == "file" || menuNorm == "shell") ? 80 : 70
        }
        if (menuNorm == "file" || menuNorm == "shell"),
           let ch = cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines),
           ch.caseInsensitiveCompare("n") == .orderedSame,
           (cmdModifiers ?? 0) == 0,
           norm.hasPrefix("new") {
            return 60
        }
        return 0
    }

    /// Trigger `File -> New Window` (or equivalent) via AXMenuBar `AXPress` without activating the app or stealing focus.
    /// Chromium/Dia and many AppKit apps ignore background `Cmd+N` CGEvents when inactive, but honor AXMenuItem `AXPress`.
    @discardableResult
    static func triggerNewWindowViaMenuBar(pid: pid_t) -> Bool {
        let app = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(app.element, 0.5)
        guard let menuBar = app.node(kAXMenuBarAttribute) else { return false }

        let preferredMenus: Set<String> = ["file", "shell", "window"]
        let orderedTopItems = menuBar.children.sorted { a, b in
            let aPref = preferredMenus.contains(a.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let bPref = preferredMenus.contains(b.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            return aPref && !bPref
        }

        var bestMatch: (node: AXNode, priority: Int)?
        for topItem in orderedTopItems {
            let topTitle = topItem.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if topTitle.isEmpty || topTitle == "apple" || topTitle == "help" { continue }
            for menu in topItem.children where menu.role == "AXMenu" {
                for item in menu.children where item.role == "AXMenuItem" && item.enabled {
                    let priority = Self.newWindowMenuItemPriority(
                        title: item.title,
                        cmdChar: item.string(kAXMenuItemCmdCharAttribute),
                        cmdModifiers: (item.attr(kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue,
                        topMenuTitle: topTitle
                    )
                    guard priority > 0 else { continue }
                    if bestMatch == nil || priority > bestMatch!.priority {
                        bestMatch = (item, priority)
                    }
                }
            }
            if let best = bestMatch, best.priority >= 100 { break }
        }

        guard let target = bestMatch?.node else { return false }
        return target.perform(kAXPressAction)
    }

    /// Move one window of `appName` onto `displayID` via AXUIElement without activating the app or stealing focus.
    /// When `createNewWindow` is true, tries AXMenuBar `File -> New Window` (`AXPress`) first (works on Chromium/Dia/Safari/Finder
    /// while inactive), then falls back to posting background Cmd+N to the app's PID so the user's active window stays untouched.
    private func placeWindowOnDisplay(
        appName: String,
        displayID: CGDirectDisplayID,
        displayBounds: CGRect? = nil,
        createNewWindow: Bool
    ) -> Bool {
        guard let running = Apps.find(appName) else { return false }
        let pid = running.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)

        func currentWindows() -> [AXUIElement] {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
                  let list = ref as? [AXUIElement] else { return [] }
            return list
        }

        let before = currentWindows()
        let beforeCount = before.count
        var targetWin: AXUIElement?

        func waitForNewWindow(attempts: Int, intervalUs: useconds_t) -> AXUIElement? {
            for _ in 0..<attempts {
                usleep(intervalUs)
                let after = currentWindows()
                if after.count > beforeCount {
                    return after.first { w in !before.contains { CFEqual($0, w) } } ?? after.first
                }
            }
            return nil
        }

        if createNewWindow {
            // 1. Prefer AXMenuBar `File -> New Window` (`AXPress`) — works cleanly on Chromium/Dia/Safari/Finder without focus steal.
            if Self.triggerNewWindowViaMenuBar(pid: pid) {
                targetWin = waitForNewWindow(attempts: 15, intervalUs: 80_000)
            }
            // 2. Fallback: send background Cmd+N directly to the app's PID (no activation, no focus steal).
            if targetWin == nil,
               let down = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
                up.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
                down.postToPid(pid)
                usleep(20_000)
                up.postToPid(pid)
                targetWin = waitForNewWindow(attempts: 12, intervalUs: 80_000)
            }
        }
        if targetWin == nil {
            targetWin = currentWindows().first
        }
        guard let win = targetWin else { return false }

        let bounds = (displayBounds.flatMap { $0.width >= 100 ? $0 : nil }) ?? CGDisplayBounds(displayID)
        let targetFrame = Self.virtualDisplayWindowFrame(for: bounds)
        var origin = targetFrame.origin
        var size = targetFrame.size
        var ok = false
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            if AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal) == .success {
                ok = true
            }
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
        }
        // Re-apply position after resizing in case macOS clamped the window while it still had its previous dimensions.
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            if AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal) == .success {
                ok = true
            }
        }
        return ok
    }

    func applySessionConfigure(_ c: SessionConfigure) {
        // Drive moves the real pointer: only the person's own setting allows it, never a message.
        if let modeRaw = c.mode, let newMode = InputMode(rawValue: modeRaw), newMode != .drive || config.driveConsent {
            config.mode = newMode
            executor.mode = newMode
        }
        var captureNeedsRestart = false
        let actorID = (c.actor_id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "default"

        if c.detach_virtual == true {
            if let existing = virtualDisplays.removeValue(forKey: actorID) {
                CoreGraphicsVirtualDisplayBackend.shared.destroyDisplay(existing)
            }
            if activeVirtualActorID == actorID || virtualDisplays.isEmpty {
                activeVirtualDisplayID = nil
                activeVirtualActorID = nil
                config.capture.displayID = CGMainDisplayID()
                captureNeedsRestart = true
            }
            send(EventType.sessionSurface, SessionSurfaceReport(
                actor_id: actorID,
                surface: "screen",
                display_id: CGMainDisplayID(),
                x: 0,
                y: 0,
                width: Double(CGDisplayBounds(CGMainDisplayID()).width),
                height: Double(CGDisplayBounds(CGMainDisplayID()).height),
                available: CoreGraphicsVirtualDisplayBackend.shared.isAvailable
            ))
        } else if c.surface == "virtual_display" {
            let backend = CoreGraphicsVirtualDisplayBackend.shared
            var handle = virtualDisplays[actorID]
            if handle == nil || handle?.isActive != true {
                let w = UInt32(max(800, min(3840, c.virtual_width ?? 1280)))
                let h = UInt32(max(600, min(2160, c.virtual_height ?? 800)))
                let spec = VirtualDisplaySpec(
                    name: "xdive · \(actorID)",
                    width: w,
                    height: h,
                    refreshRate: 60.0,
                    hiDPI: false,
                    serialNumber: VirtualDisplaySpec.deterministicSerial(for: actorID)
                )
                handle = backend.createDisplay(actorID: actorID, spec: spec, onTerminated: { [weak self] in
                    DispatchQueue.main.async {
                        self?.virtualDisplays.removeValue(forKey: actorID)
                        if self?.activeVirtualActorID == actorID {
                            self?.activeVirtualDisplayID = nil
                            self?.activeVirtualActorID = nil
                        }
                    }
                })
                if let handle {
                    virtualDisplays[actorID] = handle
                }
            }
            if let handle {
                let deadline = DispatchTime.now() + .milliseconds(1500)
                waitForDisplayBoundsAsync(displayID: handle.displayID, deadline: deadline) { [weak self] rawBounds in
                    guard let self else { return }
                    guard self.virtualDisplays[actorID]?.displayID == handle.displayID, handle.isActive else {
                        return
                    }
                    var bounds = rawBounds
                    if bounds.width < 100, let screen = Displays.screen(for: handle.displayID) {
                        let mainH = CGDisplayBounds(CGMainDisplayID()).height
                        bounds = CGRect(
                            x: screen.frame.origin.x,
                            y: mainH - screen.frame.origin.y - screen.frame.height,
                            width: screen.frame.width,
                            height: screen.frame.height
                        )
                    }
                    self.activeVirtualDisplayID = handle.displayID
                    self.activeVirtualActorID = actorID
                    self.config.capture.displayID = handle.displayID
                    var placedOK: Bool? = nil
                    if let appToPlace = c.place_app_on_virtual?.trimmingCharacters(in: .whitespacesAndNewlines), !appToPlace.isEmpty {
                        placedOK = self.placeWindowOnDisplay(
                            appName: appToPlace,
                            displayID: handle.displayID,
                            displayBounds: bounds,
                            createNewWindow: c.create_new_window == true
                        )
                        self.config.targetApp = appToPlace
                        self.config.captureMode = .screen
                    } else {
                        self.config.targetApp = c.target_app
                        self.config.captureMode = .screen
                    }
                    self.executor.targetApp = self.config.targetApp
                    self.executor.restrictClicksToTarget = self.config.captureMode.restrictsClicks(targetApp: self.config.targetApp)
                    self.simulation.targetApp = self.config.targetApp
                    self.restartCaptureIfNeeded()
                    self.send(EventType.sessionSurface, SessionSurfaceReport(
                        actor_id: actorID,
                        surface: "virtual_display",
                        display_id: handle.displayID,
                        x: Double(bounds.origin.x),
                        y: Double(bounds.origin.y),
                        width: Double(bounds.width),
                        height: Double(bounds.height),
                        available: true,
                        placed_app: c.place_app_on_virtual,
                        placed_ok: placedOK
                    ))
                }
                return
            } else {
                send(EventType.sessionSurface, SessionSurfaceReport(
                    actor_id: actorID,
                    surface: "virtual_display",
                    display_id: 0,
                    x: 0,
                    y: 0,
                    width: 0,
                    height: 0,
                    available: backend.isAvailable,
                    error: backend.isAvailable ? "virtual_display_create_failed" : "virtual_display_unavailable"
                ))
            }
        }

        if c.clear_target_app == true {
            if config.targetApp != nil || config.captureMode != .screen || activeVirtualDisplayID != nil {
                captureNeedsRestart = true
            }
            activeVirtualDisplayID = nil
            activeVirtualActorID = nil
            config.capture.displayID = CGMainDisplayID()
            config.targetApp = nil
            config.captureMode = .screen
        } else if c.surface != "virtual_display",
                  let appName = c.target_app?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            let nextMode: CaptureMode = (c.capture_mode == "screen") ? .screen : .app
            if config.targetApp != appName || config.captureMode != nextMode {
                captureNeedsRestart = true
            }
            config.targetApp = appName
            config.captureMode = nextMode
        } else if c.surface != "virtual_display",
                  let cm = c.capture_mode, let parsed = CaptureMode(rawValue: cm), parsed != config.captureMode {
            config.captureMode = parsed
            captureNeedsRestart = true
        }
        executor.targetApp = config.targetApp
        executor.restrictClicksToTarget = config.captureMode.restrictsClicks(targetApp: config.targetApp)
        simulation.targetApp = config.targetApp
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

    /// `whilePaused`: the mic state itself, which must still go out to resume.
    func send<T: Encodable>(_ type: String, _ payload: T, whilePaused: Bool = false) {
        guard whilePaused ? mayReach : mayTalk, let data = try? JSONValue.from(payload) else { return }
        connection.send(Envelope(type: type, session: sessionID, ts: clock.now(), data: data))
    }

    public func resumeInput() {
        stopped = false
        tap?.resetKillSwitch()
    }

    /// `replay: true` (History's replay) asks the brain to start it as a
    /// model task: the title may be model text, so it is never remembered.
    public func sendText(_ text: String, replay: Bool = false) {
        resumeInput()
        send(EventType.inputTextAppend, InputTextAppend(text: text, replay: replay ? true : nil))
    }

    /// Receives each room.message.out on the main actor, in the order the daemon sent them.
    public static var roomMessageOut: (@MainActor (RoomMessageOutData) -> Void)?
    /// A friend's cursor (room.cursor.show), and a friend's cursors leaving (room.cursor.forget: room, whose).
    public static var roomCursorShow: (@MainActor (RoomCursorFrame) -> Void)?
    public static var roomCursorForget: (@MainActor (_ roomID: String, _ whose: String) -> Void)?

    /// The room.cursor.show body as a RoomCursorFrame; nil when a field is missing or wrong.
    static func roomCursorFrame(_ value: JSONValue) -> RoomCursorFrame? {
        guard let data = try? JSONEncoder().encode(value),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return RoomCursorFrame(dict)
    }

    /// The owner's own item on the shared screen (room.item.local). The daemon seals it for the friends.
    public func sendRoomItem(_ body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        send(EventType.roomItemLocal, value, whilePaused: true)
    }

    /// Room frames (room.message.in, room.person.left) on this web socket. They go out while the mic is paused:
    /// pausing sets only `micPaused` (applyMicPaused), never `brainVerified`, so `mayReach` stays true.
    public func sendRoomFrame(_ frame: RoomFrame) {
        switch frame {
        case let .messageIn(roomID, fromActor, payload):
            send(EventType.roomMessageIn, RoomMessageInData(room_id: roomID, from_actor: fromActor, payload: payload), whilePaused: true)
        case let .personLeft(roomID, actorID, removed):
            send(EventType.roomPersonLeft, RoomPersonLeftData(room_id: roomID, actor_id: actorID, removed: removed), whilePaused: true)
        }
    }

    public func sendAudio(_ chunk: Data, seq: UInt32) {
        if micPaused { spotter.feed(chunk); return }  // paused: on this device only, never to the brain
        guard mayTalk else { return }
        talk.keep(chunk)
        connection.send(media: MediaFrame(kind: .pcm16, ts: clock.now(), seq: seq, payload: chunk))
    }

    /// This push to talk's audio, kept on this Mac only for the on-device
    /// fallback; replaced by the next push to talk. The microphone's thread
    /// appends while the main thread starts, ends and takes it: one lock.
    final class TalkAudio: @unchecked Sendable {
        private let lock = NSLock()
        private var pcm = Data()
        private var keeping = false

        func begin(keeping on: Bool) { lock.withLock { pcm = Data(); keeping = on } }
        func end() { lock.withLock { keeping = false } }
        func keep(_ chunk: Data) {
            lock.withLock {
                if keeping, pcm.count + chunk.count <= SpeechFallback.maxBytes { pcm.append(chunk) }
            }
        }
        /// The recording, emptied: used once.
        func take() -> Data { lock.withLock { defer { pcm = Data() }; return pcm } }
        var copy: Data { lock.withLock { pcm } }
    }

    let talk = TalkAudio()
    /// The kept recording (tests).
    var talkPCM: Data { talk.copy }
    var saidOnDeviceNotice = false

    /// The brain could not transcribe this recording (`speech_fallback`):
    /// Apple's on-device speech tries the copy kept on this Mac. The text goes
    /// to the brain like a typed request; when nothing on this Mac can
    /// transcribe it, the brain's message (which says what to set up) shows.
    func transcribeOnDevice(_ pcm: Data, after e: ErrorEvent) async {
        let recognizer = config.onDeviceSpeech
        let locale = config.speechLocale
        let choice = await SpeechFallback.choose(brainAsked: e.speech_fallback == true, recognizer: recognizer,
                                                 locale: locale, hasAudio: !pcm.isEmpty)
        var text: String?
        if choice == .appleOnDevice, let recognizer {
            text = try? await recognizer.transcribe(pcm, locale: locale)
        }
        let heard = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        await MainActor.run { self.finishOnDevice(heard, after: e) }
    }

    func finishOnDevice(_ text: String, after e: ErrorEvent) {
        guard !text.isEmpty else {
            overlay?.model.showError(CompanionNotice.error(code: e.code, message: e.message).short)
            events.error(e)
            return
        }
        events.log("push to talk: transcribed with Apple's on-device speech (\(e.message))")
        if saidOnDeviceNotice {
            overlay?.model.transcript(text)
        } else {
            saidOnDeviceNotice = true
            overlay?.model.say(SpeechFallback.notice)
        }
        resumeInput()
        send(EventType.inputTextAppend, InputTextAppend(text: text, spoken: true))
    }

    /// Push to talk pressed (not Live, which streams continuously).
    public func beginTalk() {
        talk.begin(keeping: config.onDeviceSpeech != nil)
    }

    /// Push to talk released. Carries the pointer at that moment, so a spoken
    /// "click" (an instant command) lands where the user points. Typed text
    /// carries none: the pointer is then on the popover, not on the app.
    public func endAudio() {
        talk.end()
        let p = Displays.pointer
        send(EventType.inputAudioEnd, ["pointer": ClientState.Point(x: Double(p.x).rounded(), y: Double(p.y).rounded())])
    }

    public func taskAction(_ type: String, id: String) { send(type, ["task_id": id]) }

    /// Name an agent from `events.agents` ("": back to its own name); saying the name reaches it.
    public func nameAgent(id: String, name: String) {
        send(EventType.agentName, AgentName(id: id, name: name.prefixScalars(64)))  // the brain refuses longer
    }

    /// Planner context from the local memory (pass `clear: true` to clear it on the brain).
    public func setMemory(_ text: String, clear: Bool = false) {
        var payload: [String: JSONValue] = [
            "text": .string(text.prefixScalars(WireLimits.memoryChars)),  // the brain refuses longer
        ]
        if clear {
            payload["clear"] = .bool(true)
        }
        send(EventType.memorySet, payload)
    }

    /// The voice each agent's `say` lines are spoken in, by the name the agent
    /// goes by ("xdive" = the planner): voice row ids from session.created
    /// `voices`. Replaces the last map; [:] clears it.
    public func setVoices(_ agents: [String: String]) {
        send(EventType.voicesSet, ["agents": agents])
    }

    /// Rename a seat and/or give it another voice (seats.set). Only the parts given are changed.
    public func setSeat(_ key: String, name: String? = nil, voice: String? = nil) {
        var body: [String: String] = ["key": key]
        if let name { body["name"] = name }
        if let voice { body["voice"] = voice }
        send(EventType.seatsSet, body)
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

    /// Set while an Insert waits for its `type` line (the brain refuses an
    /// Insert while anything else runs, so the next `type` is the Insert's).
    var insertPending = false

    /// Tests replace this; the app asks macOS which app is frontmost.
    var targetFrontmostCheck: (() -> Bool)?

    func targetFrontmost() -> Bool {
        if let check = targetFrontmostCheck { return check() }
        guard let t = config.targetApp, let pid = Apps.find(t)?.processIdentifier else { return false }
        return Apps.frontmost?.processIdentifier == pid
    }

    /// Private mode: Insert types only into the shared app. Background mode
    /// already types into that app's process alone; Drive types into the
    /// frontmost app, so there the shared app must be frontmost. Nil = allowed.
    static func insertRefusal(mode: InputMode, targetApp: String?, targetFrontmost: Bool) -> String? {
        guard let app = targetApp, !app.isEmpty, mode == .drive, !targetFrontmost else { return nil }
        return "off_target_app: Private mode inserts only into \(app); switch to it and try again"
    }

    /// Start the always-on live session (voice + screen). Audio then goes to
    /// the live model continuously via `sendAudio`; no `endAudio` needed.
    public func startLive(provider: String? = nil) {
        stopped = false
        tap?.resetKillSwitch()
        send(EventType.liveStart, LiveStart(provider: provider, speak: speakLive))
    }

    public func stopLive() {
        send(EventType.liveStop, [String: String]())
        voice.flush()
    }

    /// Answers `ax.query`: the things in the program it names, else in the session's target app, else on the whole screen (always
    /// for "*"). In Private mode only ever the process the capture is bound to. The things are numbered and kept, so a command can
    /// name a number later. Without permission to read names, it says so and lists nothing.
    func answerAX(_ q: AXQuery) {
        let target = config.isPrivate ? config.targetApp : q.app == "*" ? nil : q.app ?? config.targetApp
        let bound = config.isPrivate ? capturer?.bound : nil
        let mapping = latest ?? Displays.mapping(for: Self.mainDisplay)
        let pointer = axPointer(on: mapping)
        let trusted = axTrusted
        let t0 = Date()
        axWork.async { [weak self] in
            var reply = AXResult(queryID: q.query_id, app: nil, elements: [], frame: [mapping.shotW, mapping.shotH], pointer: pointer)
            var part: AXSearch.ScreenPart?
            if !trusted() {
                reply.error = "accessibility_off"
            } else if let target {
                let app = AXSearch.app(target: target, bound: bound)
                reply.app = app?.localizedName ?? target
                if let app {
                    part = AXSearch.collect(of: app, mapping: mapping, limit: 600, maxNodes: 4000, until: Date().addingTimeInterval(1.0))
                    reply.windows = AXSearch.windowRects(of: app, mapping: mapping)
                }
            } else {
                let whole = AXSearch.screen(mapping: mapping)
                part = (elements: whole.elements, truncated: whole.truncated)
                reply.windows = whole.windows
            }
            let entries = (part?.elements ?? []).map { item in
                ElementEntry(info: item.info, actionable: ElementReader.actionable.contains(item.info.role), snapshot: item.snapshot, ref: item.node)
            }
            let (numbered, cut) = ElementOrdering.numbered(entries, limit: AXSearch.listed)
            reply.elements = numbered.map(\.info)
            reply.truncated = (part?.truncated ?? false) || cut ? true : nil
            let listed = part != nil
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

    /// The main display, for a read before any picture exists: its shape only, no pixels. With no active display (screen locked
    /// and asleep, or a headless machine) it takes a fixed 1440 x 900 point shape instead.
    static var mainDisplay: DisplayGeometry {
        Displays.all().first ?? DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 1440, heightPt: 900, scale: 2)
    }

    var blankTimer: Timer?

    /// Gray frames shaped like the main display (no pixels from the screen).
    func startBlankFrames() {
        let display = Self.mainDisplay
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
        lastCaptureFailure = nil
        lastFrameSeq = max(lastFrameSeq, f.seq)
        // A frame goes out: whatever held frames before (even a capture that
        // was restarted while holding) is over.
        if framesHeld != nil { heldFrames(nil, since: 0) }
        connection.send(media: MediaFrame(kind: .jpeg, ts: f.ts, seq: f.seq, payload: f.jpeg))
        send(EventType.mediaFrameMeta, f.meta)
        history.record(seq: f.seq, ts: f.ts, changedRect: f.changedRect)
        frames[f.seq] = f.mapping
        if frames.count > 64, let oldest = frames.keys.min() { frames[oldest] = nil }
        latest = f.mapping
        events.frame(f)
        refreshElements(seq: f.seq, mapping: f.mapping)
    }

    // MARK: element tables (ax.elements)

    var tables = ElementTableStore<AXNode>()
    /// Whether xDive may read names on screen. A seam for tests, like `drawLookup`.
    var axTrusted: () -> Bool = { AXPermission.trusted }
    var lastTable: (id: String, entries: [ElementEntry<AXNode>], size: [Int])?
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
            let app = AXSearch.app(target: target, bound: bound)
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
        if let last = lastTable, last.size == size, ElementOrdering.sameTable(last.entries, entries) {
            send(EventType.axElements, AXElements(table: last.id, frameSeq: seq, frame: size, elements: nil, unchanged: true))
            return
        }
        let id = tables.add(entries)
        lastTable = (id, entries, size)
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
    /// `CGPreflightScreenCaptureAccess()` says it does not.
    public private(set) var lastScreenFrameAt: Date?

    /// Called on the main queue for every captured screen frame.
    public func noteScreenFrame(at date: Date = Date()) {
        lastScreenFrameAt = date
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
    /// to the Rust daemon so `echo-suppression.json` selects the exact matching policy row.
    public func updateVqeBackend(_ backend: String) {
        let trimmed = backend.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != config.vqeBackend else { return }
        config.vqeBackend = trimmed
        guard mayTalk else { return }
        lastState = nil
        publishState(force: true)
    }

    func publishState(force: Bool = false) {
        guard mayTalk else { return }
        let front = Apps.frontmost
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
            let app = AXSearch.app(target: config.targetApp, bound: capturer?.bound)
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
            frontPID: front?.processIdentifier, keysPID: executor.targetPID(at: nil))
        s.frames_held = framesHeld?.why.rawValue
        s.frames_held_since = framesHeld?.since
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

    func handle(_ env: Envelope) {
        // Before the brain is verified only session.created counts: no
        // command, AX query or confirmation from it runs.
        guard mayReach || env.type == EventType.sessionCreated else { return }
        switch env.type {
        case EventType.micState:
            if let m = try? env.payload(MicState.self) {
                micResumePhrases = m.resume_phrases ?? micResumePhrases
                // Every new session starts "open" at the service; that never undoes a pause made here.
                if m.state == "paused" || m.how != "session.create" { applyMicPaused(m.state == "paused") }
            }
        case EventType.sessionCreated:
            guard !brainVerified else { return }  // one per session
            if let c = try? env.payload(SessionCreated.self), created(c) {
                sessionID = c.session
                brainSpeaks = c.speaks == true
                seenCmds.reset()  // a new session numbers its commands from 1 again
                overlay?.screenLayer.loadLiveDaemonIfReachable()
                events.connected(c)
            }
        case EventType.labelUpdated:
            if let l = try? env.payload(LabelUpdated.self) {
                // The first response can take seconds. A confirmation
                // is waiting for the user to click or type.
                planning = l.label == "Thinking" || l.label == "Working"
                if l.label == "Paused" || l.label == "Listening" {
                    takeoverPending = false
                    halt(nack: nil)
                }
                overlay?.model.setLabel(Self.shownLabel(l.label, microphoneOpen: microphoneCapturing), detail: l.detail)
                events.label(l)
            }
        case EventType.inputAudioEnded:
            events.audioEnded()
        case EventType.agentsUpdated:
            if let a = try? env.payload(AgentsUpdated.self) { events.agents(a.agents) }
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
        case EventType.roomMessageOut:
            if let message = try? env.payload(RoomMessageOutData.self) {
                // handle runs on the main queue (BrainConnection), so the order the daemon sent them is kept.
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
                // Blocked, or allowed and then not sent after all (stale target,
                // repeat guard): no click comes, so the Drop goes back now.
                if s.outcome == "block" || s.withdrawn == true { overlay?.model.cancelPreview() }
                if s.outcome == "block" { overlay?.model.showError(s.reason ?? "Blocked for safety") }  // showError fits it in 40
            }
        case EventType.confirmRequest:
            guard !takeoverPending else { return }
            if let r = try? env.payload(ConfirmRequest.self) { confirm(r) }
        case EventType.inkDraw:
            if let i = try? env.payload(InkDraw.self) { ink(i) }
        case EventType.say:
            if let s = try? env.payload(SayEvent.self) { say(s.text) }
        case EventType.taskUpdated:
            if let t = try? env.payload(TaskUpdated.self) {
                if t.state == "done", overlay?.model.state != .error { overlay?.model.set(state: .done) }
                events.task(t)
            }
        case EventType.watchLink:
            if let w = try? env.payload(WatchLink.self) { events.watchLink(w) }
        case EventType.sessionConfigure:
            if let cfg = try? env.payload(SessionConfigure.self) { applySessionConfigure(cfg) }
        case EventType.axQuery:
            if let q = try? env.payload(AXQuery.self) { answerAX(q) }
        case EventType.liveState:
            if let l = try? env.payload(LiveState.self) {
                live = l.on ? l : nil
                if !l.on { voice.flush() }
                overlay?.model.set(state: l.on && config.sendsMicrophone ? .listening : .idle)
                if let e = l.error { overlay?.model.showError(e) }
                events.liveState(l)
            }
        case EventType.liveTranscript:
            if let t = try? env.payload(LiveTranscript.self) {
                if t.role == "user" { overlay?.model.transcript(t.text) } else { overlay?.model.say(t.text) }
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
        case EventType.error:
            if let e = try? env.payload(ErrorEvent.self) {
                if e.code == "audio", e.speech_fallback == true, config.onDeviceSpeech != nil {
                    let pcm = talk.take()
                    if !pcm.isEmpty {
                        Task { await self.transcribeOnDevice(pcm, after: e) }
                        return
                    }
                }
                if e.code == "insert" || e.code == "bad_event" { insertPending = false }  // that Insert will not come down
                // A plain line that fits; the app puts the whole reason in the answer card.
                overlay?.model.showError(CompanionNotice.error(code: e.code, message: e.message).short)
                events.error(e)
            }
        default:
            events.log("unhandled event \(env.type)")
        }
    }

    /// The gate is deciding a line that acts at a point: fly the Drop there
    /// now, so the user sees where it will act before the decision lands.
    /// Feedback only: nothing is posted until the line itself arrives, and
    /// the preview lands with no click ripple. A block, a declined or timed
    /// out confirmation, a withdrawn line or Stop takes it back
    /// (`BuddyModel.cancelPreview`).
    func preview(_ s: SafetyEvent) {
        guard !takeoverPending, !stopped, config.flyToTargets, let o = overlay,
              let p = Self.previewPoint(s, mapping: s.frame_seq.flatMap { frames[$0] } ?? latest) else { return }
        o.model.preview(to: p)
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
                countdown: Self.confirmWait(requested: r.countdown_s, limit: confirmCountdown),
                confirmationTier: ConfirmationTier(rawTier: r.confirmation_tier)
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

    /// A `say` line: the bubble, and the voice unless Live is talking itself.
    func say(_ text: String) {
        overlay?.model.say(text)
        if live == nil, !stopped, !brainSpeaks { speaker?.speak(text) }
        events.say(text)
    }

    /// Where ink may land: the target app's windows (the process the capture
    /// is bound to), else the frame's area. Global points.
    func inkClip(_ m: Mapping?) -> [CGRect]? {
        if config.targetApp != nil {
            guard let pid = capturer?.bound?.pid else { return m.map { [Self.area($0)] } ?? [] }
            return ScreenCapturer.windowBounds(pid: pid).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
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
            o.screenLayer.clear(byUser: false)
        case "point":
            guard let p = mark.point else { return }
            if !shows(by, c, at: p) { o.model.point(to: p) }
            if let r = mark.rect, r.width > 2, r.height > 2 {
                let padded = r.insetBy(dx: -4, dy: -4)
                o.screenLayer.pushMarkOperation([
                    "op": "add",
                    "kind": "box",
                    "tool": "box",
                    "made_by": "agent:xdive",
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
                    "made_by": "agent:xdive",
                    "layer_path": "layer:default",
                    "text": label,
                    "points": [[Double(p.x), Double(below)]],
                ])
            }
        default:
            break
        }
    }

    /// Forward an open screen-layer operation into the canonical ScreenLayerHostController,
    /// enforcing pause and password-field safety before pushing to the JS bridge.
    func runScreenLayer(_ cmd: WireCommand, _ op: ScreenLayerOp, mapping: Mapping?, element: (node: AXNode, frame: CGRect)?, ticket: UUID) {
        func done(_ out: ExecOutcome) { if generation == ticket { finish(cmd, out) } }
        guard let o = overlay else {
            done(ExecOutcome(ok: true, via: "overlay", postedAt: clock.now()))
            return
        }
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

    /// Run queued commands one at a time; acknowledge each.
    func pump() {
        guard inFlight == nil, !queue.isEmpty else { return }
        let cmd = queue.removeFirst()
        inFlight = cmd
        busy = true
        // An Insert's `type` line, checked before any backend is picked.
        if insertPending, case .type? = CommandParser.parse(cmd.line)?.command {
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
        let mapping = cmd.frame_seq.flatMap { frames[$0] } ?? latest
        let parsed = CommandParser.parse(cmd.line, width: mapping?.shotW, height: mapping?.shotH)
        guard let p = parsed, let command = p.command else {
            var reason = "unparsed"
            if case .rejected(let r)? = parsed?.result { reason = r }
            finish(cmd, ExecOutcome(ok: false, error: "bad_command: \(reason)", via: "none"))
            return
        }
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
        if !readsItsFrame, let pt = command.point, history.isStale(seq: cmd.frame_seq, now: clock.now(), point: pt) {
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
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
        // The action runs now; the cursor goes to the target alongside it.
        goes(cmd.by, to: (command.end ?? command.point).flatMap { pt in mapping?.toGlobal(Double(pt.x), Double(pt.y)) }.map { CGPoint(x: $0.x, y: $0.y) }, for: command)
        let verifyReq = pendingVerifications.removeValue(forKey: cmd.cmd_id)
        let targetApp = config.targetApp
        let boundTarget = config.isPrivate ? capturer?.bound : nil
        let verifierHook = axVerifier
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let out = backend.execute(command, mapping: mapping)
            let verification = Self.runPostActionVerification(
                out: out,
                request: verifyReq,
                targetApp: targetApp,
                bound: boundTarget,
                customVerifier: verifierHook
            )
            DispatchQueue.main.async { self.finishWhenSettled(cmd, out, verification: verification, ticket: ticket) }
        }
    }

    /// Whoever does something is seen doing it: an AI by its own cursor, everybody else by the companion.
    private func goes(_ by: String?, to point: CGPoint?, for command: Command) {
        guard config.flyToTargets, !shows(by, command, at: point), let point else { return }
        overlay?.model.fly(to: point)
    }

    /// False: nobody knows an AI by that name.
    private func shows(_ by: String?, _ command: Command, at point: CGPoint?) -> Bool {
        guard let by, let overlay, point != nil || command.asAMove != nil else { return false }
        return MainActor.assumeIsolated { overlay.cursors.act(command.asAMove, at: point, by: by) }
    }

    /// What the brain gets for one command: `error` and `observed` only,
    /// never `localNote`.
    /// `press #N` and friends: resolve N in the table the brain named, then
    /// re-read and act on the executor's queue (never on the main thread).
    func runElement(_ cmd: WireCommand, _ command: Command, backend: Executor, ticket: UUID) {
        guard let ref = cmd.element, ref.n == command.element, let entry = tables.lookup(table: ref.table, n: ref.n) else {
            // An unknown or dropped table: the brain replans on a newer one.
            finish(cmd, ExecOutcome(ok: false, error: "stale_target", via: "none"))
            return
        }
        let mapping = latest ?? Displays.mapping(for: Self.mainDisplay)
        if let c = entry.snapshot.center, !command.isShow { goes(cmd.by, to: CGPoint(x: c.x, y: c.y), for: command) }
        let verifyReq = pendingVerifications.removeValue(forKey: cmd.cmd_id)
        let targetApp = config.targetApp
        let boundTarget = config.isPrivate ? capturer?.bound : nil
        let verifierHook = axVerifier
        work.async { [weak self] in
            // Stopped while this waited on the queue: post nothing.
            guard let self, self.generation == ticket else { return }
            let out = backend.executeElement(command, node: entry.ref, expected: entry.snapshot, mapping: mapping,
                                             axOnly: cmd.ax_only == true)
            let verification = Self.runPostActionVerification(
                out: out,
                request: verifyReq,
                targetApp: targetApp,
                bound: boundTarget,
                customVerifier: verifierHook
            )
            DispatchQueue.main.async {
                guard self.generation == ticket else { return }
                if out.ok, case .screenLayer(let op) = command, let area = out.area {
                    self.runScreenLayer(cmd, op, mapping: mapping, element: (entry.ref, area), ticket: ticket)
                    return
                }
                if out.ok, command.isShow { self.show(command, by: cmd.by, mapping: mapping, outcome: out) }
                self.finishWhenSettled(cmd, out, verification: verification, ticket: ticket)
            }
        }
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

    static func runPostActionVerification(
        out: ExecOutcome,
        request: AXVerifyRequest?,
        targetApp: String?,
        bound: ProcessIdentity?,
        customVerifier: ((AXVerifyRequest) -> AXVerificationResult)?
    ) -> AXVerificationResult? {
        guard let req = request else { return nil }
        guard out.ok else {
            return AXVerificationResult(verified: false, matchedText: nil, matchedRole: nil, elapsedMs: 0, nodesChecked: 0)
        }
        if let customVerifier {
            return customVerifier(req)
        }
        let appNode: AXNode?
        if let running = AXSearch.app(target: targetApp, bound: bound) {
            appNode = AXNode.application(pid: running.processIdentifier)
        } else if let front = Apps.frontmost {
            appNode = AXNode.application(pid: front.processIdentifier)
        } else {
            appNode = nil
        }
        return AXTextVerifier.verify(
            app: appNode,
            expectedText: req.expectedText,
            expectedRole: req.expectedRole,
            timeoutMs: req.timeoutMs
        )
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
        // The local note may name another app: log and show it, never send it.
        // While the model may see xdive the pill can land in a frame, so
        // it then shows the error without the name.
        if let note = out.localNote {
            events.log("cmd \(cmd.cmd_id): \(note)")
            if let o = overlay { o.model.showError(o.visibleToCapture ? "Blocked by another app" : note) }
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
        }
    }

    public func userStop() {
        stopped = true
        halt(nack: .escape)
    }

    /// Cancel pending work, release held input, tell the brain.
    func halt(nack scope: NackScope?) {
        let interruptPlan = scope == .userInput && config.interruptsOnInput && planning && !takeoverPending
        planning = false
        overlay?.model.cancelPreview()  // nothing previewed runs after a stop
        let ids = ([inFlight] + queue.map { Optional($0) }).compactMap { $0?.cmd_id }
        queue.removeAll()
        pendingVerifications.removeAll()
        insertPending = false
        if scope == .escape {
            voice.flush()
            escapePressed()
        }
        inFlight = nil
        busy = false
        generation = UUID()
        let released = work.sync {
            simulation.releaseAll()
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
