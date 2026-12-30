import AppKit
import Combine
import XdiveCore
import QuartzCore
import SwiftUI
import XdiveCore

/// Isolated observable audio signal feed for live voice waveforms (menu bar popover + floating screen pill).
/// Only publishes when live microphone energy or spectral bands actually change, so silent frames emit zero
/// SwiftUI invalidations and high-rate voice ticks never invalidate outer layouts or scroll views.
public final class AudioSignalMeter: ObservableObject {
    public static let bandCount = 12

    @Published public private(set) var level: Double = 0
    @Published public private(set) var bands: [Double] = Array(repeating: 0, count: AudioSignalMeter.bandCount)

    public init() {}

    public func update(level newLevel: Double, bands newBands: [Double]) {
        let clampedLevel = newLevel.isFinite ? min(1.0, max(0.0, newLevel)) : 0.0
        let normalizedBands: [Double]
        if newBands.count == Self.bandCount {
            normalizedBands = newBands.map { $0.isFinite ? min(1.0, max(0.0, $0)) : 0.0 }
        } else if newBands.isEmpty {
            normalizedBands = Array(repeating: 0.0, count: Self.bandCount)
        } else {
            normalizedBands = (0..<Self.bandCount).map { i in
                let v = newBands[i % newBands.count]
                return v.isFinite ? min(1.0, max(0.0, v)) : 0.0
            }
        }

        let levelChanged = abs(clampedLevel - level) > 1e-5
            || (clampedLevel == 0 && level != 0)
        var bandsChanged = bands.count != normalizedBands.count
        if !bandsChanged {
            for i in 0..<Self.bandCount {
                if abs(normalizedBands[i] - bands[i]) > 1e-4 || (normalizedBands[i] == 0 && bands[i] != 0) {
                    bandsChanged = true
                    break
                }
            }
        }

        if levelChanged { level = clampedLevel }
        if bandsChanged { bands = normalizedBands }
    }
}

/// State of the companion and everything around it (label pill, bubble,
/// confirmation pill, ink). Positions are Quartz
/// global points. Advanced at 60 Hz by `OverlayController`; views read `pose`
/// and the published fields.
public final class BuddyModel: ObservableObject {
    public struct Pose: Equatable {
        public var tip: CGPoint = .zero
        public var tilt: Double = 0
        public var scale: Double = 1
        public var clickPressScale: CGFloat = 1
        public var breath: Double = 0  // 0...1
        public var shake: CGFloat = 0
        public var time: Double = 0
    }

    public struct Bubble: Equatable {
        public enum Style: Equatable { case transcript, say }
        public var text: String
        public var style: Style
        public var start: Double
        public init(text: String, style: Style, start: Double) {
            self.text = text
            self.style = style
            self.start = start
        }
        /// Characters visible at `time` (type-on 22 ms per char, capped 0.9 s).
        public func visible(at time: Double) -> Int {
            guard style == .say else { return text.count }
            let per = min(0.022, 0.9 / Double(max(1, text.count)))
            return min(text.count, max(0, Int((time - start) / per)))
        }
        public func expired(at time: Double) -> Bool {
            guard style == .say else { return false }
            let typed = min(0.9, 0.022 * Double(text.count))
            let words = Double(text.split(separator: " ").count)
            return time > start + typed + 3 + 0.04 * words + Theme.Duration.slow
        }
        public func opacity(at time: Double) -> Double {
            guard style == .say else { return 1 }
            let typed = min(0.9, 0.022 * Double(text.count))
            let words = Double(text.split(separator: " ").count)
            let fadeStart = start + typed + 3 + 0.04 * words
            return time < fadeStart ? 1 : max(0, 1 - (time - fadeStart) / Theme.Duration.slow)
        }
    }

    public struct Confirm: Equatable {
        public static let noAnswer = "Nothing happens if you don't answer."
        public static func seconds(_ count: Int) -> String { "\(count) s" }
        public var id: String
        public var summary: String
        /// What would happen, word for word: the command, the file, the page.
        public var exactly: String?
        public var total: Double
        public var start: Double
        public var pausedFor: Double = 0
        public var hoverStart: Double?
        public var confirmationTier: ConfirmationTier = .standard
        /// The AI that asks. `asked` and `patience`: since when it waits, and how long.
        public var who: String?
        var asked: Double = 0
        var patience: Double = .infinity
        /// `Claude Code wants to press "Delete account" in Bank`.
        public var words: String {
            "\(Self.name(who ?? "")) wants to \(summary.prefix(1).lowercased())\(summary.dropFirst())"
        }
        /// All of it, for whoever hears it instead of reading it.
        var aloud: String { [words, exactly].compactMap { $0 }.joined(separator: " ") }
        /// Its name, or what its program calls itself, made readable: `codex-mcp-client` is Codex.
        static func name(_ who: String) -> String {
            if who.contains(where: \.isUppercase) { return who }
            let words = who.split { "-_ ".contains($0) }.filter { !["mcp", "stdio", "client", "cli", "vscode"].contains($0) }
            return words.isEmpty ? "An AI" : words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        public func remaining(at time: Double) -> Double {
            let paused = pausedFor + (hoverStart.map { time - $0 } ?? 0)
            return max(0, min(total - (time - start - paused), asked + patience - time))  // no pause outlasts its AI
        }
    }

    /// A drawing on the overlay. Shapes: circle, rect (inspect), highlight,
    /// arrow (from `rect.origin` to `end`), label (a bubble next to `rect`),
    /// text. Fades out over its last `fade` seconds.
    public struct Ink: Identifiable, Equatable {
        public var id = UUID()
        public var shape: String
        public var rect: CGRect  // global points
        public var color: Color
        public var until: Double
        public var text: String?
        /// Arrow head, global points.
        public var end: CGPoint?
        /// Draw only inside these rects (the target app's windows, global
        /// points); nil draws anywhere.
        public var clip: [CGRect]?
        public var fade: Double = 0.8

        public func opacity(at t: Double) -> Double {
            guard fade > 0 else { return t < until ? 1 : 0 }
            return max(0, min(1, (until - t) / fade))
        }
    }

    /// How long Guide ink and points stay up (seconds), fading at the end.
    public static let guideInkSeconds = 6.0

    /// Canonical toggleable ON/OFF eye-gaze cursor & 5-point calibration state (rendered in the ONE existing OverlayPanel).
    @MainActor public var gazeCursor: GazeCursorState { GazeCursorState.shared }

    @Published public var state: BuddyState = .idle
    @Published public var labelText: String = ""
    /// Who owns this event. The name of the voice recognized by the microphone belongs to the person.
    @Published public private(set) var labelActor: ActorSeen?
    /// Who hears the person, in a few words.
    public struct Hears: Equatable, Sendable {
        /// `soon`: in a moment. `later`: something has to be fetched first. The microphone is open for both, and nobody hears them yet.
        public enum Reach: Equatable, Sendable { case open, soon, later, busy, noAnswer, closed }
        public var who: [String]
        public var words: String
        public var onCursor: String
        public var reach: Reach
        public var isOpen: Bool { reach != .closed }

        public init(who: [String] = [], words: String, isOpen: Bool = true, reach: Reach? = nil, onCursor: String? = nil) {
            let resolved = reach ?? (isOpen ? .open : .closed)
            (self.who, self.words, self.reach) = (who, words, resolved)
            self.onCursor = onCursor ?? (resolved == .open ? "Hears you" : resolved == .soon ? "Getting ready…" : resolved == .later ? "Can't hear you yet" : resolved == .busy ? "Busy" : resolved == .noAnswer ? "Not answering" : "Nobody hears you")
        }
    }
    /// A single turn in the listening bar. Only voice-gate notices go to the panel's `whoGotIt`.
    public struct Speech: Equatable, Sendable {
        public let name: String
        public let face: String?
        public fileprivate(set) var words: String
        public let missed: String?
        fileprivate let privateWords: Bool
        private let keptOut: Bool

        public init(words: String, speaker: LiveTranscript.Speaker?, face: String?, missed: String? = nil, partial: Bool = false) {
            (privateWords, keptOut) = (partial, false)
            let first = speaker?.name?.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
            name = (speaker?.checked == true && speaker?.sure == false) ? "Probably " + (first ?? "you") : first ?? "You"
            (self.face, self.words, self.missed) = (face, words, missed)
        }

        public init(keptOut words: String?, from listener: String?) {
            (privateWords, keptOut, name, face) = (true, true, "Somebody else", nil)
            self.words = words?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            missed = listener?.split(whereSeparator: { $0.isWhitespace }).first.map { "\($0) didn't get it." } ?? "Nobody got it."
        }

        public var notice: String? { keptOut ? missed.map { "Somebody else said that. " + $0 } : nil }
        public var label: String { missed.map { keptOut ? "Somebody else said something. " + $0 : $0 } ?? name }
    }

    @Published private var speech: Speech?
    public var spoken: Speech? {
        get {
            guard var line = speech else { return nil }
            if hideForCapture, line.privateWords { line.words = "" }
            return line
        }
        set { speech = newValue }
    }

    /// Stands on the screen for as long as the microphone is open, whatever else of xDive's is hidden, and while they draw with it closed.
    @Published public var hears: Hears? {
        willSet { if hears == nil, newValue != nil { hearsDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID() } }
        didSet { if hears != oldValue, let hears { Announcer.shared.announce(hears.words) } }
    }
    /// The screen the person was on when it came.
    var hearsDisplay = CGMainDisplayID()
    /// When up to 3 listeners have visible cursors on screen, each carries the listening strip.
    @Published public internal(set) var hearsCursorIDs: [String] = []
    /// Their own press on the pill opens the microphone, or closes it.
    public var onTalk: (() -> Void)?
    public var onHangUp: (() -> Void)?
    var showsHearsPill: Bool {
        guard let hears else { return false }
        if isPenOut { return true }
        return hears.reach != .open && hears.reach != .soon && hearsCursorIDs.isEmpty
    }
    var showsPill: Bool { hears != nil ? (showsHearsPill || visible && state == .error && confirm == nil) : visible }
    /// Active turn ID mirrored from service stream (if any) so floating pill Stop cancels it cleanly.
    @Published public var coordinatorActiveTurnID: String? = nil
    /// Active speaker identity mirrored across all 6 surfaces (Menu Bar, Popover, Floating Pill, Settings, Desk).
    @Published public var activeSpeakerName: String? = nil
    @Published public var activeSpeakerVerified: Bool = false
    /// Which AIs' cursors you chose to see.
    public let cursorSettings: CursorSettings
    @Published var contact: CursorContact?
    @Published public private(set) var pose = Pose()
    @Published public var bubble: Bubble?
    @Published public var confirm: Confirm?
    /// Questions that came while one was open. Each gets its turn.
    private var questions: [Confirm] = []
    @Published var notices: [PersonNotice] = []
    public var notice: PersonNotice? { notices.first }
    public var quietNotices: [PersonNotice] { notices.filter(\.isQuiet) }
    /// When whoever caused the front notice has a visible cursor on screen, its card carries the notice.
    @Published public internal(set) var noticeCursorID: String?
    /// A question comes before a notice; a notice on a cursor or waiting quietly is not drawn in the middle.
    var showsMiddleCard: Bool {
        confirm != nil && !isAskedOnStage
            || confirm == nil && notice.map { !$0.isQuiet } == true && noticeCursorID == nil
    }
    /// A question or a notice stands on the screen the person was on when it came, with the orb on or off. The view sets
    /// where (global): it takes clicks there.
    @Published var cardDisplay = CGMainDisplayID()
    var cardRect: CGRect?
    /// The screens changed: a card or a pill whose screen is gone moves to the main one. Where the card stood takes no clicks any more.
    func keepCard(on screens: [CGDirectDisplayID]) {
        if !screens.contains(cardDisplay) { cardDisplay = CGMainDisplayID() }
        if !screens.contains(hearsDisplay) { hearsDisplay = CGMainDisplayID() }
        cardRect = nil
    }
    /// Dedicated isolated audio meter observed directly by voice waveform leaf views.
    public let audioMeter = AudioSignalMeter()
    /// Not published: it changes with every frame, and only the wave draws it, from the meter.
    public var micLevel: Double = 0 {
        didSet {
            if !updatingAudioMeter {
                audioMeter.update(level: micLevel, bands: hasRealBands ? micBands : Self.fallbackBands(for: micLevel))
            }
        }
    }
    public var micBands: [Double] = Array(repeating: 0, count: AudioSignalMeter.bandCount)
    @Published public var ink: [Ink] = []
    /// The companion and what hangs from it. Everybody's cursors have their own switch.
    @Published public var visible = true
    /// When true, screen-capture-excluded overlay chrome hides itself so captures stay unobstructed.
    @Published public var hideForCapture = false
    /// Live pointer presentation style (`standard` or `stretchy_arm`), uniform across human & AI actors.
    @Published public var pointerStyle: PointerStyle = .standard
    /// Active 3-part stretchy arm geometry for the primary companion cursor (in global Quartz points).
    @Published public private(set) var companionArmGeometry: StretchyArmGeometry?

    public func setPointerStyle(_ style: PointerStyle, persist: Bool = true) {
        if pointerStyle != style {
            pointerStyle = style
            if style != .stretchyArm {
                companionArmGeometry = nil
            }
        }
        if persist {
            style.save(to: defaults)
        }
    }

    public func triggerCompanionPoke(strength: CGFloat = 1.0) {
        companionArmState.triggerPoke(strength: strength)
    }

    @Published public private(set) var burstStart: Double?
    /// Latest click press feedback timestamp & target (drives crisp pointer press scale bounce; zero legacy red ripple).
    @Published public private(set) var clickPress: (point: CGPoint, time: Double)?

    public var followPointer = false
    /// Global frame of the visible pill (for click routing), set by the view.
    public var pillRect: CGRect?
    private var pillRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]

    /// UserDefaults key for the user-dragged floating listening pill offset.
    public static let floatingPillOffsetKey = "xdive.floatingPillOffset"
    public static let floatingPillEdgeMargin: CGFloat = 12
    public static let floatingPillDefaultBottomInset: CGFloat = 44
    /// How much of the bottom of a screen the drawing bar takes while the pen is out. xDive's own pill stands above it.
    static let drawingBarHeight: CGFloat = 58

    /// User-chosen screen offset from the floating listening pill's default anchor, persisted across launches.
    @Published public var floatingPillOffset: CGSize = .zero
    /// True while the user is actively dragging the floating pill so the overlay panel stays mouse-capturing.
    @Published public var isDraggingPill = false
    @Published public internal(set) var isPenOut = false
    public var onFloatingPillOffsetChanged: ((CGSize) -> Void)?

    public var hasCustomFloatingPillOffset: Bool {
        abs(floatingPillOffset.width) > 0.5 || abs(floatingPillOffset.height) > 0.5
    }

    public var onStop: (() -> Void)?
    public var onResume: (() -> Void)?
    /// `nil`: nobody answered, which counts as no.
    public var onConfirm: ((String, Bool?) -> Void)?
    /// Where the answer goes when the question didn't come through the session.
    private var answers: [String: (Bool?) -> Void] = [:]
    /// The first minute asks it in its light, in big words. So it isn't asked on the small card too.
    @Published public var isAskedOnStage = false
    /// State to return to when a transient `.done` or `.error` badge clears after 4 s.
    /// Defaults to `.idle`; `AppState` returns `.listening` while the mic remains open
    /// in hands-free always-on local Live or Live mode.
    public var restingState: () -> BuddyState = { .idle }

    private let defaults: UserDefaults
    var flight: Flight?
    var velocity = CGPoint.zero
    public private(set) var lastAdvance: Double = 0
    var lastStateChange: Double = 0
    var errorStart: Double?
    var stateReset: Double?
    var rawLevel: Double = 0
    var micStage1: Double = 0
    var rawBands: [Double] = Array(repeating: 0, count: AudioSignalMeter.bandCount)
    var bandsStage1: [Double] = Array(repeating: 0, count: AudioSignalMeter.bandCount)
    var hasRealBands = false
    private var updatingAudioMeter = false
    private var companionArmState = StretchyArmSpringState()

    public init(defaults: UserDefaults = .standard, cursorSettings: CursorSettings? = nil, pointer: CGPoint = Displays.pointer) {
        self.defaults = defaults
        self.cursorSettings = cursorSettings ?? (defaults === UserDefaults.standard ? .shared : CursorSettings(defaults: defaults))
        self.floatingPillOffset = Self.loadFloatingPillOffset(from: defaults)
        self.pointerStyle = PointerStyle.load(from: defaults)
        pose.tip = CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
    }

    // MARK: - Floating pill layout, clamping & persistence

    public static func loadFloatingPillOffset(from defaults: UserDefaults) -> CGSize {
        guard let dict = defaults.dictionary(forKey: floatingPillOffsetKey),
              let dx = (dict["dx"] as? NSNumber)?.doubleValue, let dy = (dict["dy"] as? NSNumber)?.doubleValue,
              dx.isFinite, dy.isFinite else { return .zero }
        return CGSize(width: dx, height: dy)
    }

    public static func saveFloatingPillOffset(_ offset: CGSize, to defaults: UserDefaults) {
        if abs(offset.width) <= 0.5 && abs(offset.height) <= 0.5 { defaults.removeObject(forKey: floatingPillOffsetKey) }
        else { defaults.set(["dx": Double(offset.width), "dy": Double(offset.height)], forKey: floatingPillOffsetKey) }
    }

    public static func defaultFloatingPillAnchor(in visibleFrame: CGRect) -> CGPoint {
        CGPoint(x: visibleFrame.midX, y: visibleFrame.maxY - floatingPillDefaultBottomInset)
    }

    public static func clampFloatingPillCenter(_ proposed: CGPoint, pillSize: CGSize, in visibleFrame: CGRect, margin: CGFloat = floatingPillEdgeMargin) -> CGPoint {
        let minX = visibleFrame.minX + max(0, pillSize.width * 0.5) + margin, maxX = visibleFrame.maxX - max(0, pillSize.width * 0.5) - margin
        let minY = visibleFrame.minY + max(0, pillSize.height * 0.5) + margin, maxY = visibleFrame.maxY - max(0, pillSize.height * 0.5) - margin
        return CGPoint(x: minX <= maxX ? min(maxX, max(minX, proposed.x)) : visibleFrame.midX,
                       y: minY <= maxY ? min(maxY, max(minY, proposed.y)) : visibleFrame.midY)
    }

    public static func clampedFloatingPillPosition(anchor: CGPoint, offset: CGSize, pillSize: CGSize, in visibleFrame: CGRect, margin: CGFloat = floatingPillEdgeMargin) -> (center: CGPoint, offset: CGSize) {
        let clamped = clampFloatingPillCenter(CGPoint(x: anchor.x + offset.width, y: anchor.y + offset.height), pillSize: pillSize, in: visibleFrame, margin: margin)
        return (clamped, CGSize(width: clamped.x - anchor.x, height: clamped.y - anchor.y))
    }

    public func setFloatingPillOffset(_ offset: CGSize, persist: Bool = true) {
        let clean = CGSize(width: offset.width.isFinite ? offset.width : 0, height: offset.height.isFinite ? offset.height : 0)
        if floatingPillOffset != clean { floatingPillOffset = clean; onFloatingPillOffsetChanged?(clean) }
        if persist { Self.saveFloatingPillOffset(clean, to: defaults) }
    }

    public func resetFloatingPillPosition() { setFloatingPillOffset(.zero, persist: true) }

    /// Updates the hit-test rectangle reported by a single display without letting another display clobber it.
    public func setPillRect(_ rect: CGRect?, for displayID: CGDirectDisplayID) {
        if let rect, !rect.isNull, !rect.isEmpty {
            pillRectsByDisplay[displayID] = rect
        } else {
            pillRectsByDisplay.removeValue(forKey: displayID)
        }
        pillRect = pillRectsByDisplay.values.first
    }

    func clearPillRects() {
        pillRectsByDisplay.removeAll()
        pillRect = nil
    }

    public static var now: Double { CACurrentMediaTime() }

    // MARK: - Commands from the session

    public func setLabel(_ label: String, detail: String? = nil, actor: ActorSeen? = nil) {
        let s = BuddyState(label: label)
        set(state: s, text: s == .working ? String((detail ?? label).prefix(28)) : (s == .idle ? "" : label), actor: actor)
    }

    public func set(state s: BuddyState, text: String? = nil, actor: ActorSeen? = nil) {
        // A question stays until it is answered, whatever other AIs do meanwhile.
        if confirm != nil, s != .waiting { return }
        let changed = s != state || labelActor?.id != actor?.id
        labelActor = actor
        state = s
        labelText = text ?? s.word
        if changed {
            lastStateChange = Self.now
            Announcer.shared.announce("\(actor?.name ?? "xdive"): \(labelText.isEmpty ? "idle" : labelText)")
        }
        errorStart = s == .error ? Self.now : nil
        if s == .done { burstStart = Self.now }
        stateReset = (s == .error || s == .done) ? Self.now + 4 : nil
    }

    /// The person stopped, or the connection is gone: every open question ends as a no, and none silently, because an AI
    /// waits for each.
    public func dropQuestions() {
        let open = [confirm].compactMap { $0 } + questions
        guard !open.isEmpty else { return }
        confirm = nil
        questions = []
        cancelPreview()  // the previewed line will not run
        open.forEach { tell($0.id, false) }
        set(state: .idle)
    }

    /// A few plain words on the pill: 40 characters at most, never cut mid-word.
    public func showError(_ text: String, actor: ActorSeen? = nil) { set(state: .error, text: CompanionNotice.fit(text), actor: actor) }

    public func say(_ text: String) { bubble = Bubble(text: text, style: .say, start: Self.now) }
    /// Without a word in it, what they said was for nobody, and what stood there of it goes.
    public func transcript(_ text: String) {
        if !text.isEmpty { bubble = Bubble(text: text, style: .transcript, start: Self.now) } else if bubble?.style == .transcript { bubble = nil }
    }

    /// Who answered the confirmation pill; logged with every approval.
    public enum ConfirmSource: String, Sendable {
        case click, key
        case accessibility = "accessibility action"
        case program  // xdive itself: a time-out, a state change, a demo
    }

    /// No approval counts in the first `approveSettle` seconds of a pill: an
    /// input already on its way (a Return from the agent's typed line, a
    /// click near where the pill appears) cannot press it.
    public static let approveSettle = 0.5
    var clock: () -> Double = { BuddyModel.now }
    /// Why the input being handled now cannot be the user's (it was posted
    /// by xdive, or the executor is acting), or nil.
    var injectedReason: () -> String? = { BuddyModel.liveInjectedReason() }
    /// Local log lines (approvals and ignored approvals, with their source).
    public var onLog: ((String) -> Void)?

    static func liveInjectedReason() -> String? {
        if let e = (NSApp as NSApplication?)?.currentEvent, InjectedInput.isOurs(e.cgEvent) {
            return "the event was posted by xdive"
        }
        return InjectedInput.shared.posting ? "xdive was posting input" : nil
    }

    /// Why this approval does not count, or nil.
    static func approvalRefusal(sinceShown: Double, injected: String?) -> String? {
        if sinceShown < approveSettle { return "it came less than \(approveSettle) s after the pill appeared" }
        return injected
    }

    public func requestConfirm(
        id: String,
        summary: String,
        countdown: Double,
        confirmationTier: ConfirmationTier = .standard,
        who: String? = nil,
        patience: Double = .infinity,
        answer: ((Bool?) -> Void)? = nil
    ) {
        answers[id] = answer
        let lines = summary.split(separator: "\n", maxSplits: 1).map(String.init)
        questions.append(Confirm(id: id, summary: lines.first ?? "", exactly: lines.count > 1 ? lines[1] : nil, total: max(1, countdown), start: clock(),
                                 confirmationTier: confirmationTier, who: who, asked: clock(), patience: patience))
        if confirm == nil { showNextQuestion() }
    }

    /// The answer goes back the way the question came.
    private func tell(_ id: String, _ answer: Bool?) {
        if let back = answers.removeValue(forKey: id) { back(answer) } else { onConfirm?(id, answer) }
    }

    /// Its AI no longer waits for an answer.
    public func withdrawQuestion(_ id: String) {
        answers[id] = nil
        questions.removeAll { $0.id == id }
        guard confirm?.id == id else { return }
        confirm = nil
        cancelPreview()
        if !showNextQuestion() { set(state: .idle) }
    }

    @discardableResult
    private func showNextQuestion() -> Bool {
        while !questions.isEmpty {
            var next = questions.removeFirst()
            next.start = clock()
            next.total = min(next.total, next.asked + next.patience - next.start)
            guard next.total > 0.5 else {  // its AI has given up meanwhile
                cancelPreview()
                tell(next.id, nil)
                continue
            }
            confirm = next
            cardDisplay = Displays.containing(Displays.pointer)?.id ?? CGMainDisplayID()
            set(state: .waiting, text: "Waiting for you")
            Announcer.shared.announce(Self.confirmWords(next.aloud, seconds: Int(next.total)), high: true)
            return true
        }
        return false
    }

    /// For screen readers. No answer means no, so it must not sound like it goes ahead by itself.
    static func confirmWords(_ summary: String, seconds: Int) -> String {
        "xdive needs your OK. \(summary)\(summary.hasSuffix(".") ? "" : ".") \(seconds) seconds. \(Confirm.noAnswer)"
    }

    /// A "no" always counts. A "yes" counts only from the user: never in the
    /// first `approveSettle` seconds, never from input xdive posted. `nil`: nobody answered.
    /// `id`: the question they read. The answer counts for no other one that has taken its place meanwhile.
    public func answerConfirm(_ approved: Bool?, source: ConfirmSource = .program, to id: String? = nil) {
        guard let c = confirm, id == nil || id == c.id else { return }
        if approved == true {
            if let why = Self.approvalRefusal(sinceShown: clock() - c.start, injected: injectedReason()) {
                onLog?("confirmation \(c.id): approval by \(source.rawValue) ignored: \(why)")
                return
            }
            onLog?("confirmation \(c.id) approved (\(source.rawValue))")
        }
        confirm = nil
        if approved != true { cancelPreview() }  // declined or timed out: the previewed line will not run
        tell(c.id, approved)
        if !showNextQuestion() { set(state: approved == true ? .working : .idle) }
    }

    public func setMicLevel(_ level: Double) {
        let clamped = level.isFinite ? min(1, max(0, level)) : 0
        rawLevel = clamped
        if clamped == 0 && !hasRealBands {
            rawBands = Array(repeating: 0, count: AudioSignalMeter.bandCount)
        }
    }

    public func setMicBands(_ bands: [Double]) {
        if bands.isEmpty {
            hasRealBands = false
            rawBands = Array(repeating: 0, count: AudioSignalMeter.bandCount)
            return
        }
        hasRealBands = true
        let count = AudioSignalMeter.bandCount
        if bands.count == count {
            rawBands = bands.map { $0.isFinite ? min(1, max(0, $0)) : 0 }
        } else {
            rawBands = (0..<count).map { i in
                let v = bands[i % bands.count]
                return v.isFinite ? min(1, max(0, v)) : 0
            }
        }
    }

    static func fallbackBands(for level: Double) -> [Double] {
        let lv = level.isFinite ? min(1, max(0, level)) : 0
        guard lv > 0 else { return Array(repeating: 0, count: AudioSignalMeter.bandCount) }
        return (0..<AudioSignalMeter.bandCount).map { i in
            let spread = 1.0 - abs(Double(i) - 5.5) / 6.5
            return min(1, max(0, lv * (0.65 + 0.35 * spread)))
        }
    }

    public func draw(_ i: Ink) {
        ink.append(i)
        if ink.count > 24 { ink.removeFirst(ink.count - 24) }
    }

    /// `clear`, and Esc: every drawing goes at once.
    public func clearInk() {
        if !ink.isEmpty { ink.removeAll() }
        holdUntil = nil
        tracePath = nil
    }

    /// While set and in the future, the companion stays where it landed
    /// instead of following the pointer (a Guide point).
    public private(set) var holdUntil: Double?

    /// Guide: fly to a target and stay there for `hold` seconds. The user's
    /// real pointer never moves: only the overlay does.
    public func point(to target: CGPoint, hold: Double = BuddyModel.guideInkSeconds) {
        fly(to: target)
        holdUntil = Self.now + hold + (flight?.duration ?? 0)
    }

    /// The current flight (or where it parked) is a gate preview: nothing was
    /// clicked, so it lands with no click press bounce and `cancelPreview` takes it back.
    public private(set) var previewing = false
    public func preview(to target: CGPoint) {
        fly(to: Flight.waiting(from: pose.tip, for: target))
        flight?.approach()
        previewing = true
    }

    func arrive(at target: CGPoint) {
        previewing = false
        flight = nil
        pose.tip = target
        pose.tilt = 0
        pose.scale = 1
        holdUntil = Self.now + Flight.clickPressDuration
    }

    /// The previewed line will not run (blocked, declined, timed out, stopped,
    /// or dropped by the brain): end the flight and go back to the pointer,
    /// instead of staying parked on a target nothing acts on. No click press bounce.
    public func cancelPreview(pointer location: CGPoint? = nil) {
        guard previewing else { return }
        let pointer = location ?? Displays.pointer
        previewing = false
        holdUntil = nil
        let home = CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
        var p = pose
        p.tilt = 0
        p.scale = 1
        p.clickPressScale = 1
        if Theme.Motion.reduce {
            p.tip = home
            flight = nil
        } else {
            flight = Flight.plan(from: p.tip, to: home, at: Self.now)
        }
        pose = p
    }

    /// Travel alone never means a click, including pointing, ink and Preview.
    public func fly(to target: CGPoint) {
        holdUntil = nil
        previewing = false
        if Theme.Motion.reduce {
            pose.tip = target
            flight = nil
        } else {
            flight = Flight.plan(from: pose.tip, to: target, at: Self.now)
        }
    }

    /// Ink: fly to the start of `points`, then move along them for `duration`
    /// seconds, like a hand holding the pen. Returns when the ink starts
    /// (seconds from now). Reduce Motion: no flight, no trace, 0.
    @discardableResult
    public func trace(_ points: [CGPoint], duration: Double) -> Double {
        guard let first = points.first, !Theme.Motion.reduce else { return 0 }
        fly(to: first)
        let t = Self.now
        let begin = (flight.map { $0.startTime + $0.duration } ?? t) + 0.05
        tracePath = (points, begin, duration)
        holdUntil = begin + duration + 1.5
        return begin - t
    }

    var tracePath: (points: [CGPoint], start: Double, duration: Double)?

    /// Triggers a subtle crisp cursor press scale bounce at `p` (zero legacy red water-droplet ring).
    public func triggerClickPress(at p: CGPoint, now t: Double = BuddyModel.now) {
        clickPress = (p, t)
        if pointerStyle == .stretchyArm {
            companionArmState.triggerPoke(strength: 1.0)
        }
    }

    // MARK: - Frame step

    public func advance(pointer: CGPoint, now t: Double = BuddyModel.now) {
        let dt = lastAdvance == 0 ? 1.0 / 60 : min(0.05, t - lastAdvance)
        lastAdvance = t
        // The clock of a question stands while the pointer rests on it. The window hears no mouse once the pointer is off the
        // card, so nobody would tell that it left.
        if var c = confirm, (cardRect?.contains(pointer) ?? false) != (c.hoverStart != nil) {
            c.pausedFor += c.hoverStart.map { t - $0 } ?? 0
            c.hoverStart = c.hoverStart == nil ? t : nil
            confirm = c
        }
        // Time-out means no. It can move the companion back, so it comes before this step's copy of the pose.
        if let c = confirm, c.remaining(at: t) <= 0 { answerConfirm(nil) }
        var p = pose
        p.time = t
        // Ultra-snappy dual-stage mic envelope (16 ms attack / 90 ms release -> 14 ms / 28 ms velocity follow):
        // every spoken syllable snaps the wave immediately with zero sluggish lag and settles cleanly to 0 in silence.
        let tau1 = rawLevel > micStage1 ? 0.016 : 0.090
        micStage1 += (rawLevel - micStage1) * (1 - exp(-dt / tau1))
        let tau2 = rawLevel > micLevel ? 0.014 : 0.028
        let lv = micLevel + (micStage1 - micLevel) * (1 - exp(-dt / tau2))

        updatingAudioMeter = true
        if rawLevel == 0 && lv < 1e-4 {
            if micLevel != 0 { micLevel = 0 }
            micStage1 = 0
        } else if abs(lv - micLevel) > 1e-9 {
            micLevel = lv
        }

        // Smooth real 12-band vocal spectrum with the exact same snappy 16 ms attack / 90 ms release.
        let targetBands = hasRealBands ? rawBands : Self.fallbackBands(for: rawLevel)
        var nextBands = micBands
        if nextBands.count != AudioSignalMeter.bandCount {
            nextBands = Array(repeating: 0, count: AudioSignalMeter.bandCount)
        }
        var bandsChanged = false
        for i in 0..<AudioSignalMeter.bandCount {
            let target = targetBands[i]
            let bTau1 = target > bandsStage1[i] ? 0.016 : 0.090
            bandsStage1[i] += (target - bandsStage1[i]) * (1 - exp(-dt / bTau1))
            let bTau2 = target > nextBands[i] ? 0.014 : 0.028
            let nextVal = nextBands[i] + (bandsStage1[i] - nextBands[i]) * (1 - exp(-dt / bTau2))
            if target == 0 && nextVal < 1e-4 {
                if nextBands[i] != 0 {
                    nextBands[i] = 0
                    bandsChanged = true
                }
                bandsStage1[i] = 0
            } else if abs(nextVal - nextBands[i]) > 1e-4 {
                nextBands[i] = nextVal
                bandsChanged = true
            }
        }
        if bandsChanged {
            micBands = nextBands
        }
        updatingAudioMeter = false
        audioMeter.update(level: micLevel, bands: nextBands)

        if let tr = tracePath, t >= tr.start, flight.map({ $0.finished(at: t) }) ?? true {
            flight = nil  // landed on the pen's start
            let done = t >= tr.start + tr.duration
            p.tip = (done ? tr.points.last : Polyline.point(tr.points, at: (t - tr.start) / max(tr.duration, 0.01))) ?? p.tip
            p.tilt = 0
            p.scale = 1
            if done { tracePath = nil }
        } else if let f = flight {
            let pz = f.pose(at: t)
            p.tip = pz.point
            p.tilt = pz.tilt
            p.scale = pz.scale
            if f.finished(at: t) {
                flight = nil
                p.tilt = 0
                p.scale = 1
            }
        } else if !previewing && followPointer && state != .working && state != .waiting && !(holdUntil.map { t < $0 } ?? false) {
            // Critically-damped-ish spring toward pointer + rest offset.
            let target = CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
            let k = 120.0, damp = 2 * sqrt(k) * 0.72
            let ax = k * (target.x - p.tip.x) - damp * velocity.x
            let ay = k * (target.y - p.tip.y) - damp * velocity.y
            velocity = CGPoint(x: velocity.x + ax * dt, y: velocity.y + ay * dt)
            p.tip = CGPoint(x: p.tip.x + velocity.x * dt, y: p.tip.y + velocity.y * dt)
        }
        // idle breathing 2 s after the last state change
        if !Theme.Motion.reduce, flight == nil, t - lastStateChange > 2 {
            p.breath = (1 - cos(2 * .pi * (t - lastStateChange - 2) / Theme.Buddy.breathPeriod)) / 2
        } else {
            p.breath = 0
        }
        // error shake: 3 cycles, 6 pt, 0.4 s
        if let e = errorStart, t - e < 0.4, !Theme.Motion.reduce {
            p.shake = 6 * sin((t - e) / 0.4 * 3 * 2 * .pi) * (1 - (t - e) / 0.4)
        } else {
            p.shake = 0
        }
        if let r = stateReset, t > r {
            stateReset = nil
            let target = restingState()
            set(state: target, text: target == .idle ? "" : target.word)
        }
        if let b = bubble, b.expired(at: t) { bubble = nil }
        if ink.contains(where: { $0.until < t }) { ink.removeAll { $0.until < t } }
        if let h = holdUntil, t >= h { holdUntil = nil; velocity = .zero }
        if let press = clickPress {
            let elapsed = t - press.time
            if elapsed >= Flight.clickPressDuration || Theme.Motion.reduce {
                clickPress = nil
                p.clickPressScale = 1.0
            } else {
                p.clickPressScale = Flight.clickPressScale(elapsed: elapsed)
            }
        } else {
            p.clickPressScale = 1.0
        }
        if let b = burstStart, t - b > 0.7 { burstStart = nil }

        // The companion's own pointing arm, when that style is on.
        var stretchyActive = false
        if pointerStyle == .stretchyArm && visible {
            let screen = CGDisplayBounds(CGMainDisplayID())
            let target = followPointer || flight != nil || tracePath != nil || holdUntil != nil ? p.tip : pointer
            let arm = companionArmState.advance(target: target, in: screen, dt: dt)
            if companionArmGeometry != arm {
                companionArmGeometry = arm
                stretchyActive = true
            }
        }

        // Only publish `pose` when geometry or time-driven overlay surfaces actually need a redraw,
        // avoiding 60 Hz full-overlay invalidations while calmly idle or listening.
        let poseMoved = p.tip != pose.tip || p.tilt != pose.tilt || p.scale != pose.scale
            || p.clickPressScale != pose.clickPressScale || p.shake != pose.shake
        let needsTimeTick = bubble != nil || confirm != nil || !ink.isEmpty
            || clickPress != nil || burstStart != nil || flight != nil
            || tracePath != nil || errorStart != nil || state == .thinking || stretchyActive
        if poseMoved || needsTimeTick {
            pose = p
        }
    }
}

/// VoiceOver announcements, throttled to one per 1.5 s (high priority skips the throttle).
public final class Announcer {
    public static let shared = Announcer()
    var last: Double = 0
    public func announce(_ text: String, high: Bool = false) {
        let t = CACurrentMediaTime()
        guard high || t - last > 1.5 else { return }
        last = t
        let priority: NSAccessibilityPriorityLevel = high ? .high : .medium
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }
}
