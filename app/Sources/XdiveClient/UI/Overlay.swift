import AppKit
import Combine
import SwiftUI
import TrillionScreens
import ScreenLookMacChrome
import XdiveCore

/// Transparent panel covering one screen at screen-saver level. Click-through
/// everywhere except over a pill (stop, cancel, now): `OverlayController`
/// turns mouse events on only while the pointer is over one. Never activates
/// xdive. `sharingType = .readOnly` keeps overlays visible to user screenshots
/// (`Cmd+Shift+4`), while AI model capture visibility is enforced by
/// `SCContentFilter` (`OwnWindowFilter`) in `Capture.swift`.
final class OverlayPanel: NSPanel {
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false  // who hears them stays, whatever they hide
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        setFrame(screen.frame, display: false)
    }
    /// Drive mode lets clicks through this window only while it ignores mouse events.
    override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }
    override var canBecomeKey: Bool { true }  // Esc on the confirmation pill
    override var canBecomeMain: Bool { false }

    /// Input xdive posted itself never reaches the pill: the agent cannot
    /// answer its own question.
    override func sendEvent(_ event: NSEvent) {
        if Self.dropsInjected(event.type, event.cgEvent) { return }
        super.sendEvent(event)
    }

    static let inputTypes: Set<NSEvent.EventType> = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
    ]

    static func dropsInjected(_ type: NSEvent.EventType, _ event: CGEvent?) -> Bool {
        inputTypes.contains(type) && InjectedInput.isOurs(event)
    }
}

/// A request belongs to one rendering of one cursor, even on a repeated click.
@MainActor final class CursorContact {
    let point: CGPoint
    var seen = false
    var afterLayout: (() -> Void)?
    init(_ point: CGPoint) { self.point = point }
}

extension View {
    @MainActor func acknowledge(_ request: CursorContact?, at tip: CGPoint, on screen: CGRect) -> some View {
        onChange(of: request.map(ObjectIdentifier.init), initial: true) { _, _ in
            guard let request, tip == request.point, screen.contains(tip), !request.seen else { return }
            request.seen = true
            // The rest of this SwiftUI update must finish before the executor starts.
            if let resume = request.afterLayout { DispatchQueue.main.async { resume() } }
        }
    }
}

struct PillFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if !n.isNull { value = n }
    }
}

/// Isolated leaf view for the on-screen companion orb when visible.
private struct OverlayBuddyOrbLeaf: View {
    @ObservedObject var meter: AudioSignalMeter
    let state: BuddyState
    let poseTime: Double
    let burst: Double?

    var body: some View {
        let reduce = Theme.Motion.reduce
        let animating = (state == .thinking || state == .working) || (state == .listening && meter.level > 0.001)
        let paused = reduce || !animating
        TimelineView(.animation(paused: paused)) { _ in
            let liveTime = paused ? poseTime : BuddyModel.now
            BuddyView(
                state: state,
                micLevel: meter.level,
                micBands: meter.bands,
                time: liveTime,
                breath: 0,
                burst: burst
            )
        }
    }
}

/// Isolated leaf view for the toggleable ON/OFF live eye cursor and 5-point calibration overlay.
/// Mounted inside the ONE existing click-through `OverlayRootView` / `OverlayPanel` (ZERO 2nd overlay window!).
/// Renders open-DATA cursor skins (`reticle`, `soft_dot`, `halo_ring`, or custom JSON skins) ONLY when
/// `gaze.shouldRenderCursorPixels == true`; eye tracking & blink detection continue silently when OFF.
private struct GazeCursorOverlayLeaf: View {
    @ObservedObject var gaze: GazeCursorState
    let origin: CGPoint
    let size: CGSize

    private func local(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - origin.x, y: p.y - origin.y)
    }

    private static func parseHexColor(_ hex: String) -> Color {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return Color.cyan
        }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if gaze.shouldRenderCursorPixels, let pt = gaze.livePoint {
                let p = local(pt)
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)
                if bounds.contains(p) {
                    let skin = gaze.activeSkin
                    let accent = Self.parseHexColor(skin.accentHex)
                    let frozenScale: CGFloat = gaze.isFrozenForOnset ? 1.15 : 1.0

                    if let snap = gaze.snappedTargetFrame {
                        let localSnap = snap.offsetBy(dx: -origin.x, dy: -origin.y)
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(accent.opacity(0.45), lineWidth: 2)
                            .frame(width: localSnap.width + 8, height: localSnap.height + 8)
                            .position(x: localSnap.midX, y: localSnap.midY)
                    }

                    ZStack {
                        if skin.hasGlow {
                            Circle()
                                .fill(
                                    RadialGradient(
                                        colors: [accent.opacity(0.45), accent.opacity(0.12), .clear],
                                        center: .center,
                                        startRadius: 1,
                                        endRadius: CGFloat(max(skin.radiusPx, 14) * 1.6)
                                    )
                                )
                                .frame(width: CGFloat(max(skin.radiusPx, 14) * 3.2), height: CGFloat(max(skin.radiusPx, 14) * 3.2))
                        }
                        if skin.radiusPx > 0 {
                            Circle()
                                .strokeBorder(accent.opacity(gaze.isFrozenForOnset ? 1.0 : 0.85), lineWidth: CGFloat(skin.strokeWidthPx))
                                .frame(width: CGFloat(skin.radiusPx * 2), height: CGFloat(skin.radiusPx * 2))
                        }
                        if skin.dotRadiusPx > 0 {
                            Circle()
                                .fill(skin.radiusPx > 0 ? Color.white : accent)
                                .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: skin.radiusPx > 0 ? 0 : 1))
                                .frame(width: CGFloat(skin.dotRadiusPx * 2), height: CGFloat(skin.dotRadiusPx * 2))
                        }
                        if gaze.holdProgress > 0.01 {
                            Circle()
                                .trim(from: 0, to: CGFloat(min(1, gaze.holdProgress)))
                                .stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: CGFloat((max(skin.radiusPx, 12) + 4) * 2), height: CGFloat((max(skin.radiusPx, 12) + 4) * 2))
                        }
                    }
                    .scaleEffect(frozenScale)
                    .position(p)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// The light the eyes follow while they are measured: the shared light on one thing (`LightOn`), with the ring over it. Mounted inside
/// the ONE existing click-through `OverlayPanel` (ZERO 2nd overlay window, ZERO dim layer & ZERO hit-test interference when
/// `calibrationActive == false`).
struct GazeCalibrationOverlayLeaf: View {
    @ObservedObject var gaze: GazeCursorState
    let size: CGSize

    private static let spotlightCyan = Color(red: 112.0 / 255.0, green: 226.0 / 255.0, blue: 255.0)

    /// Minimal, jargon-free top instruction pill copy.
    static func topPillText(stepIndex: Int, total: Int) -> String {
        let safeTotal = max(1, total)
        let clampedIndex = min(max(0, stepIndex), safeTotal - 1)
        return "Follow the light · Point \(clampedIndex + 1) of \(safeTotal) · Press Esc to cancel"
    }

    static func targetPoint(for stepIndex: Int, in size: CGSize) -> CGPoint {
        let targets = GazeCursorState.fivePointTargets
        let idx = min(max(0, stepIndex), targets.count - 1)
        let norm = targets[idx].normalizedPoint
        return CGPoint(x: norm.x * size.width, y: norm.y * size.height)
    }

    static func isOverlayVisible(calibrationActive: Bool, phase: String) -> Bool {
        calibrationActive && phase != GazeCalibrationStage.idle
    }

    static func showsSpotlight(phase: String) -> Bool {
        phase == GazeCalibrationStage.settling
            || phase == GazeCalibrationStage.locking
            || phase == GazeCalibrationStage.confirmed
    }

    /// What the light is on: the point, and a little more of it once that is done. Dark with nothing lit under the words at the end, and
    /// day as they go.
    static func lit(phase: String, at point: CGPoint, bannerOpacity: Double) -> [LitThing]? {
        guard showsSpotlight(phase: phase) else { return bannerOpacity == 1 ? [] : nil }
        let far: CGFloat = phase == GazeCalibrationStage.confirmed ? 76 : 64
        return [LitThing(CGRect(x: point.x - far, y: point.y - far, width: 2 * far, height: 2 * far), corner: far)]
    }

    static func ringProgress(phase: String, stepProgress: Double) -> Double {
        if phase == GazeCalibrationStage.confirmed || phase == GazeCalibrationStage.completed {
            return 1.0
        }
        if phase == GazeCalibrationStage.locking {
            return min(1.0, max(0.0, stepProgress))
        }
        return 0.0
    }

    static func settlingHaloScale(elapsed: Double, reduceMotion: Bool) -> CGFloat {
        guard !reduceMotion else { return 1.0 }
        let wave = 0.5 + 0.5 * sin(elapsed * 2.0 * Double.pi * 1.6)
        return CGFloat(0.92 + wave * 0.34)
    }

    static func confirmPulseFraction(elapsed: Double, duration: Double) -> Double {
        guard duration > 0 else { return 1.0 }
        return min(1.0, max(0.0, elapsed / duration))
    }

    static func completionBannerOpacity(phase: String, elapsed: Double, duration: Double) -> Double {
        guard phase == GazeCalibrationStage.completed || phase == GazeCalibrationStage.failed else { return 0.0 }
        let fadeWindow = min(0.25, max(0.05, duration * 0.35))
        let fadeStart = max(0.0, duration - fadeWindow)
        if elapsed <= fadeStart { return 1.0 }
        return max(0.0, 1.0 - (elapsed - fadeStart) / fadeWindow)
    }

    var body: some View {
        let isVisible = Self.isOverlayVisible(calibrationActive: gaze.calibrationActive, phase: gaze.calibrationPhase)
        if isVisible {
            activeOverlayBody
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    private var activeOverlayBody: some View {
        let targets = GazeCursorState.fivePointTargets
        let phase = gaze.calibrationPhase
        let reduceMotion = Theme.Motion.reduce
        let showSpotlight = Self.showsSpotlight(phase: phase)
        let isConfirmed = phase == GazeCalibrationStage.confirmed
        let isCompleted = phase == GazeCalibrationStage.completed
        let targetPos = Self.targetPoint(for: gaze.calibrationStepIndex, in: size)
        let progress = Self.ringProgress(phase: phase, stepProgress: gaze.calibrationStepProgress)
        let haloScale = Self.settlingHaloScale(elapsed: gaze.calibrationPhaseElapsed, reduceMotion: reduceMotion)
        let confirmFraction = Self.confirmPulseFraction(
            elapsed: gaze.calibrationPhaseElapsed,
            duration: gaze.calibrationTiming.confirmPulseSeconds
        )
        let completedOpacity = Self.completionBannerOpacity(
            phase: phase,
            elapsed: gaze.calibrationPhaseElapsed,
            duration: gaze.calibrationTiming.completeBannerSeconds
        )
        // The ring goes with the light.
        let glideAnimation: Animation? = reduceMotion ? nil : (MacLook.current.rows() as LightOnLook).glides

        return ZStack(alignment: .topLeading) {
            // 1. Everything round the point goes dark and soft, as wherever xDive puts its light on one thing.
            LightOn(Self.lit(phase: phase, at: targetPos, bannerOpacity: completedOpacity))
                .frame(width: size.width, height: size.height)

            // 2. Luminous spotlight glow cone + stage-driven calibration target.
            if showSpotlight {
                let glowColor = isConfirmed ? Theme.Palette.landed : Self.spotlightCyan
                ZStack {
                    // Wide atmospheric spotlight bloom around the aperture.
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: Color.white.opacity(isConfirmed ? 0.16 : 0.24), location: 0.0),
                                    .init(color: glowColor.opacity(isConfirmed ? 0.18 : 0.12), location: 0.42),
                                    .init(color: .clear, location: 1.0),
                                ],
                                center: .center,
                                startRadius: 6,
                                endRadius: 120
                            )
                        )
                        .frame(width: 240, height: 240)

                    // Crisp stage-specific reticle visual.
                    if phase == GazeCalibrationStage.settling {
                        Circle()
                            .stroke(Color.white.opacity(0.32), lineWidth: 1.5)
                            .frame(width: 56, height: 56)
                            .scaleEffect(haloScale)
                        Circle()
                            .fill(Color.white.opacity(0.14))
                            .frame(width: 44, height: 44)
                            .scaleEffect(reduceMotion ? 1.0 : (0.94 + (haloScale - 0.92) * 0.45))
                        Circle()
                            .fill(Color.white)
                            .frame(width: 12, height: 12)
                            .shadow(color: Self.spotlightCyan.opacity(0.75), radius: 10)
                    } else if phase == GazeCalibrationStage.locking {
                        Circle()
                            .stroke(Color.white.opacity(0.20), lineWidth: 3.5)
                            .frame(width: 58, height: 58)
                        Circle()
                            .trim(from: 0, to: CGFloat(progress))
                            .stroke(
                                LinearGradient(
                                    colors: [Color.white, Self.spotlightCyan],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .frame(width: 58, height: 58)
                            .shadow(color: Self.spotlightCyan.opacity(0.65), radius: 8)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 10, height: 10)
                            .shadow(color: Color.white.opacity(0.85), radius: 6)
                    } else if isConfirmed {
                        Circle()
                            .stroke(
                                Theme.Palette.landed.opacity(max(0.0, 0.70 * (1.0 - confirmFraction))),
                                lineWidth: 2.5
                            )
                            .frame(width: 58, height: 58)
                            .scaleEffect(CGFloat(1.0 + 0.65 * confirmFraction))
                        Circle()
                            .fill(Theme.Palette.landed.opacity(0.20))
                            .frame(width: 46, height: 46)
                        Circle()
                            .stroke(Theme.Palette.landed, lineWidth: 3.5)
                            .frame(width: 58, height: 58)
                            .shadow(color: Theme.Palette.landed.opacity(0.55), radius: 10)
                        Image(systemName: "checkmark")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(Theme.Palette.landed)
                    }
                }
                .position(targetPos)
                .animation(glideAnimation, value: gaze.calibrationStepIndex)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Calibration point \(gaze.calibrationStepIndex + 1) of \(targets.count)")
            }

            // 3. Minimal Screen Look top pill (zero jargon, safe away from upper corner targets).
            if showSpotlight {
                let pillShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                Text(Self.topPillText(stepIndex: gaze.calibrationStepIndex, total: targets.count))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.ink)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background {
                        ZStack {
                            pillShape.fill(Theme.Palette.popoverGlassBacking)
                            pillShape.fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.08), Color.clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        }
                    }
                    .overlay {
                        pillShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.9)
                    }
                    .shadow(color: Color.black.opacity(0.36), radius: 16, y: 8)
                    .shadow(color: Color.black.opacity(0.18), radius: 3, y: 1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 36)
                    .allowsHitTesting(false)
            }

            // 4. Sleek centered Screen Look "Calibrated" completion banner (0.80s fade-out).
            if isCompleted || phase == GazeCalibrationStage.failed {
                let cardShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Theme.Palette.landed.opacity(0.18))
                            .frame(width: 24, height: 24)
                        Image(systemName: isCompleted ? "checkmark" : "eye.slash")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.Palette.landed)
                    }
                    Text(isCompleted ? "Calibrated" : "Couldn't follow your eyes")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.Palette.ink)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .background {
                    ZStack {
                        cardShape.fill(Theme.Palette.popoverGlassBacking)
                        cardShape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.08), Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
                .overlay {
                    cardShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.9)
                }
                .shadow(color: Color.black.opacity(0.42), radius: 22, y: 10)
                .shadow(color: Color.black.opacity(0.20), radius: 4, y: 2)
                .frame(width: size.width, height: size.height, alignment: .center)
                .opacity(completedOpacity)
                .scaleEffect(reduceMotion ? 1.0 : (0.96 + 0.04 * completedOpacity))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// Everything drawn on one screen: ink, buddy, bubble, pill, everybody's cursors, eye cursor.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    /// Only passed on to the views that draw them: following them here drew the whole overlay again with every change.
    let cursors: LiveCursors
    let marks: LiveMarks
    let hand: HandMarks
    let hoverGlanceState: ActorHoverGlanceState
    let displayID: CGDirectDisplayID
    /// Quartz origin of this screen (global points, top-left).
    let origin: CGPoint
    let size: CGSize
    /// Screen-local Quartz visible frame (excluding menu bar & Dock) for clamping the draggable pill.
    private let freeFrame: CGRect
    /// While the pen is out its bar stands at the bottom, and nothing of xDive's lies on the colours.
    private var visibleFrame: CGRect { freeFrame.divided(atDistance: model.isPenOut ? BuddyModel.drawingBarHeight : 0, from: .maxYEdge).remainder }

    @ViewState private var measuredPillSize: CGSize = CGSize(width: 124, height: 30)
    @ViewState private var cardHeight: CGFloat = 36
    @ViewState private var dragStartOffset: CGSize?
    @ViewState private var liveDragDelta: CGSize = .zero
    @ViewState private var hoveringListeningPill = false
    @ViewState private var cursorPushed = false

    init(
        model: BuddyModel,
        cursors: LiveCursors? = nil,
        marks: LiveMarks? = nil,
        hand: HandMarks? = nil,
        hoverGlanceState: ActorHoverGlanceState = ActorHoverGlanceState(),
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        origin: CGPoint,
        size: CGSize,
        visibleFrame: CGRect? = nil
    ) {
        self.model = model
        self.cursors = cursors ?? LiveCursors(settings: model.cursorSettings)
        self.marks = marks ?? LiveMarks()
        self.hand = hand ?? HandMarks()
        self.hoverGlanceState = hoverGlanceState
        self.displayID = displayID
        self.origin = origin
        self.size = size
        freeFrame = visibleFrame ?? CGRect(origin: .zero, size: size)
    }

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    /// The companion points when idle. A status or question stands on its own.
    static func showsBuddyOrb(state: BuddyState, hasConfirm: Bool) -> Bool {
        state == .idle && !hasConfirm
    }

    static func showsBuddyOrb(_ model: BuddyModel) -> Bool {
        model.hears == nil && showsBuddyOrb(state: model.state, hasConfirm: model.confirm != nil)
    }

    /// The floating companion pill is smoothly draggable in every visible pill state (including Paused).
    static func isPillDraggable(state: BuddyState, hasConfirm: Bool) -> Bool {
        hasConfirm || state != .idle
    }

    private func updatePillCursor(hovering: Bool, dragging: Bool) {
        if let cursor: NSCursor = dragging ? .closedHand : hovering ? .openHand : nil {
            if !cursorPushed { cursor.push(); cursorPushed = true } else { cursor.set() }
        } else if cursorPushed {
            NSCursor.pop(); cursorPushed = false
        }
    }

    private func releasePillInteraction() {
        (dragStartOffset, liveDragDelta, hoveringListeningPill) = (nil, .zero, false)
        if model.isDraggingPill { model.isDraggingPill = false }
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
    }

    static func clampedDragUpdate(startOffset: CGSize, translation: CGSize, anchor: CGPoint, pillSize: CGSize,
                                  in visibleFrame: CGRect, margin: CGFloat = BuddyModel.floatingPillEdgeMargin)
        -> (liveDelta: CGSize, committedOffset: CGSize, committedCenter: CGPoint) {
        let base = BuddyModel.clampedFloatingPillPosition(anchor: anchor, offset: startOffset, pillSize: pillSize, in: visibleFrame, margin: margin)
        let proposed = CGSize(width: startOffset.width + translation.width, height: startOffset.height + translation.height)
        let clamped = BuddyModel.clampedFloatingPillPosition(anchor: anchor, offset: proposed, pillSize: pillSize, in: visibleFrame, margin: margin)
        return (CGSize(width: clamped.center.x - base.center.x, height: clamped.center.y - base.center.y), clamped.offset, clamped.center)
    }

    private func cardCenterY(above pill: CGPoint?) -> CGFloat {
        guard let pill else {
            return max(visibleFrame.minY + cardHeight / 2, visibleFrame.maxY - BuddyModel.floatingPillDefaultBottomInset - cardHeight / 2)
        }
        let center = pill.y + liveDragDelta.height
        let distance = (measuredPillSize.height + cardHeight) / 2 + 8
        // A bar dragged to the top leaves room only below it.
        let above = center - distance
        if above - cardHeight / 2 >= visibleFrame.minY { return above }
        return min(center + distance, visibleFrame.maxY - cardHeight / 2)
    }

    var body: some View {
        let pose = model.pose
        let tip = local(pose.tip)
        let center = CGPoint(x: tip.x + Theme.Buddy.tipToCenter.width, y: tip.y + Theme.Buddy.tipToCenter.height)
        let onThisScreen = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60).contains(tip)
        let livingActive = model.state == .listening || model.state == .thinking || model.state == .working
        let showOrb = Self.showsBuddyOrb(model)
        let isDraggablePill = model.showsHearsPill || Self.isPillDraggable(state: model.state, hasConfirm: model.confirm != nil)

        let hasPill = model.showsHearsPill ? displayID == model.hearsDisplay : onThisScreen
        let pillAnchor: CGPoint = !showOrb
            ? (model.followPointer && !model.showsHearsPill ? center : BuddyModel.defaultFloatingPillAnchor(in: visibleFrame))
            : CGPoint(x: center.x, y: center.y + Theme.Buddy.pillGap + 15)
        let pillPos: CGPoint = isDraggablePill
            ? BuddyModel.clampedFloatingPillPosition(
                anchor: pillAnchor,
                offset: model.floatingPillOffset,
                pillSize: measuredPillSize,
                in: visibleFrame
            ).center
            : BuddyModel.clampFloatingPillCenter(
                pillAnchor,
                pillSize: measuredPillSize,
                in: visibleFrame,
                margin: 8
            )
        let bubbleAnchor = !showOrb ? pillPos : center
        ZStack(alignment: .topLeading) {
            Color.clear
            CursorTouch(cursors: cursors)
            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            if model.showsPill && hasPill {
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if showOrb {
                        OverlayBuddyOrbLeaf(
                            meter: model.audioMeter,
                            state: model.state,
                            poseTime: pose.time,
                            burst: model.burstStart.map { pose.time - $0 }
                        )
                            .scaleEffect(pose.scale * pose.clickPressScale, anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                            .rotationEffect(.degrees(pose.tilt), anchor: UnitPoint(x: 16 / 28, y: 16 / 28))
                            .livingMaterialize(visible: model.visible, active: false)
                            .position(x: tip.x - 3 + 14 + pose.shake, y: tip.y - 3 + 14)
                            .acknowledge(model.contact, at: pose.tip, on: CGRect(origin: origin, size: size))
                            .allowsHitTesting(false)
                    }
                    if model.visible, let b = model.bubble {
                        let bubbleWidth = SpeechBubble.maxBubbleWidth
                        let flip = bubbleAnchor.x + 24 + bubbleWidth > size.width
                        let w: CGFloat = bubbleWidth + 8, h: CGFloat = 160
                        // Bubble sits 16 pt from the body centre (bubble edge 24 pt).
                        let x = flip ? bubbleAnchor.x - 16 - w / 2 : bubbleAnchor.x + 16 + w / 2
                        SpeechBubble(bubble: b, time: pose.time, tailOnLeft: !flip)
                            .livingMaterialize(visible: model.visible, active: livingActive)
                            .frame(width: w, height: h, alignment: flip ? .trailing : .leading)
                            .position(x: x, y: bubbleAnchor.y)
                            .allowsHitTesting(false)
                    }
                    // Floating pill stays smoothly draggable across every state (including Listening & Paused).
                    pillInteractiveView(
                        time: pose.time,
                        draggable: isDraggablePill,
                        anchor: pillAnchor
                    )
                    .livingMaterialize(visible: model.showsPill, active: false)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: PillFrameKey.self, value: g.frame(in: .named("overlay")))
                    })
                    .frame(width: 440, height: 48)
                    .position(x: pillPos.x, y: pillPos.y)
                    .offset(x: liveDragDelta.width, y: liveDragDelta.height)
                }
            }

            // Toggleable ON/OFF Live Eye Cursor & 5-point calibration (mounted in ONE existing OverlayPanel — zero 2nd window).
            if !model.hideForCapture {
                GazeCursorOverlayLeaf(gaze: model.gazeCursor, origin: origin, size: size)
            }

            if displayID == model.cardDisplay, model.showsMiddleCard {
                card(time: pose.time)
                    .background(GeometryReader { Color.clear.preference(key: CardFrameKey.self, value: $0.frame(in: .named("overlay"))) })
                    .position(x: visibleFrame.midX, y: cardCenterY(above: hasPill && model.showsPill && !showOrb ? pillPos : nil))
            }

            // The companion's own pointing arm. Everybody else's comes with their cursor.
            if model.visible, model.pointerStyle == .stretchyArm, !model.hideForCapture, onThisScreen, let arm = model.companionArmGeometry {
                StretchyPointingArmView(geometry: arm.offset(dx: -origin.x, dy: -origin.y), accent: Theme.Palette.canopy)
                    .frame(width: size.width, height: size.height)
            }

            LiveMarksView(marks: marks, screen: CGRect(origin: origin, size: size))
            HandMarksView(hand: hand, screen: CGRect(origin: origin, size: size))
            LiveCursorsView(cursors: cursors, talk: hoverGlanceState, model: model, screen: CGRect(origin: origin, size: size))

            // Guided 5-point spotlight Eye Gaze Calibration overlay (top layer when active,
            // zero dim layer and zero hit-test interference when inactive).
            if !model.hideForCapture, origin == .zero {  // the screen whose corners the eyes are measured against
                GazeCalibrationOverlayLeaf(gaze: model.gazeCursor, size: size)
            }
        }
        .coordinateSpace(name: "overlay")
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(PillFrameKey.self) { r in
            // Skip hit-rect & size churn while actively dragging — `isDraggingPill` already holds mouse capture.
            guard !model.isDraggingPill else { return }
            if !r.isNull && !r.isEmpty && model.showsPill && hasPill {
                if abs(measuredPillSize.width - r.size.width) > 0.5 || abs(measuredPillSize.height - r.size.height) > 0.5 {
                    measuredPillSize = r.size
                }
                model.setPillRect(r.offsetBy(dx: origin.x, dy: origin.y), for: displayID)
            } else {
                model.setPillRect(nil, for: displayID)
            }
        }
        .onPreferenceChange(CardFrameKey.self) { frame in
            guard displayID == model.cardDisplay else { return }
            if !frame.isNull, abs(cardHeight - frame.height) > 0.5 { cardHeight = frame.height }
            model.cardRect = frame.isNull ? nil : frame.offsetBy(dx: origin.x, dy: origin.y)
        }
        .onChange(of: model.showsMiddleCard) { _, shows in
            if !shows, displayID == model.cardDisplay {
                model.cardRect = nil
            }
        }
        .onChange(of: model.showsPill) { _, visible in
            if !visible {
                model.setPillRect(nil, for: displayID)
                releasePillInteraction()
            }
        }
        .onChange(of: isDraggablePill) { _, draggable in
            if !draggable {
                releasePillInteraction()
            }
        }
        .onDisappear {
            model.setPillRect(nil, for: displayID)
            releasePillInteraction()
        }
        .accessibilityHidden(!model.showsMiddleCard && !model.showsHearsPill && cursors.shown.isEmpty)
    }

    /// A question comes before a notice.
    @ViewBuilder
    private func card(time: Double) -> some View {
        if let c = model.confirm, !model.isAskedOnStage {
            ConfirmPill(c, remaining: c.remaining(at: time),
                        onApprove: { model.answerConfirm(true, source: $0, to: c.id) }, onCancel: { model.answerConfirm(false, to: c.id) })
                .id(c.id)  // a press that began on another question says nothing to this one
        } else if model.confirm == nil, let notice = model.notice, !notice.isQuiet, model.noticeCursorID == nil {
            NoticePill(notice: notice, maxWidth: max(160, min(520, visibleFrame.width - 240))) {
                model.answerNotice($0, to: notice.id, mark: notice.mark)
            }
            .id(notice.identity)
        }
    }

    @ViewBuilder
    private func pillInteractiveView(time: Double, draggable: Bool, anchor: CGPoint) -> some View {
        let base = PillContent(model: model, time: time)
        if draggable {
            base
                .onHover { hoveringListeningPill = $0; updatePillCursor(hovering: $0, dragging: model.isDraggingPill) }
                .onTapGesture(count: 2) { withAnimation(Theme.Motion.snappy) { liveDragDelta = .zero; model.resetFloatingPillPosition() } }
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("overlay"))
                    .onChanged { value in
                        let start = dragStartOffset ?? {
                            dragStartOffset = model.floatingPillOffset; model.isDraggingPill = true
                            updatePillCursor(hovering: hoveringListeningPill, dragging: true); return model.floatingPillOffset
                        }()
                        let update = Self.clampedDragUpdate(startOffset: start, translation: value.translation, anchor: anchor, pillSize: measuredPillSize, in: visibleFrame)
                        var tx = Transaction(animation: nil); tx.disablesAnimations = true
                        withTransaction(tx) { liveDragDelta = update.liveDelta }
                    }
                    .onEnded { value in
                        let update = Self.clampedDragUpdate(startOffset: dragStartOffset ?? model.floatingPillOffset, translation: value.translation, anchor: anchor, pillSize: measuredPillSize, in: visibleFrame)
                        var tx = Transaction(animation: nil); tx.disablesAnimations = true
                        withTransaction(tx) { liveDragDelta = .zero; model.setFloatingPillOffset(update.committedOffset, persist: true) }
                        let rect = CGRect(x: update.committedCenter.x - measuredPillSize.width * 0.5, y: update.committedCenter.y - measuredPillSize.height * 0.5, width: measuredPillSize.width, height: measuredPillSize.height)
                        model.setPillRect(rect.offsetBy(dx: origin.x, dy: origin.y), for: displayID)
                        (dragStartOffset, model.isDraggingPill) = (nil, false)
                        updatePillCursor(hovering: hoveringListeningPill, dragging: false)
                    })
        } else { base }
    }
}

/// All ink on one screen, drawn in one canvas. Shapes are clipped to their
/// `clip` rects (the target app's windows); labels are not, so a label next
/// to a window edge stays readable.
struct InkLayer: View {
    let inks: [BuddyModel.Ink]
    let origin: CGPoint
    let time: Double

    var body: some View {
        Canvas { ctx, size in
            for ink in inks {
                var c = ctx
                c.opacity = ink.opacity(at: time)
                let r = ink.rect.offsetBy(dx: -origin.x, dy: -origin.y)
                if let clip = ink.clip, ink.shape != "label" {
                    var p = Path()
                    for w in clip { p.addRect(w.offsetBy(dx: -origin.x, dy: -origin.y)) }
                    c.clip(to: p)
                }
                switch ink.shape {
                case "circle":
                    c.stroke(Path(ellipseIn: r), with: .color(ink.color), lineWidth: 3)
                case "highlight":
                    let p = Path(roundedRect: r.insetBy(dx: -3, dy: -3), cornerRadius: 6)
                    c.fill(p, with: .color(ink.color.opacity(0.14)))
                    c.stroke(p, with: .color(ink.color), lineWidth: 2.5)
                case "arrow":
                    guard let e = ink.end else { continue }
                    Self.arrow(&c, from: r.origin, to: CGPoint(x: e.x - origin.x, y: e.y - origin.y), color: ink.color)
                case "label":
                    Self.label(&c, ink.text ?? "", near: r, size: size, color: ink.color)
                case "text":
                    c.draw(c.resolve(Text(ink.text ?? "").font(Theme.Typography.headline).foregroundColor(ink.color)),
                           at: CGPoint(x: r.midX, y: r.midY))
                case "target-lock":
                    let layout = LivingSignalMath.cornerBracketLayout(rect: r, progress: 1.0)
                    var brackets = Path()
                    for corner in layout.corners {
                        brackets.move(to: corner.start)
                        brackets.addLine(to: corner.vertex)
                        brackets.addLine(to: corner.end)
                    }
                    c.stroke(brackets, with: .color(ink.color),
                             style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                default:  // rect (inspect)
                    c.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(ink.color),
                             style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
            }
        }
        .allowsHitTesting(false)
    }

    static func arrow(_ c: inout GraphicsContext, from a: CGPoint, to b: CGPoint, color: Color) {
        let angle = atan2(b.y - a.y, b.x - a.x), head: CGFloat = 14
        var line = Path()
        line.move(to: a)
        line.addLine(to: CGPoint(x: b.x - cos(angle) * head * 0.6, y: b.y - sin(angle) * head * 0.6))
        c.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        var tip = Path()
        tip.move(to: b)
        tip.addLine(to: CGPoint(x: b.x - cos(angle - .pi / 7) * head, y: b.y - sin(angle - .pi / 7) * head))
        tip.addLine(to: CGPoint(x: b.x - cos(angle + .pi / 7) * head, y: b.y - sin(angle + .pi / 7) * head))
        tip.closeSubpath()
        c.fill(tip, with: .color(color))
    }

    /// A bubble below the target (above it near the bottom edge), kept on screen.
    static func label(_ c: inout GraphicsContext, _ text: String, near r: CGRect, size: CGSize, color: Color) {
        guard !text.isEmpty else { return }
        let t = c.resolve(Text(text).font(Theme.Typography.headline).foregroundColor(.white))
        let m = t.measure(in: CGSize(width: 280, height: 60))
        let w = m.width + 20, h = m.height + 10
        let below = r.maxY + 10 + h < size.height
        let x = min(max(8, r.midX - w / 2), size.width - w - 8)
        let y = below ? r.maxY + 10 : r.minY - 10 - h
        let box = CGRect(x: x, y: y, width: w, height: h)
        c.fill(Path(roundedRect: box, cornerRadius: h / 2), with: .color(color))
        c.draw(t, in: box.insetBy(dx: 10, dy: 5))
    }
}

/// Sleek floating status/listening pill (never dumps a horizontal train of idle/background agents beside it).
struct PillContent: View {
    @ObservedObject var model: BuddyModel
    let time: Double

    var body: some View {
        Group {
            // One piece with two places: when the sole listener's cursor is visible, it stands there and there is no pill.
            if model.showsHearsPill, let hears = model.hears {
                HearingBar(hears: hears, meter: model.audioMeter, spoken: model.spoken,
                           onStop: { model.onHangUp?() }, onTalk: { model.onTalk?() })
                .overlay(alignment: .top) {
                    if model.state == .error, model.confirm == nil {
                        LabelPill(state: .error, text: model.labelText, time: time, actor: model.labelActor, onStop: {}).offset(y: -36)
                    }
                }
            } else if model.hears != nil {
                if model.visible, model.state == .error, model.confirm == nil {
                    LabelPill(state: .error, text: model.labelText, time: time, actor: model.labelActor, onStop: {})
                }
            } else if model.state != .idle && model.confirm == nil {
                LabelPill(
                    state: model.state,
                    text: model.labelText.isEmpty && model.state == .paused ? "Paused" : model.labelText,
                    time: time,
                    micLevel: model.micLevel,
                    micBands: model.micBands,
                    audioMeter: model.audioMeter,
                    actor: model.labelActor,
                    speakerName: model.activeSpeakerName,
                    speakerVerified: model.activeSpeakerVerified,
                    onStop: { model.onStop?() },
                    onResume: { model.onResume?() }
                )
            }
        }
        .animation(Theme.Motion.snappy, value: model.state)
    }
}

/// Owns the overlay windows and steps the model at 60 Hz.
public final class OverlayController {
    public let model: BuddyModel
    /// Canonical Screen-Layer WKWebView host (marks, GraphCanvas, layers, placed items, A2UI screens).
    public let screenLayer = ScreenLayerHostController()
    /// Everybody's cursors. The companion's switch hides only the companion.
    public let cursors: LiveCursors
    /// What the AIs mark on the screen, each with its own cursor.
    public let marks: LiveMarks
    /// Whose marks, stickers and notes there are, and whose you want to see.
    public let things: WhoseThings
    /// What you circle yourself, to ask about it, and who gets that: chosen from your words, or only proposed.
    public let hand: HandMarks
    public var whoIsAsked: ((String) -> (actor: ActorSeen, isSure: Bool)?)?
    /// Takes what you said out loud about something you circled. What you type goes the way of every message.
    public var onAskAloud: ((ActorSeen, String) async -> Bool)?
    /// Somebody who comes and looks at something with you, because you waved.
    public let lookHere: LookHere
    /// A friend who wants you to look at something.
    public let called: CalledOver
    /// False in tests: nothing opens on the screen.
    var opensWindows = true
    /// Light or dark for all that lies over your screen. Nil: as this Mac is.
    public var appearance: NSAppearance? {
        didSet { if appearance != oldValue { panels.forEach { $0.appearance = appearance } } }
    }
    /// The screen you stepped back from, in the points all screens share.
    @MainActor public var away: CGRect? {
        didSet { (cursors.away, marks.away) = (away, away) }
    }
    private var _actorHoverGlance: ActorHoverGlanceController?
    /// The card a click on a cursor opens: the same one as in the menu bar.
    @MainActor public var actorHoverGlance: ActorHoverGlanceController {
        if let existing = _actorHoverGlance { return existing }
        let controller = ActorHoverGlanceController(
            cursorVisibilityStore: model.cursorSettings,
            panelLevel: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        )
        _actorHoverGlance = controller
        syncHoverGlanceHandlers(to: controller)
        return controller
    }
    /// Callback bridge from floating on-screen actor cursors to `AppState` (or tests).
    public var actorActions = FloatingActorActionHandlers() {
        didSet {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    if let existing = _actorHoverGlance {
                        syncHoverGlanceHandlers(to: existing)
                    }
                }
            }
        }
    }
    /// Optional callback to open an actor's live surface viewer directly from its on-screen cursor card.
    public var onViewActorSurface: ((ActorSeen) -> Void)? {
        didSet {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _actorHoverGlance?.onViewSurface = onViewActorSurface
                }
            }
        }
    }
    var panels: [OverlayPanel] = []
    var timer: Timer?
    var observer: AnyCancellable?
    private var hearsPlaceWatch: AnyCancellable?

    @MainActor public convenience init(model: BuddyModel = BuddyModel()) {
        self.init(model: model, cursors: LiveCursors(settings: model.cursorSettings))
    }

    // Reconsider outstanding contacts on the existing display tick if a cursor is hidden,
    // its screen goes away or the person takes it.
    @MainActor var waitingForCursor: [ObjectIdentifier: () -> Void] = [:]

    @MainActor lazy var cursorWindow: (CGPoint) -> NSWindow? = { [weak self] point in
        self?.panels.first {
            $0.isVisible && $0.isOnActiveSpace && $0.occlusionState.contains(.visible)
                && CGDisplayBounds($0.displayID).contains(point) && CGDisplayIsAsleep($0.displayID) == 0
        }
    }

    @MainActor init(model: BuddyModel, cursors: LiveCursors) {
        self.model = model
        self.cursors = cursors
        marks = LiveMarks()
        hand = HandMarks()
        lookHere = LookHere(cursors: cursors, hand: hand)
        called = CalledOver(cursors: cursors)
        things = WhoseThings(cursors: cursors, marks: marks, panel: screenLayer, stickers: .shared)
        screenLayer.onPen = { [weak model] in model?.isPenOut = $0 }
        screenLayer.onGive = { [weak self] drawing in
            self?.hand.give(drawing)
            self?.askAboutCircled(about: drawing)
        }
        screenLayer.onReceiverNeeded = { [weak self] in self?.updateReceiver() }
        hand.layer = ({ [weak screenLayer] in screenLayer?.hasNewDrawing == true },
                      { [weak screenLayer] in await screenLayer?.drawing() })
        hand.gave = { [weak self] id, to in
            guard let self else { return }
            let actor = cursors.actors.first { $0.id == to } ?? whoIsAsked?("")?.actor
            screenLayer.given(id, to: receiver(to, name: actor?.id == to ? actor?.name ?? to : to))
        }
        cursors.things = things
        cursors.onHearsAction = { [weak model] in
            guard let model, let hears = model.hears else { return }
            if hears.isOpen { model.onHangUp?() } else { model.onTalk?() }
        }
        cursors.onNoticeAction = { [weak model] pressed in
            guard let model, let notice = model.notice else { return }
            model.answerNotice(pressed, to: notice.id, mark: notice.mark)
        }
        hearsPlaceWatch = Publishers.MergeMany(
            model.$hears.map { _ in () }.eraseToAnyPublisher(),
            model.$notices.map { _ in () }.eraseToAnyPublisher(),
            model.$confirm.map { _ in () }.eraseToAnyPublisher(),
            model.$isAskedOnStage.map { _ in () }.eraseToAnyPublisher(),
            model.$isPenOut.map { _ in () }.eraseToAnyPublisher(),
            cursors.$shown.map { _ in () }.eraseToAnyPublisher(),
            cursors.$away.map { _ in () }.eraseToAnyPublisher()
        )
            .receive(on: DispatchQueue.main).sink { [weak self] in MainActor.assumeIsolated { self?.syncHearsPlace() } }
        marks.lead = { [cursors] in cursors.lead($0, to: $1) }
        marks.pen = { [cursors] in cursors.pen($0, at: $1) }
        marks.who = { [cursors] in cursors.look(of: $0) }
        cursors.talkingTo = { [weak self] in self?._actorHoverGlance.flatMap { $0.isPresented ? $0.state.actor?.id : nil } }
        ActorHoverGlanceCard.isAtWork = { [weak cursors] in cursors?.isAtWork($0) ?? false }
        cursors.onTouch = { [weak self] cursor, touch in
            guard let self else { return }
            if cursor.whose != nil {
                called.yes(cursor)
                return
            }
            presentActorHoverGlance(for: cursor.actor, anchorRect: cursor.nameFrame, expandMessage: touch == .write, openPanelWindow: opensWindows)
            actorHoverGlance.attachedCursor = cursor
            if touch == .character { actorHoverGlance.chooseCharacter() }
        }
        cursors.onFriend = { [lookHere, called] friend, what in
            if what == "waves" { called.wave(from: friend) } else if what == "looks-with-you" { lookHere.came(friend) }
        }
        lookHere.shakesOff = { [called] in called.no() }
        called.onCome = { [weak lookHere] in lookHere?.stopCallingFriends() }
        called.name = { [things] in things.yours()?.name }
        lookHere.whom = { [weak self] in self?.whoIsAsked?("").flatMap { one in one.isSure && self?.cursors.actors.contains { $0.id == one.actor.id } == true ? one.actor : nil } }
        lookHere.tell = { [weak self] actor in
            guard let self, let send = actorActions.onSendMessage else { return false }
            return await self.send("Look over here! One short line about what you see is enough, then go on with what you were doing.", to: actor, by: send)
        }
    }

    @MainActor
    private func syncHoverGlanceHandlers(to controller: ActorHoverGlanceController) {
        let handlers = actorActions
        controller.appearance = appearance
        controller.onLoadHarnesses = { [weak controller] actor in
            guard let loader = handlers.onLoadHarnesses else { return }
            controller?.state.loadingHarnesses = true
            Task { @MainActor [weak controller] in
                let items = await loader(actor)
                guard let controller, controller.state.actor?.id == actor.id else { return }
                controller.state.installedHarnesses = items
                controller.state.loadingHarnesses = false
            }
        }
        controller.onOpenIn = handlers.onOpenIn
        controller.onSendMessage = handlers.onSendMessage.map { send in { [weak self] actor, words in
            guard let self else { return false }
            let drawing = hand.drawing
            guard await self.send(words, about: drawing, to: actor, by: send) else { return false }
            guard drawing != nil else { return true }
            // It says that it went, and then it's out of the way of what you drew. While you write the next words, it stays.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                if self?._actorHoverGlance?.state.actor?.id == actor.id, ActorHoverGlanceCard.drafts[actor.id] == nil { self?.dismissActorHoverGlance() }
            }
            return true
        } }
        // Enable the full Voice + SFX mixer backed by `ActorAudioPreferencesStore.shared` on on-screen cursor cards.
        controller.onToggleMute = { _ in }
        controller.onInvite = { [weak controller] actor in
            handlers.onInvite?(actor)
            controller?.state.inviteCopied = true
            Task { @MainActor [weak controller] in
                try? await Task.sleep(for: .milliseconds(1500))
                controller?.state.inviteCopied = false
            }
        }
        controller.onLeave = handlers.onLeave
        controller.onRename = handlers.onRename
        controller.onViewSurface = onViewActorSurface
    }

    public func setPointerStyle(_ style: PointerStyle) {
        model.setPointerStyle(style, persist: false)
        screenLayer.setPointerStyle(style)
        MainActor.assumeIsolated { cursors.arms = style == .stretchyArm }
    }

    /// Opens the card of one AI at its cursor, at once. With `expandMessage` you can type straight away.
    @MainActor
    public func presentActorHoverGlance(
        for actor: ActorSeen,
        anchorRect: CGRect,
        expandMessage: Bool = false,
        openPanelWindow: Bool = true
    ) {
        let controller = actorHoverGlance
        syncHoverGlanceHandlers(to: controller)
        controller.state.about = hand.called
        controller.presentImmediately(
            actor: actor,
            avatarKey: ActiveActors.shortName(for: actor.name),
            anchorRect: anchorRect,
            connectedNames: cursors.connectedNames,
            needsAttention: false,
            speechLevel: actor.speaking ? model.micLevel : 0,
            expandMessage: expandMessage,
            openPanelWindow: openPanelWindow
        )
    }

    @MainActor private func receiver(_ id: String, name: String) -> [String: String] {
        let short = ActiveActors.shortName(for: name)
        return ["id": id, "name": short, "face": things.picture(of: short)]
    }

    @MainActor public func updateReceiver() {
        guard screenLayer.isInteractive else { return }
        screenLayer.setReceiver(whoIsAsked?("").map { receiver($0.actor.id, name: $0.actor.name) })
    }

    /// The button sends its drawing at once. A silent hold lets you write your own words.
    @MainActor
    public func askAboutCircled(_ words: String = "", about given: Drawing? = nil) {
        let ask: (Drawing?) -> Void = { [weak self] drawing in
            guard let self, let (actor, isSure) = whoIsAsked?(words) else { return }
            let thing = hand.rings.last?.thing.rect ?? drawing?.place
            let beginning = words.isEmpty && drawing != nil ? "Look at what I drew on screen." : nil
            // Nobody has it yet. What you said is kept, and you say who gets it.
            let isKept = {
                ActorHoverGlanceCard.keep(words, for: actor.id)
                if let drawing { self.screenLayer.notGiven(drawing.id) }
            }
            let open = {
                self.hand.isAbout(drawing)
                self.actorHoverGlance.state.beginning = beginning
                self.presentActorHoverGlance(for: actor, anchorRect: thing ?? CGRect(origin: Displays.pointer, size: .zero),
                                             expandMessage: true, openPanelWindow: self.opensWindows)
            }
            guard given != nil || !words.isEmpty, isSure, let send = (words.isEmpty ? nil : onAskAloud) ?? actorActions.onSendMessage else {
                isKept()
                return open()
            }
            let holds = hand.holds, drawings = hand.drawings
            Task { @MainActor in
                let sent = await self.send(beginning ?? words, about: drawing, to: actor, by: send)
                if !sent { isKept() }
                // You may be at the next thing by now.
                guard self.hand.holds == holds, self.hand.drawings == drawings else { return }
                guard sent else { return open() }
                self.hand.done()
                if self._actorHoverGlance?.state.about != nil { self.dismissActorHoverGlance() }
            }
        }
        if let given { ask(given) } else { hand.whenHere(ask) }
    }

    /// Your words go to an AI together with what you drew, and its cursor comes there.
    @MainActor
    private func send(_ words: String, about drawing: Drawing? = nil, to actor: ActorSeen, by send: (ActorSeen, String) async -> Bool) async -> Bool {
        let turn = lookHere.turn
        let thing = hand.rings.last?.thing.rect ?? drawing?.place
        guard let said = await hand.saying(words, about: drawing), await send(actor, said) else { return false }
        if let drawing { hand.gave?(drawing.id, actor.id) }
        if let thing, lookHere.who?.id != actor.id { cursors.act(nil, at: CGPoint(x: thing.maxX, y: thing.maxY), by: actor.id) }
        lookHere.heard(actor, turn: turn)
        return true
    }

    @MainActor
    public func dismissActorHoverGlance() {
        _actorHoverGlance?.dismissImmediately()
    }

    public func show() {
        screenLayer.show()
        rebuild()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if observer == nil {
            MainActor.assumeIsolated {
                observer = Displays.onMove { [weak self] in
                    self?.screenLayer.screensChanged()
                    self?.rebuild()
                }
            }
            // macOS tells every program when a menu opens somewhere.
            _ = DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.HIToolbox.beginMenuTrackingNotification"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cursors.menuOpens() }
            }
        }
    }

    public func hide() {
        timer?.invalidate()
        timer = nil
        if Thread.isMainThread {
            MainActor.assumeIsolated { dismissActorHoverGlance() }
        }
        panels.forEach { $0.orderOut(nil) }
        MainActor.assumeIsolated { for check in waitingForCursor.values { check() } }
        OwnWindows.setTakingClicks([])
        screenLayer.hide()
    }

    /// Let the model see xdive: include the overlay in AI screen capture (via `SCContentFilter`).
    /// Overlay panels always remain `.readOnly` so user screenshots (`Cmd+Shift+4`) always work.
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        model.hideForCapture = on
        panels.forEach { $0.sharingType = .readOnly }
        if Thread.isMainThread {
            MainActor.assumeIsolated { _actorHoverGlance?.setVisibleToCapture(on) }
        }
    }

    /// True when the user lets the model see xdive: then anything on the
    /// pill can reach the model through a frame.
    public private(set) var visibleToCapture = false

    /// Window numbers to exclude from capture by id (belt and braces).
    public var windowNumbers: [Int] {
        var nums = panels.map(\.windowNumber)
        if Thread.isMainThread {
            if let glanceNum = MainActor.assumeIsolated({ _actorHoverGlance?.windowNumber }) {
                nums.append(glanceNum)
            }
        }
        return nums
    }

    /// Screen-local Quartz visible frame (excluding menu bar & Dock) for a display.
    static func localVisibleFrame(
        for screen: NSScreen,
        displayBounds: CGRect,
        mainDisplayHeight: CGFloat = CGDisplayBounds(CGMainDisplayID()).height
    ) -> CGRect {
        let vf = screen.visibleFrame
        let quartz = CGRect(
            x: vf.minX,
            y: mainDisplayHeight - vf.maxY,
            width: vf.width,
            height: vf.height
        )
        let local = quartz.offsetBy(dx: -displayBounds.origin.x, dy: -displayBounds.origin.y)
        let bounds = CGRect(origin: .zero, size: displayBounds.size)
        let clipped = local.intersection(bounds)
        return clipped.isNull || clipped.isEmpty ? bounds : clipped
    }

    /// Global hit-test rectangle covering the visible interactive pill (floating listening pill, status pill,
    /// or Confirm pill), or `nil` when hidden/absent so every pixel stays 100% click-through.
    public static func interactivePillHitRect(
        visible: Bool,
        pillRect: CGRect?,
        padding: CGFloat = 4
    ) -> CGRect? {
        guard visible, let rect = pillRect, !rect.isNull, !rect.isEmpty else { return nil }
        return rect.insetBy(dx: -padding, dy: -padding)
    }

    /// The parts of the overlay that take a click now: the companion's pill, the cursor your pointer rests on, a question or notice, and any hovered mark's dismiss pill.
    public static func interactiveHitRects(visible: Bool, pillRect: CGRect?, cursor: CGRect? = nil, card: CGRect? = nil, marks: [CGRect] = [], padding: CGFloat = 4) -> [CGRect] {
        [interactivePillHitRect(visible: visible, pillRect: pillRect, padding: padding), cursor?.insetBy(dx: -padding, dy: -padding), card].compactMap { $0 }
            + marks.map { $0.insetBy(dx: -padding, dy: -padding) }
    }

    /// Everywhere else a click goes to the window underneath.
    public static func shouldCaptureMouseEvents(pointer: CGPoint, visible: Bool, pillRect: CGRect?, cursor: CGRect? = nil, card: CGRect? = nil, marks: [CGRect] = [], isDraggingPill: Bool) -> Bool {
        isDraggingPill || interactiveHitRects(visible: visible, pillRect: pillRect, cursor: cursor, card: card, marks: marks).contains { $0.contains(pointer) }
    }

    func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        var visible: [CGRect] = []
        model.keepCard(on: Displays.all().map { $0.id })
        panels = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let p = OverlayPanel(screen: screen, displayID: id)
            p.appearance = appearance
            let b = CGDisplayBounds(id)
            let localVisible = Self.localVisibleFrame(for: screen, displayBounds: b, mainDisplayHeight: mainH)
            visible.append(localVisible.offsetBy(dx: b.minX, dy: b.minY))
            let hoverState = MainActor.assumeIsolated { actorHoverGlance.state }
            let root = OverlayRootView(
                model: model,
                cursors: cursors,
                marks: marks,
                hand: hand,
                hoverGlanceState: hoverState,
                displayID: id,
                origin: b.origin,
                size: b.size,
                visibleFrame: localVisible
            )
            let host = MainActor.assumeIsolated {
                NSHostingView(rootView: ScreenOpener.open("screen:xdive/screen-overlay") { root })
            }
            p.contentView = host
            if opensWindows { p.orderFrontRegardless() }
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            return p
        }
        OwnWindows.setOverlayWindows(panels.compactMap { $0.windowNumber > 0 ? UInt32($0.windowNumber) : nil })
        NotificationCenter.default.post(name: ScreenLayerHostController.windowsChanged, object: nil)
        MainActor.assumeIsolated { (marks.screens, hand.screens) = (visible, visible) }
    }

    /// You are in the middle of a word.
    private static var isTyping: Bool { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < 1.5 }

    /// Picks where listening strips and the front notice live: on visible cursors when possible, otherwise at the pill or middle card.
    @MainActor public func syncHearsPlace() {
        let nextHears = visibleHearingCursors().map(\.id)
        let nextHearSet = Set(nextHears)
        if cursors.hearingCursorIDs != nextHearSet { cursors.hearingCursorIDs = nextHearSet }
        if model.hearsCursorIDs != nextHears { model.hearsCursorIDs = nextHears }
        let nextNotice = visibleNoticeCursor()
        let nextNoticeID = nextNotice?.id
        let nextNoticeIdentity = nextNotice != nil ? model.notice?.identity : nil
        cursors.setNotice(cursorID: nextNoticeID, identity: nextNoticeIdentity)
        if model.noticeCursorID != nextNoticeID { model.noticeCursorID = nextNoticeID }
        if !model.showsMiddleCard && model.cardRect != nil { model.cardRect = nil }
        if !model.showsPill && model.pillRect != nil { model.clearPillRects() }
    }

    @MainActor private func isCursorVisible(_ cursor: LiveCursor) -> Bool {
        guard cursor.here, !cursor.isLeaving, let screen = cursor.screen, screen.contains(cursor.place.tip),
              cursors.away != screen, cursors.isScreenVisible?(screen) != false else { return false }
        if !panels.isEmpty {
            guard let panel = cursorWindow(cursor.place.tip) as? OverlayPanel,
                  !AIDesktops.shared.all.contains(where: { $0.displayID == panel.displayID }) else { return false }
        }
        return true
    }

    @MainActor private func visibleHearingCursors() -> [LiveCursor] {
        guard let hears = model.hears, !model.isPenOut,
              (1 ... 3).contains(hears.who.count), hears.who == cursors.hear else { return [] }
        var out: [LiveCursor] = []
        for id in hears.who {
            guard let cursor = cursors.shown.first(where: { cursors.goes($0, by: id) }),
                  !out.contains(where: { $0.id == cursor.id }),
                  isCursorVisible(cursor) else { continue }
            out.append(cursor)
        }
        return out.count <= 3 ? out : []
    }

    @MainActor private func visibleNoticeCursor() -> LiveCursor? {
        guard model.confirm == nil, !model.isPenOut,
              let by = model.notice?.by, !by.isEmpty,
              let cursor = cursors.shown.first(where: { cursors.goes($0, by: by) }),
              isCursorVisible(cursor) else { return nil }
        return cursor
    }

    func step() {
        let pointer = Displays.pointer
        // While the pen is out your sheet lies over all of this, so all of this goes on top of it, and the card on top of that.
        let isPenOut = screenLayer.isInteractive
        let level = isPenOut ? ScreenLayerPanel.onTheSheet : .screenSaver
        for p in panels where p.level != level { p.level = level }
        model.advance(pointer: pointer)
        let (cursor, markDismissRects): (CGRect?, [CGRect]) = MainActor.assumeIsolated {
            _actorHoverGlance?.panelLevel = NSWindow.Level(rawValue: level.rawValue + 1)
            let pressed = NSEvent.pressedMouseButtons != 0
            screenLayer.step(pointer: pointer, pressed: pressed)
            cursors.step(pointer: pointer, pressed: pressed)
            syncHearsPlace()
            for check in waitingForCursor.values { check() }
            marks.pointer = pointer
            marks.step(now: BuddyModel.now)
            let isAsking = _actorHoverGlance?.isPresented == true
            hand.step(pointer: pointer, pressed: pressed, isOpen: isAsking, now: BuddyModel.now)
            lookHere.step(pointer: pointer, pressed: pressed, isAsking: isAsking, isPenOut: isPenOut, now: BuddyModel.now)
            called.step(pointer: pointer, isBusy: pressed || isPenOut || isAsking || hand.isHeld || cursors.isWatched(pointer) || Self.isTyping, now: BuddyModel.now)
            if let glance = _actorHoverGlance, glance.isPresented {
                glance.followCursor()
                glance.keepUp(level: model.micLevel, connected: cursors.connectedNames)
            }
            // A line may begin on an AI's cursor; hovering a mark shows its dismiss button.
            return (isPenOut ? nil : cursors.takesClicks, isPenOut ? [] : marks.hoveredDismissRects)
        }
        // Safety guard: if the mouse button was released outside our panel, never stay stuck in drag mode.
        if model.isDraggingPill && NSEvent.pressedMouseButtons == 0 {
            model.isDraggingPill = false
        }
        // These take clicks once the pointer reaches them, so drive mode treats them as
        // windows on top even while the panel lets clicks through everywhere else.
        OwnWindows.setTakingClicks(Self.interactiveHitRects(visible: model.showsPill, pillRect: model.pillRect, cursor: cursor, card: model.cardRect, marks: markDismissRects))
        let captureMouse = Self.shouldCaptureMouseEvents(
            pointer: pointer, visible: model.showsPill, pillRect: model.pillRect, cursor: cursor, card: model.cardRect, marks: markDismissRects, isDraggingPill: model.isDraggingPill
        )
        for p in panels where p.ignoresMouseEvents == captureMouse {
            p.ignoresMouseEvents = !captureMouse
        }
    }
}
