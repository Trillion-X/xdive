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

/// Data-persisted global (`Show All / Hide All`) and per-agent (`eye` / `eye.slash`)
/// multiplayer cursor visibility store backed by `UserDefaults`.
/// Shared cleanly across `BuddyModel` / `OverlayRootView`, `ActorHoverGlanceCard`, and `PopoverView`.
public final class AgentCursorVisibilityStore: ObservableObject {
    public static let shared = AgentCursorVisibilityStore()
    public static let showAllKey = "xdive.agentCursors.showAll.v1"
    public static let hiddenActorIDsKey = "xdive.agentCursors.hiddenActorIDs.v1"

    private let defaults: UserDefaults
    @Published public var showAllCursors: Bool
    @Published public private(set) var hiddenActorIDs: Set<String>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.showAllKey) != nil {
            self.showAllCursors = defaults.bool(forKey: Self.showAllKey)
        } else {
            self.showAllCursors = true
        }
        let savedHidden = defaults.stringArray(forKey: Self.hiddenActorIDsKey) ?? []
        self.hiddenActorIDs = Set(savedHidden.map { Self.normalizedKey(for: $0) }.filter { !$0.isEmpty })
    }

    public static func normalizedKey(for actorID: String) -> String {
        actorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// True when this individual actor's cursor has been explicitly hidden via its per-agent toggle.
    public func isActorHidden(_ actorID: String) -> Bool {
        hiddenActorIDs.contains(Self.normalizedKey(for: actorID))
    }

    /// True when this actor's on-screen cursor should be rendered (both global toggle ON and actor not individually hidden).
    public func isCursorVisible(for actorID: String) -> Bool {
        showAllCursors && !isActorHidden(actorID)
    }

    public func setShowAllCursors(_ show: Bool) {
        if showAllCursors != show {
            showAllCursors = show
        }
        defaults.set(show, forKey: Self.showAllKey)
    }

    public func toggleShowAllCursors() {
        setShowAllCursors(!showAllCursors)
    }

    public func setCursorVisible(_ visible: Bool, for actorID: String) {
        let key = Self.normalizedKey(for: actorID)
        guard !key.isEmpty else { return }
        var next = hiddenActorIDs
        if visible {
            next.remove(key)
        } else {
            next.insert(key)
        }
        if next != hiddenActorIDs {
            hiddenActorIDs = next
        }
        defaults.set(Array(next).sorted(), forKey: Self.hiddenActorIDsKey)
    }

    public func toggleCursorVisibility(for actorID: String) {
        let currentlyHidden = isActorHidden(actorID)
        setCursorVisible(currentlyHidden, for: actorID)
    }

    public func visibleActors(from actors: [ActorSeen]) -> [ActorSeen] {
        guard showAllCursors else { return [] }
        return actors.filter { !isActorHidden($0.id) }
    }
}

/// Live interpolated render snapshot for one persistent on-screen multiplayer cursor.
public struct RenderedActorCursor: Equatable, Sendable {
    public var actorID: String
    public var point: CGPoint
    public var pressScale: CGFloat

    public init(actorID: String, point: CGPoint, pressScale: CGFloat = 1.0) {
        self.actorID = actorID
        self.point = point
        self.pressScale = pressScale
    }
}

/// State of the companion and everything around it (label pill, bubble,
/// confirmation pill, ink, persistent multiplayer cursors). Positions are Quartz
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
        public var id: String
        public var summary: String
        public var total: Double
        public var start: Double
        public var pausedFor: Double = 0
        public var hoverStart: Double?
        public var confirmationTier: ConfirmationTier = .standard
        public func remaining(at time: Double) -> Double {
            let paused = pausedFor + (hoverStart.map { time - $0 } ?? 0)
            return max(0, total - (time - start - paused))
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
    /// Active turn ID mirrored from daemon stream (if any) so floating pill Stop cancels it cleanly.
    @Published public var coordinatorActiveTurnID: String? = nil
    /// Active speaker identity mirrored across all 6 surfaces (Menu Bar, Popover, Floating Pill, Settings, Desk).
    @Published public var activeSpeakerName: String? = nil
    @Published public var activeSpeakerVerified: Bool = false
    /// True while voice was actively heard for the current turn (aligned with Menu Bar, Popover, and Settings).
    @Published public var heardVoiceActive: Bool = false
    /// The seat names of the AIs connected now, shown by the cursor (a seat's own name, never a state word).
    @Published public var seatLabel: String = ""
    /// Live actors reported by the brain (`actors.updated`), surfaced as interactive on-screen cursor/avatar badges.
    @Published public var activeActors: [ActorSeen] = [] {
        didSet { recomputeCachedFloatingActors() }
    }
    /// Names of agents currently connected to the brain session (used for live `on_call` status resolution).
    @Published public var connectedActorNames: Set<String> = [] {
        didSet { recomputeCachedFloatingActors() }
    }
    /// Optional explicit global Quartz screen coordinates for floating per-actor cursors, keyed by `actor.id`.
    @Published public var actorCursorAnchors: [String: CGPoint] = [:] {
        didSet {
            actorCursorsDirty = true
            syncExplicitActorCursorTargets()
        }
    }
    /// Persistent parked global Quartz coordinates where each active agent cursor last landed/worked.
    /// Keeps cursors visibly parked on screen after clicking rather than disappearing.
    @Published public private(set) var parkedActorCursorAnchors: [String: CGPoint] = [:] {
        didSet { actorCursorsDirty = true }
    }
    /// Live smoothly interpolated on-screen render state per visible actor cursor, keyed by `actor.id`.
    @Published public private(set) var renderedActorCursors: [String: RenderedActorCursor] = [:]
    /// Data-persisted global (`Show All / Hide All`) and per-agent cursor visibility preferences.
    public let cursorVisibility: AgentCursorVisibilityStore
    private var cachedFloatingActors: [ActorSeen] = []
    private var actorCursorsDirty: Bool = true
    private var hasActiveActorCursorGlides: Bool = false

    private func recomputeCachedFloatingActors() {
        cachedFloatingActors = ActiveActors.strip(from: activeActors, connectedNames: connectedActorNames).visible
        actorCursorsDirty = true
    }

    /// Live active actors eligible for floating on-screen cursor/avatar badges (never historical disk transcripts).
    public var floatingActors: [ActorSeen] {
        cachedFloatingActors
    }
    /// Live active actors whose on-screen multiplayer cursors are currently visible (honoring global + per-agent toggles).
    public var visibleCursorActors: [ActorSeen] {
        cursorVisibility.visibleActors(from: cachedFloatingActors)
    }

    /// Deterministic resting park coordinate inside `bounds` for a connected agent before its first explicit target.
    public static func defaultParkedAnchor(index: Int, in bounds: CGRect) -> CGPoint {
        let safeW = bounds.width > 120 ? bounds.width : 1440
        let safeH = bounds.height > 120 ? bounds.height : 900
        let origin = bounds.width > 120 ? bounds.origin : .zero
        let x = origin.x + max(140, safeW - 240)
        let row = index % 6
        let col = index / 6
        let y = origin.y + min(max(110, 124 + CGFloat(row) * 62), safeH - 110)
        let colOffset = CGFloat(col) * 190
        return CGPoint(x: max(origin.x + 120, x - colOffset), y: y)
    }

    /// Resolves the persistent global Quartz screen anchor for an actor:
    /// 1. Explicit `actorCursorAnchors[actor.id]`
    /// 2. Persistently parked coordinate `parkedActorCursorAnchors[actor.id]`
    /// 3. Matching `visiblePlacedItems` anchor (`.at != nil`)
    /// 4. Deterministic default workspace park coordinate for any connected `on_call` actor
    public func cursorAnchor(
        for actor: ActorSeen,
        index: Int? = nil,
        defaultBounds: CGRect? = nil
    ) -> CGPoint? {
        if let direct = actorCursorAnchors[actor.id] { return direct }
        if let parked = parkedActorCursorAnchors[actor.id] { return parked }
        let shortLower = ActiveActors.shortName(for: actor.name).lowercased()
        let fullLower = actor.name.lowercased()
        if let item = visiblePlacedItems.last(where: { item in
            guard item.at != nil else { return false }
            let by = item.made_by.lowercased()
            return by == fullLower || by == shortLower || by == actor.id.lowercased()
        }), let pt = item.at {
            return CGPoint(x: pt.x, y: pt.y)
        }
        if ActiveActors.isOnCall(actor, connectedNames: connectedActorNames) {
            let resolvedIndex = index ?? (floatingActors.firstIndex(where: { $0.id == actor.id }) ?? 0)
            let bounds: CGRect = {
                if let explicit = defaultBounds, explicit.width > 120, explicit.height > 120 {
                    return explicit
                }
                let main = CGDisplayBounds(CGMainDisplayID())
                return (main.width > 120 && main.height > 120) ? main : CGRect(x: 0, y: 0, width: 1440, height: 900)
            }()
            return Self.defaultParkedAnchor(index: resolvedIndex, in: bounds)
        }
        return nil
    }

    /// Selects the currently acting connected agent to mirror companion `fly(to:)` actions onto its persistent cursor.
    public func primaryActingActorID() -> String? {
        let connected = floatingActors.filter { ActiveActors.isOnCall($0, connectedNames: connectedActorNames) }
        if let speaking = connected.first(where: { $0.speaking }) {
            return speaking.id
        }
        if let working = connected.first(where: {
            let w = $0.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !w.isEmpty
        }) {
            return working.id
        }
        return connected.first?.id ?? floatingActors.first?.id
    }

    /// Smoothly glides an agent's persistent on-screen cursor to `target` and parks it visibly there.
    public func glideActorCursor(
        actorID: String,
        to target: CGPoint,
        at time: Double = BuddyModel.now,
        triggerPressOnArrival: Bool = true
    ) {
        guard target.x.isFinite, target.y.isFinite else { return }
        parkedActorCursorAnchors[actorID] = target
        var glide = actorCursorGlides[actorID] ?? CursorGlideState(
            initialPoint: renderedActorCursors[actorID]?.point
                ?? actorCursorAnchors[actorID]
                ?? target
        )
        glide.glide(to: target, at: time, triggerPressOnArrival: triggerPressOnArrival)
        actorCursorGlides[actorID] = glide
        // The cursor works at `target` now. An older fixed spot would pull it back.
        if actorCursorAnchors[actorID] != nil { actorCursorAnchors[actorID] = nil }
        hasActiveActorCursorGlides = true
        actorCursorsDirty = true
        renderedActorCursors[actorID] = RenderedActorCursor(
            actorID: actorID,
            point: glide.current,
            pressScale: 1.0
        )
    }

    /// Fires a subtle crisp press scale bounce on one actor's on-screen pointer (zero red ripple).
    public func triggerActorCursorPress(actorID: String, at time: Double = BuddyModel.now) {
        var glide = actorCursorGlides[actorID] ?? CursorGlideState(
            initialPoint: renderedActorCursors[actorID]?.point
                ?? parkedActorCursorAnchors[actorID]
                ?? actorCursorAnchors[actorID]
                ?? pose.tip
        )
        glide.triggerPress(at: time)
        actorCursorGlides[actorID] = glide
        hasActiveActorCursorGlides = true
        actorCursorsDirty = true
    }

    private func syncExplicitActorCursorTargets() {
        let t = Self.now
        for (actorID, target) in actorCursorAnchors {
            parkedActorCursorAnchors[actorID] = target
            if var glide = actorCursorGlides[actorID] {
                if hypot(glide.target.x - target.x, glide.target.y - target.y) > 0.5 {
                    glide.glide(to: target, at: t, triggerPressOnArrival: false)
                    actorCursorGlides[actorID] = glide
                    hasActiveActorCursorGlides = true
                }
            } else {
                actorCursorGlides[actorID] = CursorGlideState(initialPoint: target)
                renderedActorCursors[actorID] = RenderedActorCursor(actorID: actorID, point: target, pressScale: 1.0)
            }
        }
        actorCursorsDirty = true
    }
    @Published public private(set) var pose = Pose()
    @Published public var bubble: Bubble?
    @Published public var confirm: Confirm?
    /// Dedicated isolated audio meter observed directly by voice waveform leaf views.
    public let audioMeter = AudioSignalMeter()
    @Published public var micLevel: Double = 0 {
        didSet {
            if !updatingAudioMeter {
                audioMeter.update(level: micLevel, bands: hasRealBands ? micBands : Self.fallbackBands(for: micLevel))
            }
        }
    }
    @Published public var micBands: [Double] = Array(repeating: 0, count: AudioSignalMeter.bandCount)
    @Published public var ink: [Ink] = []
    /// Canonical screen-layer placed items (put-item.mjs) rendered independently of the orange cursor.
    @Published public var placedItems: [PlacedItem] = [] {
        didSet { actorCursorsDirty = true }
    }
    /// Optional per-actor visibility filter (empty = show every actor's placed items).
    @Published public var actorFilter: Set<String> = [] {
        didSet { actorCursorsDirty = true }
    }
    @Published public var visible = true
    /// When true, screen-capture-excluded overlay chrome hides itself so captures stay unobstructed.
    @Published public var hideForCapture = false
    /// Live pointer presentation style (`standard` or `stretchy_arm`), uniform across human & AI actors.
    @Published public var pointerStyle: PointerStyle = .standard
    /// Active 3-part stretchy arm geometry for the primary companion cursor (in global Quartz points).
    @Published public private(set) var companionArmGeometry: StretchyArmGeometry?
    /// Active 3-part stretchy arm geometries for floating live actors (keyed by `actor.id`, global Quartz points).
    @Published public private(set) var actorArmGeometries: [String: StretchyArmGeometry] = [:]

    public func setPointerStyle(_ style: PointerStyle, persist: Bool = true) {
        if pointerStyle != style {
            pointerStyle = style
            if style != .stretchyArm {
                companionArmGeometry = nil
                actorArmGeometries = [:]
            }
        }
        if persist {
            style.save(to: defaults)
        }
    }

    public func triggerCompanionPoke(strength: CGFloat = 1.0) {
        companionArmState.triggerPoke(strength: strength)
    }

    public func triggerActorPoke(actorID: String, strength: CGFloat = 1.0) {
        var st = actorArmStates[actorID] ?? StretchyArmSpringState()
        st.triggerPoke(strength: strength)
        actorArmStates[actorID] = st
    }

    public var visiblePlacedItems: [PlacedItem] {
        guard !actorFilter.isEmpty else { return placedItems }
        return placedItems.filter { actorFilter.contains($0.made_by.lowercased()) }
    }

    public func setPlacedItems(_ items: [PlacedItem]) {
        placedItems = items
    }
    @Published public private(set) var burstStart: Double?
    /// Latest click press feedback timestamp & target (drives crisp pointer press scale bounce; zero legacy red ripple).
    @Published public private(set) var clickPress: (point: CGPoint, time: Double)?

    public var followPointer = false
    /// Global frame of the visible pill (for click routing), set by the view.
    public var pillRect: CGRect?
    private var pillRectsByDisplay: [CGDirectDisplayID: CGRect] = [:]
    /// Global Quartz frames of interactive floating actor cursor/avatar badges, keyed by `actor.id`.
    public private(set) var actorBadgeRects: [String: CGRect] = [:]
    private var actorBadgeRectsByDisplay: [CGDirectDisplayID: [String: CGRect]] = [:]
    /// Invoked when the user clicks (`expandMessage: false`) or right-clicks (`expandMessage: true`) a floating actor cursor badge.
    public var onActorBadgeInteract: ((ActorSeen, CGRect, Bool) -> Void)?
    /// Invoked when the user hovers over or exits a floating actor cursor badge (`hovering: true/false`).
    public var onActorBadgeHover: ((ActorSeen, CGRect, Bool) -> Void)?

    /// UserDefaults key for the user-dragged floating listening pill offset.
    public static let floatingPillOffsetKey = "xdive.floatingPillOffset"
    public static let floatingPillEdgeMargin: CGFloat = 12
    public static let floatingPillDefaultBottomInset: CGFloat = 44

    /// User-chosen screen offset from the floating listening pill's default anchor, persisted across launches.
    @Published public var floatingPillOffset: CGSize = .zero
    /// True while the user is actively dragging the floating pill so the overlay panel stays mouse-capturing.
    @Published public var isDraggingPill = false
    public var onFloatingPillOffsetChanged: ((CGSize) -> Void)?

    public var hasCustomFloatingPillOffset: Bool {
        abs(floatingPillOffset.width) > 0.5 || abs(floatingPillOffset.height) > 0.5
    }

    public var onStop: (() -> Void)?
    public var onResume: (() -> Void)?
    public var onConfirm: ((String, Bool) -> Void)?
    /// State to return to when a transient `.done` or `.error` badge clears after 4 s.
    /// Defaults to `.idle`; `AppState` returns `.listening` while the mic remains open
    /// in hands-free always-on local Live or Live mode.
    public var restingState: () -> BuddyState = { .idle }

    private let defaults: UserDefaults
    var flight: Flight?
    var landing: [(Double, () -> Void)] = []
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
    private var actorArmStates: [String: StretchyArmSpringState] = [:]
    private var actorCursorGlides: [String: CursorGlideState] = [:]
    private var cursorVisibilityCancellable: AnyCancellable?

    public init(defaults: UserDefaults = .standard, cursorVisibility: AgentCursorVisibilityStore? = nil) {
        self.defaults = defaults
        if let explicitStore = cursorVisibility {
            self.cursorVisibility = explicitStore
        } else if defaults === UserDefaults.standard {
            self.cursorVisibility = .shared
        } else {
            self.cursorVisibility = AgentCursorVisibilityStore(defaults: defaults)
        }
        self.floatingPillOffset = Self.loadFloatingPillOffset(from: defaults)
        self.pointerStyle = PointerStyle.load(from: defaults)
        let p = Displays.pointer
        pose.tip = CGPoint(x: p.x + Theme.Buddy.restOffset.width, y: p.y + Theme.Buddy.restOffset.height)
        self.cursorVisibilityCancellable = self.cursorVisibility.objectWillChange.sink { [weak self] _ in
            self?.actorCursorsDirty = true
            self?.objectWillChange.send()
        }
    }

    // MARK: - Floating pill layout, clamping & persistence

    public static func loadFloatingPillOffset(from defaults: UserDefaults) -> CGSize {
        guard let dict = defaults.dictionary(forKey: floatingPillOffsetKey),
              let dx = (dict["dx"] as? NSNumber)?.doubleValue,
              let dy = (dict["dy"] as? NSNumber)?.doubleValue,
              dx.isFinite, dy.isFinite else {
            return .zero
        }
        return CGSize(width: dx, height: dy)
    }

    public static func saveFloatingPillOffset(_ offset: CGSize, to defaults: UserDefaults) {
        if abs(offset.width) <= 0.5 && abs(offset.height) <= 0.5 {
            defaults.removeObject(forKey: floatingPillOffsetKey)
        } else {
            defaults.set(["dx": Double(offset.width), "dy": Double(offset.height)], forKey: floatingPillOffsetKey)
        }
    }

    /// Default screen-local anchor center for the floating listening pill inside `visibleFrame`.
    public static func defaultFloatingPillAnchor(in visibleFrame: CGRect) -> CGPoint {
        CGPoint(
            x: visibleFrame.midX,
            y: visibleFrame.maxY - floatingPillDefaultBottomInset
        )
    }

    /// Clamps a candidate pill center inside `visibleFrame` so the entire pill stays comfortably on screen.
    public static func clampFloatingPillCenter(
        _ proposed: CGPoint,
        pillSize: CGSize,
        in visibleFrame: CGRect,
        margin: CGFloat = floatingPillEdgeMargin
    ) -> CGPoint {
        let halfW = max(0, pillSize.width * 0.5)
        let halfH = max(0, pillSize.height * 0.5)
        let minX = visibleFrame.minX + halfW + margin
        let maxX = visibleFrame.maxX - halfW - margin
        let minY = visibleFrame.minY + halfH + margin
        let maxY = visibleFrame.maxY - halfH - margin

        let clampedX = minX <= maxX ? min(maxX, max(minX, proposed.x)) : visibleFrame.midX
        let clampedY = minY <= maxY ? min(maxY, max(minY, proposed.y)) : visibleFrame.midY
        return CGPoint(x: clampedX, y: clampedY)
    }

    /// Computes both the clamped screen-local center and effective offset from `anchor`.
    public static func clampedFloatingPillPosition(
        anchor: CGPoint,
        offset: CGSize,
        pillSize: CGSize,
        in visibleFrame: CGRect,
        margin: CGFloat = floatingPillEdgeMargin
    ) -> (center: CGPoint, offset: CGSize) {
        let proposed = CGPoint(x: anchor.x + offset.width, y: anchor.y + offset.height)
        let clamped = clampFloatingPillCenter(proposed, pillSize: pillSize, in: visibleFrame, margin: margin)
        return (
            center: clamped,
            offset: CGSize(width: clamped.x - anchor.x, height: clamped.y - anchor.y)
        )
    }

    public func setFloatingPillOffset(_ offset: CGSize, persist: Bool = true) {
        let clean = CGSize(
            width: offset.width.isFinite ? offset.width : 0,
            height: offset.height.isFinite ? offset.height : 0
        )
        if floatingPillOffset != clean {
            floatingPillOffset = clean
            onFloatingPillOffsetChanged?(clean)
        }
        if persist {
            Self.saveFloatingPillOffset(clean, to: defaults)
        }
    }

    public func resetFloatingPillPosition() {
        setFloatingPillOffset(.zero, persist: true)
    }

    /// Updates the hit-test rectangle reported by a single display without letting another display clobber it.
    public func setPillRect(_ rect: CGRect?, for displayID: CGDirectDisplayID) {
        if let rect, !rect.isNull, !rect.isEmpty {
            pillRectsByDisplay[displayID] = rect
        } else {
            pillRectsByDisplay.removeValue(forKey: displayID)
        }
        pillRect = pillRectsByDisplay.values.first
    }

    /// Updates global hit-test rectangles for interactive floating actor badges on one display.
    public func setActorBadgeRects(_ rects: [String: CGRect], for displayID: CGDirectDisplayID) {
        let valid = rects.filter { !$0.value.isNull && !$0.value.isEmpty }
        if valid.isEmpty {
            actorBadgeRectsByDisplay.removeValue(forKey: displayID)
        } else {
            actorBadgeRectsByDisplay[displayID] = valid
        }
        var merged: [String: CGRect] = [:]
        for map in actorBadgeRectsByDisplay.values {
            for (k, v) in map { merged[k] = v }
        }
        actorBadgeRects = merged
    }

    public static var now: Double { CACurrentMediaTime() }

    // MARK: - Commands from the session

    public func setLabel(_ label: String, detail: String? = nil) {
        let s = BuddyState(label: label)
        set(state: s, text: s == .working ? String((detail ?? label).prefix(28)) : (s == .idle ? "" : label))
    }

    public func set(state s: BuddyState, text: String? = nil) {
        let changed = s != state
        state = s
        labelText = text ?? s.word
        if changed {
            lastStateChange = Self.now
            Announcer.shared.announce("xdive is \(labelText.isEmpty ? "idle" : labelText)")
        }
        errorStart = s == .error ? Self.now : nil
        if s == .done { burstStart = Self.now }
        stateReset = (s == .error || s == .done) ? Self.now + 4 : nil
        if s != .waiting, let c = confirm {
            // Never drop a pending confirmation silently: the brain is blocked
            // on the reply. Leaving the waiting state answers no.
            confirm = nil
            cancelPreview()  // the previewed line will not run
            onConfirm?(c.id, false)
        }
    }

    /// A few plain words on the pill: 40 characters at most, never cut mid-word.
    public func showError(_ text: String) { set(state: .error, text: CompanionNotice.fit(text)) }

    public func say(_ text: String) { bubble = Bubble(text: text, style: .say, start: Self.now) }
    public func transcript(_ text: String) { bubble = Bubble(text: text, style: .transcript, start: Self.now) }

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
        confirmationTier: ConfirmationTier = .standard
    ) {
        confirm = Confirm(
            id: id,
            summary: summary,
            total: max(1, countdown),
            start: clock(),
            confirmationTier: confirmationTier
        )
        set(state: .waiting, text: "Waiting for you")
        Announcer.shared.announce(Self.confirmWords(summary, seconds: Int(countdown)), high: true)
    }

    /// For screen readers. No answer means no, so it must not sound like it goes ahead by itself.
    static func confirmWords(_ summary: String, seconds: Int) -> String {
        "xdive wants your OK to \(summary.lowercased()). It is canceled in \(seconds) seconds if you do nothing."
    }

    /// A "no" always counts. A "yes" counts only from the user: never in the
    /// first `approveSettle` seconds, never from input xdive posted.
    public func answerConfirm(_ approved: Bool, source: ConfirmSource = .program) {
        guard let c = confirm else { return }
        if approved {
            if let why = Self.approvalRefusal(sinceShown: clock() - c.start, injected: injectedReason()) {
                onLog?("confirmation \(c.id): approval by \(source.rawValue) ignored: \(why)")
                return
            }
            onLog?("confirmation \(c.id) approved (\(source.rawValue))")
        }
        confirm = nil
        if !approved { cancelPreview() }  // declined or timed out: the previewed line will not run
        onConfirm?(c.id, approved)
        set(state: approved ? .working : .idle)
    }

    public func hoverConfirm(_ inside: Bool) {
        guard var c = confirm else { return }
        let t = Self.now
        if inside, c.hoverStart == nil { c.hoverStart = t }
        if !inside, let h = c.hoverStart { c.pausedFor += t - h; c.hoverStart = nil }
        confirm = c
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
    /// Whether the current flight ends with a crisp pointer press scale bounce.
    var flightTriggersPress = true

    /// The gate is deciding a line that acts at `target`: fly there now, as
    /// feedback only. No press bounce on landing; the line itself, if it comes,
    /// flies again with the normal `fly(to:)`.
    public func preview(to target: CGPoint) {
        fly(to: target)
        flightTriggersPress = false
        previewing = true
    }

    /// The previewed line will not run (blocked, declined, timed out, stopped,
    /// or dropped by the brain): end the flight and go back to the pointer,
    /// instead of staying parked on a target nothing acts on. No click press bounce.
    public func cancelPreview(pointer: CGPoint = Displays.pointer) {
        guard previewing else { return }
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
        flightTriggersPress = false
    }

    /// Fly the tip to a global point; `then` runs 50 ms after landing (the click).
    /// Also glides the acting agent's persistent on-screen cursor to `target` so it stays visibly parked there.
    public func fly(to target: CGPoint, then: (() -> Void)? = nil) {
        let t = Self.now
        holdUntil = nil
        previewing = false
        flightTriggersPress = true
        if let actingID = primaryActingActorID() {
            glideActorCursor(actorID: actingID, to: target, at: t, triggerPressOnArrival: true)
        }
        if Theme.Motion.reduce {
            pose.tip = target
            flight = nil
            if let then { landing.append((t + 0.15, then)) }
            return
        }
        flight = Flight.plan(from: pose.tip, to: target, at: t)
        if let then, let f = flight { landing.append((f.startTime + f.duration + 0.05, then)) }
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

    /// Async variant for the executor: returns once the Drop has landed.
    public func flyAndLand(to target: CGPoint) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { self.fly(to: target) { c.resume() } }
        }
    }

    /// Triggers a subtle crisp cursor press scale bounce at `p` (zero legacy red water-droplet ring).
    public func triggerClickPress(at p: CGPoint, now t: Double = BuddyModel.now) {
        clickPress = (p, t)
        if let actingID = primaryActingActorID() {
            triggerActorCursorPress(actorID: actingID, at: t)
        }
        if pointerStyle == .stretchyArm {
            companionArmState.triggerPoke(strength: 1.0)
        }
    }

    // MARK: - Frame step

    public func advance(pointer: CGPoint, now t: Double = BuddyModel.now) {
        let dt = lastAdvance == 0 ? 1.0 / 60 : min(0.05, t - lastAdvance)
        lastAdvance = t
        // Time-out means no. It can move the companion back, so it comes before this step's copy of the pose.
        if let c = confirm, c.remaining(at: t) <= 0 { answerConfirm(false) }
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
                if flightTriggersPress { triggerClickPress(at: f.end, now: t) }
            }
        } else if followPointer && state != .working && state != .waiting && !(holdUntil.map { t < $0 } ?? false) {
            // Critically-damped-ish spring toward pointer + rest offset.
            let target = CGPoint(x: pointer.x + Theme.Buddy.restOffset.width, y: pointer.y + Theme.Buddy.restOffset.height)
            let k = 120.0, damp = 2 * sqrt(k) * 0.72
            let ax = k * (target.x - p.tip.x) - damp * velocity.x
            let ay = k * (target.y - p.tip.y) - damp * velocity.y
            velocity = CGPoint(x: velocity.x + ax * dt, y: velocity.y + ay * dt)
            p.tip = CGPoint(x: p.tip.x + velocity.x * dt, y: p.tip.y + velocity.y * dt)
        }
        // landing callbacks
        if !landing.isEmpty {
            let due = landing.filter { $0.0 <= t }
            landing.removeAll { $0.0 <= t }
            due.forEach { $0.1() }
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

        // Step persistent smoothly-gliding multiplayer cursors (strictly 0 Hz work when parked and unchanged).
        var cursorsAnimating = false
        var cachedViewport: CGRect?
        func resolveViewport() -> CGRect {
            if let cachedViewport { return cachedViewport }
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            let vp = (mainBounds.width > 120 && mainBounds.height > 120)
                ? mainBounds
                : CGRect(x: 0, y: 0, width: 1440, height: 900)
            cachedViewport = vp
            return vp
        }
        if actorCursorsDirty || hasActiveActorCursorGlides {
            let viewport = resolveViewport()
            let currentVisibleActors = visibleCursorActors
            var nextRenderedCursors: [String: RenderedActorCursor] = [:]
            var visibleIDs: Set<String> = []
            for (idx, actor) in currentVisibleActors.enumerated() {
                guard let desired = cursorAnchor(for: actor, index: idx, defaultBounds: viewport) else { continue }
                visibleIDs.insert(actor.id)
                var glide = actorCursorGlides[actor.id] ?? CursorGlideState(initialPoint: desired)
                if glide.flight == nil, hypot(glide.target.x - desired.x, glide.target.y - desired.y) > 0.5 {
                    glide.glide(to: desired, at: t, triggerPressOnArrival: false)
                }
                let stepped = glide.advance(dt: dt, now: t)
                actorCursorGlides[actor.id] = glide
                if stepped.animating { cursorsAnimating = true }
                nextRenderedCursors[actor.id] = RenderedActorCursor(
                    actorID: actor.id,
                    point: stepped.point,
                    pressScale: stepped.pressScale
                )
            }
            if actorCursorGlides.count > visibleIDs.count {
                actorCursorGlides = actorCursorGlides.filter { visibleIDs.contains($0.key) }
            }
            if renderedActorCursors != nextRenderedCursors {
                renderedActorCursors = nextRenderedCursors
            }
            hasActiveActorCursorGlides = cursorsAnimating
            actorCursorsDirty = false
        }

        // Step 3-part Stretchy Pointing Arm springs when stretchy_arm mode is active (identical for humans & AI actors).
        var stretchyActive = false
        if pointerStyle == .stretchyArm && visible {
            let viewport = resolveViewport()
            let currentVisibleActors = visibleCursorActors
            let companionTarget = followPointer || flight != nil || tracePath != nil || holdUntil != nil
                ? p.tip
                : pointer
            let nextComp = companionArmState.advance(target: companionTarget, in: viewport, dt: dt)
            if companionArmGeometry != nextComp {
                companionArmGeometry = nextComp
                stretchyActive = true
            }

            var nextActorGeoms: [String: StretchyArmGeometry] = [:]
            for (idx, actor) in currentVisibleActors.enumerated() {
                guard let anchor = renderedActorCursors[actor.id]?.point ?? cursorAnchor(for: actor, index: idx, defaultBounds: viewport) else { continue }
                var st = actorArmStates[actor.id] ?? StretchyArmSpringState()
                let geom = st.advance(target: anchor, in: viewport, dt: dt)
                actorArmStates[actor.id] = st
                nextActorGeoms[actor.id] = geom
            }
            if actorArmGeometries != nextActorGeoms {
                actorArmGeometries = nextActorGeoms
                stretchyActive = true
            }
        }

        // Only publish `pose` when geometry or time-driven overlay surfaces actually need a redraw,
        // avoiding 60 Hz full-overlay invalidations while calmly idle or listening.
        let poseMoved = p.tip != pose.tip || p.tilt != pose.tilt || p.scale != pose.scale
            || p.clickPressScale != pose.clickPressScale || p.shake != pose.shake
        let needsTimeTick = bubble != nil || confirm != nil || !ink.isEmpty
            || clickPress != nil || burstStart != nil || flight != nil
            || tracePath != nil || errorStart != nil || state == .thinking || stretchyActive || cursorsAnimating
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
