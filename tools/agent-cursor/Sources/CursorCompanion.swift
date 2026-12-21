// On-screen actor cursors (adopted from OpenSkydive, MIT, see LICENSE-OpenSkydive; upgraded with
// step bubble, smooth 60fps cubic Bézier curved flight, N × N visibility filtering, and infinitely
// customizable per-actor skins loaded from read-data/cursor-collection.json).
// Every actor (human, AI, script, raccoon) is treated identically. The real pointer never moves.
import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class CursorCompanion {
    private var cursors: [String: AgentCursor] = [:]
    private let defaultIdleTimeout: Double = 3.5

    // Persistent per-actor state (survives idle fade-outs and visibility hides)
    private var lastPositions: [String: NSPoint] = [:]
    private var actorGroups: [String: Set<String>] = [:]
    private var actorCursorKinds: [String: String] = [:]
    private var actorSkinSpecs: [String: CursorSkinSpec] = [:]
    private var actorTints: [String: CursorTint] = [:]
    private var actorPersist: [String: Bool] = [:]
    private var actorIdleTimeouts: [String: Double] = [:]
    private var actorDisplayNames: [String: String] = [:]
    private var actorLastText: [String: String] = [:]
    private var actorBowFlip: [String: Bool] = [:]
    private var actorActive: Set<String> = []
    private var nextSlot: Int = 0

    let collection: CursorCollection
    let visibility = VisibilityFilter()
    private let trailOverlay = CursorTrailOverlay()
    private var visibilityExpireWork: DispatchWorkItem?

    init(collection: CursorCollection = CursorCollection.load()) {
        self.collection = collection
    }

    /// Moves or creates the cursor for `id` so its pointer tip glides along a cubic Bézier curve
    /// to `point` (top-left main-screen points). Hidden actors still update their live state silently.
    func follow(
        id: String,
        agent: String,
        point: CGPoint?,
        text: String,
        preset: String? = nil,
        skin: CursorSkinSpec? = nil,
        colourHex: String? = nil,
        groups: [String]? = nil,
        cursorKind: String? = nil,
        persist: Bool? = nil,
        idleTimeout: Double? = nil,
        duration: Double? = nil
    ) {
        actorDisplayNames[id] = agent
        actorLastText[id] = text
        actorActive.insert(id)

        if let colourHex, let customTint = CursorTint.fromHex(colourHex) {
            actorTints[id] = customTint
        }
        if let groups {
            actorGroups[id] = normalizedGroups(groups)
        }
        if let cursorKind {
            actorCursorKinds[id] = cursorKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let persist {
            actorPersist[id] = persist
        }
        if let idleTimeout {
            actorIdleTimeouts[id] = idleTimeout
        }
        if preset != nil || skin != nil {
            mergeSkin(id: id, preset: preset, skin: skin)
        }

        let targetAppKitPoint: NSPoint? = point.map { Self.toAppKitPoint($0) }
        let resolvedSkin = resolveSkin(id: id, agent: agent)
        let shouldPersist = actorPersist[id] ?? false
        let timeout = actorIdleTimeouts[id] ?? defaultIdleTimeout
        let visibleNow = isActorVisible(id: id)

        if !visibleNow {
            // Update live position & state silently so turning visibility back ON shows it here immediately.
            if let target = targetAppKitPoint {
                lastPositions[id] = target
            }
            if let existing = cursors[id] {
                existing.updateSilently(
                    agent: agent,
                    text: text,
                    skin: resolvedSkin,
                    targetPoint: targetAppKitPoint
                )
            }
            trailOverlay.clear(actorId: id)
            return
        }

        let cursor = cursors[id] ?? makeCursor(id: id, agent: agent, skin: resolvedSkin)
        let startHint = lastPositions[id]
        let bowSign: CGFloat = (actorBowFlip[id] ?? false) ? -1.0 : 1.0
        if targetAppKitPoint != nil {
            actorBowFlip[id] = !(actorBowFlip[id] ?? false)
        }

        cursor.follow(
            agent: agent,
            targetPoint: targetAppKitPoint,
            lastKnownPoint: startHint,
            text: text,
            skin: resolvedSkin,
            persist: shouldPersist,
            idleTimeout: timeout,
            bowSign: bowSign,
            durationOverride: duration
        )
    }

    /// Updates an actor's skin, preset, groups, or persistence without moving it.
    func style(
        id: String,
        agent: String,
        preset: String? = nil,
        skin: CursorSkinSpec? = nil,
        groups: [String]? = nil,
        persist: Bool? = nil,
        idleTimeout: Double? = nil
    ) {
        actorDisplayNames[id] = agent
        if let groups {
            actorGroups[id] = normalizedGroups(groups)
        }
        if let persist {
            actorPersist[id] = persist
        }
        if let idleTimeout {
            actorIdleTimeouts[id] = idleTimeout
        }
        mergeSkin(id: id, preset: preset, skin: skin)

        let resolvedSkin = resolveSkin(id: id, agent: agent)
        if let existing = cursors[id] {
            existing.applyStyle(
                agent: agent,
                skin: resolvedSkin,
                persist: actorPersist[id] ?? false,
                idleTimeout: actorIdleTimeouts[id] ?? defaultIdleTimeout
            )
        }
        reconcileVisibility(for: id)
    }

    /// Assigns N×N visibility groups for an actor.
    func setGroups(id: String, groups: [String]) {
        actorGroups[id] = normalizedGroups(groups)
        reconcileVisibility(for: id)
    }

    /// Applies an open-DATA N x N visibility rule (`all`, `none`, `only`, `hide`, `show`),
    /// optionally filtering by `cursorKinds` (e.g. `["gaze"]`) and time-windowed via `until`.
    func setVisibility(
        mode: VisibilityMode,
        actors: [String]?,
        groups: [String]?,
        cursorKinds: [String]? = nil,
        until: TimeInterval?
    ) {
        let now = Date().timeIntervalSince1970
        let nextExpiry = visibility.update(
            mode: mode,
            actors: actors,
            groups: groups,
            cursorKinds: cursorKinds,
            until: until,
            now: now
        )
        scheduleVisibilityExpiry(nextExpiry, now: now)
        reconcileAllVisibility()
    }

    /// Shortens the dismiss timer for one actor's cursor without disturbing other active actors.
    func dismiss(id: String, after seconds: Double) {
        actorActive.remove(id)
        trailOverlay.clear(actorId: id)
        cursors[id]?.dismiss(after: seconds)
    }

    /// Scripted-screenshot preview helper.
    func preview() {
        guard let screen = NSScreen.main else { return }
        let top = (NSScreen.screens.first?.frame.height ?? screen.frame.height) - screen.visibleFrame.maxY
        let agents = ["Claude Code", "DeepSeek", "Codex", "WorkBuddy", "Grok Bot", "xdive"]
        for (i, agent) in agents.enumerated() {
            let point = CGPoint(x: screen.visibleFrame.midX - 260 + CGFloat(i % 3) * 200, y: top + 200 + CGFloat(i / 3) * 90)
            follow(id: "preview-\(i)", agent: agent, point: point, text: "")
        }
    }

    /// The actor's colour when it is alone on screen (its theme colour); see CursorTint.
    static func accentColor(for agent: String) -> Color {
        CursorTint.preferred(for: agent).color
    }

    // MARK: - Private helpers

    private static func toAppKitPoint(_ topLeftPoint: CGPoint) -> NSPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSPoint(x: topLeftPoint.x, y: primaryHeight - topLeftPoint.y)
    }

    private func normalizedGroups(_ groups: [String]) -> Set<String> {
        Set(groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private func mergeSkin(id: String, preset: String?, skin: CursorSkinSpec?) {
        var base: CursorSkinSpec
        if let presetName = preset, let presetSpec = collection.preset(named: presetName) {
            base = presetSpec
        } else {
            base = actorSkinSpecs[id] ?? CursorSkinSpec()
        }
        if let skin {
            base = base.merging(skin)
        }
        actorSkinSpecs[id] = base
    }

    private func tintFor(id: String, agent: String) -> CursorTint {
        if let existing = actorTints[id] {
            return existing
        }
        let taken = cursors.values.map(\.tint)
        let assigned = CursorTint.assign(agent: agent, taken: taken, cursorId: id, slot: nextSlot)
        actorTints[id] = assigned
        return assigned
    }

    private func resolveSkin(id: String, agent: String) -> ResolvedCursorSkin {
        let tint = tintFor(id: id, agent: agent)
        return ResolvedCursorSkin.resolve(spec: actorSkinSpecs[id], fallbackTint: tint)
    }

    private func isActorVisible(id: String) -> Bool {
        let groups = actorGroups[id] ?? []
        let kind = actorCursorKinds[id]
        if !visibility.isVisible(actor: id, groups: groups, cursorKind: kind) {
            return false
        }
        if let actorName = actorDisplayNames[id], actorName != id {
            return visibility.isVisible(actor: actorName, groups: groups, cursorKind: kind)
        }
        return true
    }

    private func makeCursor(id: String, agent: String, skin: ResolvedCursorSkin) -> AgentCursor {
        let slot = nextSlot
        nextSlot += 1
        let tint = tintFor(id: id, agent: agent)
        let cursor = AgentCursor(
            id: id,
            agent: agent,
            tint: tint,
            skin: skin,
            slot: slot,
            trailOverlay: trailOverlay,
            onPositionChange: { [weak self] pos in
                self?.lastPositions[id] = pos
            },
            onDismiss: { [weak self] in
                self?.cursors.removeValue(forKey: id)
                self?.trailOverlay.clear(actorId: id)
            }
        )
        cursors[id] = cursor
        return cursor
    }

    private func scheduleVisibilityExpiry(_ nextExpiry: TimeInterval?, now: TimeInterval) {
        visibilityExpireWork?.cancel()
        visibilityExpireWork = nil
        guard let nextExpiry else { return }
        let delay = max(0.02, nextExpiry - now)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let t = Date().timeIntervalSince1970
            self.visibility.pruneExpired(at: t)
            self.reconcileAllVisibility()
            self.scheduleVisibilityExpiry(self.visibility.nextExpiration(at: t), now: t)
        }
        visibilityExpireWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reconcileAllVisibility() {
        let allIds = Set(cursors.keys).union(actorActive).union(lastPositions.keys)
        for id in allIds {
            reconcileVisibility(for: id)
        }
    }

    private func reconcileVisibility(for id: String) {
        let visible = isActorVisible(id: id)
        if !visible {
            trailOverlay.clear(actorId: id)
            if let existing = cursors[id] {
                existing.hideForVisibilityFilter()
            }
            return
        }

        // Visible: if the actor is active and has a live position, reveal immediately at its live coordinates!
        if let existing = cursors[id] {
            if let pos = lastPositions[id] {
                let agent = actorDisplayNames[id] ?? id
                let skin = resolveSkin(id: id, agent: agent)
                existing.revealAfterVisibilityFilter(
                    at: pos,
                    agent: agent,
                    text: actorLastText[id] ?? "",
                    skin: skin,
                    persist: actorPersist[id] ?? false,
                    idleTimeout: actorIdleTimeouts[id] ?? defaultIdleTimeout
                )
            }
        } else if actorActive.contains(id), let pos = lastPositions[id] {
            let agent = actorDisplayNames[id] ?? id
            let skin = resolveSkin(id: id, agent: agent)
            let cursor = makeCursor(id: id, agent: agent, skin: skin)
            cursor.revealAfterVisibilityFilter(
                at: pos,
                agent: agent,
                text: actorLastText[id] ?? "",
                skin: skin,
                persist: actorPersist[id] ?? false,
                idleTimeout: actorIdleTimeouts[id] ?? defaultIdleTimeout
            )
        }
    }
}

private final class CursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class AgentCursor {
    private let id: String
    private let panel: CursorPanel
    private let state: AgentCursorState
    private let slot: Int
    let tint: CursorTint
    private let trailOverlay: CursorTrailOverlay
    private let onPositionChange: (NSPoint) -> Void
    private let onDismiss: () -> Void
    private var hideWork: DispatchWorkItem?
    private var cleanupWork: DispatchWorkItem?

    // 60fps cubic Bézier flight driver
    private var currentTip: NSPoint?
    private var activeFlight: BezierFlight?
    private var flightTimer: DispatchSourceTimer?
    private var suppressedByFilter: Bool = false

    static let glyphSize = NSSize(width: 340, height: 140)
    /// Transparent margin around the glyph so coloured glow, scaled shapes, and blur fade-out never clip.
    static let pad: CGFloat = 44
    static let size = NSSize(width: glyphSize.width + pad * 2, height: glyphSize.height + pad * 2)
    /// Pointer tip offset from the panel's top-left corner (matches AgentCursorGlyph tip at (9, 9)).
    static let tipOffset = CGPoint(x: pad + 9, y: pad + 9)
    static let disappearDuration: Double = 0.42

    init(
        id: String,
        agent: String,
        tint: CursorTint,
        skin: ResolvedCursorSkin,
        slot: Int,
        trailOverlay: CursorTrailOverlay,
        onPositionChange: @escaping (NSPoint) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.id = id
        self.tint = tint
        self.slot = slot
        self.trailOverlay = trailOverlay
        self.onPositionChange = onPositionChange
        self.onDismiss = onDismiss
        let seed = Double(slot) * 1.73 + Double(abs(agent.hashValue % 100)) * 0.0628
        let state = AgentCursorState(agent: agent, skin: skin, phaseSeed: seed)
        self.state = state
        panel = CursorPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: LocalizedRoot { AgentCursorView(state: state) })
    }

    func follow(
        agent: String,
        targetPoint: NSPoint?,
        lastKnownPoint: NSPoint?,
        text: String,
        skin: ResolvedCursorSkin,
        persist: Bool,
        idleTimeout: Double,
        bowSign: CGFloat,
        durationOverride: Double?
    ) {
        hideWork?.cancel()
        cleanupWork?.cancel()
        suppressedByFilter = false

        state.agent = agent
        state.text = text
        state.skin = skin

        let wasVisible = panel.isVisible && state.presence != .hidden
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if let p1 = targetPoint {
            // Determine organic start position `p0` so the cursor NEVER teleports abruptly!
            let startPos: NSPoint
            if let live = currentTip {
                startPos = live
            } else if let remembered = lastKnownPoint {
                startPos = remembered
            } else if !reduceMotion {
                // First-ever appearance: emerge softly from a nearby gentle entry point into `p1`.
                let angle = Double(slot % 6) * (.pi / 3.0) + 0.65
                startPos = NSPoint(
                    x: p1.x + CGFloat(cos(angle) * 44.0),
                    y: p1.y - CGFloat(sin(angle) * 32.0)
                )
            } else {
                startPos = p1
            }

            if !wasVisible {
                placeImmediately(at: startPos)
            }
            if reduceMotion {
                stopFlight()
                placeImmediately(at: p1)
                state.flightTilt = 0
            } else {
                startBezierFlight(from: startPos, to: p1, bowSign: bowSign, durationOverride: durationOverride)
            }
        } else if !wasVisible {
            let fallback: NSPoint
            if let remembered = lastKnownPoint {
                fallback = remembered
            } else {
                let m = NSEvent.mouseLocation
                let step = CGFloat(slot % 4)
                fallback = NSPoint(x: m.x + 36 + step * 24, y: m.y - 36 - step * 28)
            }
            placeImmediately(at: fallback)
        }

        panel.orderFrontRegardless()
        if !wasVisible {
            panel.layoutIfNeeded()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.suppressedByFilter, self.state.presence == .hidden else { return }
                self.state.presence = .visible
            }
        } else if state.presence != .visible {
            state.presence = .visible
        }

        scheduleIdleDismiss(persist: persist, idleTimeout: idleTimeout)
    }

    func applyStyle(agent: String, skin: ResolvedCursorSkin, persist: Bool, idleTimeout: Double) {
        state.agent = agent
        state.skin = skin
        if panel.isVisible && !suppressedByFilter {
            scheduleIdleDismiss(persist: persist, idleTimeout: idleTimeout)
        }
    }

    func updateSilently(agent: String, text: String, skin: ResolvedCursorSkin, targetPoint: NSPoint?) {
        stopFlight()
        state.agent = agent
        state.text = text
        state.skin = skin
        if let p = targetPoint {
            currentTip = p
            onPositionChange(p)
        }
        if panel.isVisible {
            panel.orderOut(nil)
        }
        suppressedByFilter = true
    }

    func hideForVisibilityFilter() {
        hideWork?.cancel()
        cleanupWork?.cancel()
        if let flight = activeFlight {
            // Preserve the destination coordinate as the live position while hidden.
            currentTip = flight.p1
            onPositionChange(flight.p1)
        }
        stopFlight()
        suppressedByFilter = true
        state.flightTilt = 0
        if panel.isVisible {
            panel.orderOut(nil)
        }
        state.presence = .hidden
    }

    func revealAfterVisibilityFilter(
        at point: NSPoint,
        agent: String,
        text: String,
        skin: ResolvedCursorSkin,
        persist: Bool,
        idleTimeout: Double
    ) {
        guard suppressedByFilter || !panel.isVisible else { return }
        hideWork?.cancel()
        cleanupWork?.cancel()
        suppressedByFilter = false
        state.agent = agent
        state.text = text
        state.skin = skin
        state.flightTilt = 0
        placeImmediately(at: point)
        panel.orderFrontRegardless()
        panel.layoutIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suppressedByFilter else { return }
            self.state.presence = .visible
        }
        scheduleIdleDismiss(persist: persist, idleTimeout: idleTimeout)
    }

    func dismiss(after seconds: Double) {
        hideWork?.cancel()
        cleanupWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stopFlight()
            self.state.flightTilt = 0
            self.state.presence = .disappearing
            let finish = DispatchWorkItem { [weak self] in
                guard let self, self.state.presence == .disappearing else { return }
                self.panel.orderOut(nil)
                self.onDismiss()
            }
            self.cleanupWork = finish
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.disappearDuration + 0.04, execute: finish)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.0, seconds), execute: work)
    }

    // MARK: - 60fps Cubic Bézier Flight Engine

    private func scheduleIdleDismiss(persist: Bool, idleTimeout: Double) {
        hideWork?.cancel()
        cleanupWork?.cancel()
        if persist || idleTimeout <= 0 {
            return
        }
        dismiss(after: idleTimeout)
    }

    private func originForTip(_ p: NSPoint) -> NSPoint {
        NSPoint(x: p.x - Self.tipOffset.x, y: p.y - Self.size.height + Self.tipOffset.y)
    }

    private func placeImmediately(at p: NSPoint) {
        currentTip = p
        onPositionChange(p)
        panel.setFrameOrigin(originForTip(p))
    }

    private func startBezierFlight(from p0: NSPoint, to p1: NSPoint, bowSign: CGFloat, durationOverride: Double?) {
        let now = CACurrentMediaTime()
        let flight = BezierFlight.make(from: p0, to: p1, now: now, bowSign: bowSign, durationOverride: durationOverride)
        if flight.distance < 1.0 {
            stopFlight()
            placeImmediately(at: p1)
            state.flightTilt = 0
            return
        }

        activeFlight = flight
        if flightTimer == nil {
            let src = DispatchSource.makeTimerSource(queue: .main)
            src.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.stepFlight()
                }
            }
            src.resume()
            flightTimer = src
        }
        stepFlight()
    }

    private func stepFlight() {
        guard let flight = activeFlight, !suppressedByFilter else {
            stopFlight()
            return
        }
        let now = CACurrentMediaTime()
        let sample = flight.sample(at: now)

        currentTip = sample.point
        onPositionChange(sample.point)
        panel.setFrameOrigin(originForTip(sample.point))
        state.flightTilt = sample.bankTiltDegrees

        if state.skin.trailStyle != .none && state.presence != .disappearing {
            trailOverlay.emit(
                actorId: id,
                point: sample.point,
                color: state.skin.fillNSColor,
                scale: state.skin.scale,
                style: state.skin.trailStyle
            )
        }

        if sample.finished {
            stopFlight()
            state.flightTilt = 0
        }
    }

    private func stopFlight() {
        activeFlight = nil
        flightTimer?.cancel()
        flightTimer = nil
    }
}

private enum CursorPresence {
    case hidden
    case visible
    case disappearing
}

private final class AgentCursorState: ObservableObject {
    @Published var agent: String
    /// The step the actor is on now, shown in a bubble beside its pointer.
    @Published var text: String = ""
    @Published var skin: ResolvedCursorSkin
    @Published var presence: CursorPresence = .hidden
    /// Velocity-aligned banking tilt during cubic Bézier flight (0 at rest).
    @Published var flightTilt: Double = 0
    let phaseSeed: Double

    init(agent: String, skin: ResolvedCursorSkin, phaseSeed: Double) {
        self.agent = agent
        self.skin = skin
        self.phaseSeed = phaseSeed
    }
}

private struct AgentCursorView: View {
    @ObservedObject var state: AgentCursorState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let panelTipAnchor = UnitPoint(
        x: AgentCursor.tipOffset.x / AgentCursor.size.width,
        y: AgentCursor.tipOffset.y / AgentCursor.size.height
    )

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || state.presence == .hidden)) { ctx in
            let active = !reduceMotion && state.presence != .hidden
            let t = ctx.date.timeIntervalSinceReferenceDate + state.phaseSeed
            let idleSway: Double = active ? (sin(t * 2.8) * 3.2 + sin(t * 5.9 + 1.1) * 1.0) : 0
            let totalTilt: Double = active ? (idleSway + state.flightTilt) : 0
            let glowPulse: Double = active ? (0.90 + 0.14 * sin(t * 2.6)) : 1.0

            AgentCursorGlyph(
                agent: state.agent,
                text: state.text,
                skin: state.skin,
                animationTime: t,
                reduceMotion: reduceMotion,
                glowPulse: glowPulse,
                pointerTilt: totalTilt
            )
            .frame(width: AgentCursor.glyphSize.width, height: AgentCursor.glyphSize.height, alignment: .topLeading)
        }
        .padding(AgentCursor.pad)
        .frame(width: AgentCursor.size.width, height: AgentCursor.size.height, alignment: .topLeading)
        .scaleEffect(presenceScale, anchor: Self.panelTipAnchor)
        .offset(y: presenceOffsetY)
        .blur(radius: presenceBlur)
        .opacity(presenceOpacity)
        .animation(presenceAnimation, value: state.presence)
    }

    private var presenceOpacity: Double {
        state.presence == .visible ? 1 : 0
    }

    private var presenceBlur: CGFloat {
        switch state.presence {
        case .hidden: 9
        case .visible: 0
        case .disappearing: 12
        }
    }

    private var presenceScale: CGFloat {
        guard !reduceMotion else { return 1 }
        return switch state.presence {
        case .hidden: 0.72
        case .visible: 1.0
        case .disappearing: 0.86
        }
    }

    private var presenceOffsetY: CGFloat {
        guard !reduceMotion else { return 0 }
        return switch state.presence {
        case .hidden: 4
        case .visible: 0
        case .disappearing: -3
        }
    }

    private var presenceAnimation: Animation {
        switch state.presence {
        case .visible: .spring(response: 0.34, dampingFraction: 0.78)
        case .disappearing: .easeInOut(duration: AgentCursor.disappearDuration)
        case .hidden: .linear(duration: 0.01)
        }
    }
}
