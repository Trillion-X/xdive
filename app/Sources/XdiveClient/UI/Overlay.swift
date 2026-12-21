import AppKit
import SwiftUI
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

struct PillFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if !n.isNull { value = n }
    }
}

/// Isolated leaf view for the full-screen listening perimeter aura.
/// Subscribes to `AudioSignalMeter` directly and pauses its timeline whenever silent.
private struct OverlayPerimeterAuraLeaf: View {
    @ObservedObject var meter: AudioSignalMeter
    let active: Bool
    let hideForCapture: Bool

    var body: some View {
        let reduce = Theme.Motion.reduce
        let hasVoice = active && !hideForCapture && meter.level > LivingSignalTokens.silenceThreshold
        let paused = reduce || !hasVoice
        TimelineView(.animation(paused: paused)) { _ in
            let liveTime = paused ? 0.0 : BuddyModel.now
            LivingPerimeterAuraView(
                level: meter.level,
                bands: meter.bands,
                time: liveTime,
                active: active,
                hideForCapture: hideForCapture
            )
        }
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

/// Full-screen darkening + soft frosted spotlight calibration overlay matching the `goxdive.com`
/// macOS desktop spotlight. Mounted inside the ONE existing click-through `OverlayPanel`
/// (ZERO 2nd overlay window, ZERO dim layer & ZERO hit-test interference when `calibrationActive == false`).
struct GazeCalibrationOverlayLeaf: View {
    @ObservedObject var gaze: GazeCursorState
    let size: CGSize

    private static let veilColor = Color(red: 8.0 / 255.0, green: 10.0 / 255.0, blue: 14.0 / 255.0)
    private static let spotlightCyan = Color(red: 112.0 / 255.0, green: 226.0 / 255.0, blue: 255.0)
    private static let glideDuration: Double = 0.45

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
        guard phase == GazeCalibrationStage.completed else { return 0.0 }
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
        let reduceTransparency = Theme.Accessibility.reduceTransparency
        let showSpotlight = Self.showsSpotlight(phase: phase)
        let isConfirmed = phase == GazeCalibrationStage.confirmed
        let isCompleted = phase == GazeCalibrationStage.completed
        let targetPos = Self.targetPoint(for: gaze.calibrationStepIndex, in: size)
        let progress = Self.ringProgress(phase: phase, stepProgress: gaze.calibrationStepProgress)
        let apertureRadius: CGFloat = isConfirmed ? 156 : 138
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
        let glideAnimation: Animation? = reduceMotion ? nil : .easeInOut(duration: Self.glideDuration)

        return ZStack(alignment: .topLeading) {
            // 1. Full-screen darkening + soft frosted blur dim veil with radial spotlight aperture.
            ZStack {
                if !reduceTransparency {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                }
                Self.veilColor.opacity(0.72)
            }
            .frame(width: size.width, height: size.height)
            .mask {
                ZStack {
                    Color.white
                    if showSpotlight {
                        Circle()
                            .fill(
                                RadialGradient(
                                    stops: [
                                        .init(color: .black.opacity(0.95), location: 0.0),
                                        .init(color: .black.opacity(0.74), location: 0.36),
                                        .init(color: .black.opacity(0.28), location: 0.68),
                                        .init(color: .clear, location: 1.0),
                                    ],
                                    center: .center,
                                    startRadius: 8,
                                    endRadius: apertureRadius
                                )
                            )
                            .frame(width: apertureRadius * 2, height: apertureRadius * 2)
                            .position(targetPos)
                            .animation(glideAnimation, value: gaze.calibrationStepIndex)
                            .blendMode(.destinationOut)
                    }
                }
                .frame(width: size.width, height: size.height)
                .compositingGroup()
            }
            .opacity(isCompleted ? completedOpacity : 1.0)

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
            if isCompleted {
                let cardShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Theme.Palette.landed.opacity(0.18))
                            .frame(width: 24, height: 24)
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.Palette.landed)
                    }
                    Text("Calibrated")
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
                .accessibilityLabel("Calibrated")
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// Canonical sculpted rounded `xdive` pointer arrow geometry (`viewBox 0 0 28 30`),
/// matching `goxdive.com`'s `XdivePointerSvg` pixel-for-pixel: smooth rounded apex,
/// sculpted concave tail notch, and hotspot tip at `(4.0, 3.4)`.
public struct XdivePointerShape: Shape {
    public init() {}

    public static let viewBoxSize = CGSize(width: 28, height: 30)
    public static let tipHotspot = CGPoint(x: 4.0, y: 3.4)

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / Self.viewBoxSize.width
        let sy = rect.height / Self.viewBoxSize.height
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(4.8, 3.2))
        path.addCurve(to: p(3.65, 4.06), control1: p(4.2, 2.85), control2: p(3.45, 3.38))
        path.addLine(to: p(9.45, 25.05))
        path.addCurve(to: p(11.24, 25.36), control1: p(9.68, 25.85), control2: p(10.76, 26.05))
        path.addLine(to: p(15.18, 19.32))
        path.addCurve(to: p(16.31, 18.52), control1: p(15.44, 18.92), control2: p(15.84, 18.64))
        path.addLine(to: p(23.58, 16.78))
        path.addCurve(to: p(23.88, 15.08), control1: p(24.38, 16.59), control2: p(24.58, 15.52))
        path.addLine(to: p(4.8, 3.2))
        path.closeSubpath()
        return path
    }
}

/// Subtle specular bevel catchlight along the top-right edge of `XdivePointerShape`.
public struct XdivePointerHighlightShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let sx = rect.width / XdivePointerShape.viewBoxSize.width
        let sy = rect.height / XdivePointerShape.viewBoxSize.height
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 6.4 * sx, y: rect.minY + 5.9 * sy))
        path.addLine(to: CGPoint(x: rect.minX + 19.6 * sx, y: rect.minY + 14.35 * sy))
        return path
    }
}

/// Unified on-brand sculpted `xdive` pointer arrow (`XdivePointerSvg`) with crisp white outline,
/// specular bevel highlight, grounded shadow, and subtle click press scale bounce anchored at the tip.
public struct XdivePointerView: View {
    public let color: Color
    public var size: CGFloat = 28
    public var pressScale: CGFloat = 1.0

    public init(color: Color, size: CGFloat = 28, pressScale: CGFloat = 1.0) {
        self.color = color
        self.size = size
        self.pressScale = pressScale
    }

    public var height: CGFloat {
        (size * XdivePointerShape.viewBoxSize.height / XdivePointerShape.viewBoxSize.width).rounded()
    }

    public var body: some View {
        let strokeScale = size / XdivePointerShape.viewBoxSize.width
        ZStack {
            XdivePointerShape()
                .fill(color)
            XdivePointerShape()
                .stroke(
                    Color.white,
                    style: StrokeStyle(lineWidth: 2.25 * strokeScale, lineCap: .round, lineJoin: .round)
                )
            XdivePointerHighlightShape()
                .stroke(
                    Color.white.opacity(0.34),
                    style: StrokeStyle(lineWidth: 1.2 * strokeScale, lineCap: .round)
                )
        }
        .frame(width: size, height: height)
        .shadow(color: Color.black.opacity(0.40), radius: 7, y: 3)
        .scaleEffect(
            pressScale,
            anchor: UnitPoint(
                x: XdivePointerShape.tipHotspot.x / XdivePointerShape.viewBoxSize.width,
                y: XdivePointerShape.tipHotspot.y / XdivePointerShape.viewBoxSize.height
            )
        )
        .accessibilityHidden(true)
    }
}

/// Zero-overhead AppKit click/right-click catcher for interactive persistent on-screen agent cursor pills.
private struct PersistentCursorClickCatcher: NSViewRepresentable {
    let onInteract: (Bool) -> Void

    final class ClickView: NSView {
        var onInteract: ((Bool) -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
            let isControlClick = event.modifierFlags.contains(.control)
            onInteract?(isControlClick)
        }

        override func rightMouseDown(with event: NSEvent) {
            if OverlayPanel.dropsInjected(event.type, event.cgEvent) { return }
            onInteract?(true)
        }
    }

    func makeNSView(context: Context) -> ClickView {
        let v = ClickView(frame: .zero)
        v.onInteract = onInteract
        return v
    }

    func updateNSView(_ nsView: ClickView, context: Context) {
        nsView.onInteract = onInteract
    }
}

/// ONE canonical on-brand persistent multiplayer cursor matching `goxdive.com` & Mac menu bar:
/// sculpted rounded `xdive` pointer (`XdivePointerView`) + obsidian glass pill with overlapping
/// `ActorIdentityStack` (`LivingActorAvatar` + AI model icon) + Name + live `working_on` status.
/// Hovering or clicking opens our exact shared `ActorHoverGlanceCard` via `ActorHoverGlanceController`.
public struct PersistentMultiplayerCursorView: View {
    public static let pointerSize: CGFloat = 28
    public static let pillHeight: CGFloat = 34
    public static let pillOffsetRight = CGSize(width: 18, height: 22)

    public let actor: ActorSeen
    public var connectedNames: Set<String>
    public var speechLevel: Double
    public var pressScale: CGFloat
    public var selected: Bool
    public var badgeOnLeft: Bool
    public var onHoverChanged: ((Bool) -> Void)?
    public var onInteract: (Bool) -> Void

    @ViewState private var hovered: Bool = false
    @Environment(\.livingAvatarStatic) private var avatarStatic

    public init(
        actor: ActorSeen,
        connectedNames: Set<String> = [],
        speechLevel: Double = 0,
        pressScale: CGFloat = 1.0,
        selected: Bool = false,
        badgeOnLeft: Bool = false,
        onHoverChanged: ((Bool) -> Void)? = nil,
        onInteract: @escaping (Bool) -> Void
    ) {
        self.actor = actor
        self.connectedNames = connectedNames
        self.speechLevel = speechLevel
        self.pressScale = pressScale
        self.selected = selected
        self.badgeOnLeft = badgeOnLeft
        self.onHoverChanged = onHoverChanged
        self.onInteract = onInteract
    }

    private var shortName: String { ActiveActors.shortName(for: actor.name) }
    private var resolvedProvider: String? { ActiveActors.provider(for: actor) }
    private var actorStatus: ActorAvatarStatus { ActiveActors.status(for: actor) }
    private var accentColor: Color { StretchyPointingArmView.accentColor(for: actor.id) }

    /// Concise live `working_on` subtitle shown inside the obsidian pill (filters boilerplate placeholders).
    public static func liveWorkSubtitle(for actor: ActorSeen) -> String? {
        let raw = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower == "connected live" || lower == "standing by" || lower == "on the call" || lower == "ready on their own workspace" {
            return nil
        }
        return raw
    }

    private var pillContent: some View {
        let workText = Self.liveWorkSubtitle(for: actor)
        let obsidianFill = Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0, opacity: 0.94)

        return HStack(spacing: 7) {
            ActorIdentityStack(
                actorId: shortName,
                size: 24,
                status: actorStatus,
                speechLevel: actor.speaking ? speechLevel : 0,
                provider: resolvedProvider
            )

            Text(shortName)
                .font(.system(size: 12.5, weight: .semibold))
                .tracking(-0.12)
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if let workText {
                Text("· \(workText)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 168, alignment: .leading)
            }
        }
        .padding(.leading, 5)
        .padding(.trailing, 13)
        .frame(height: Self.pillHeight)
        .background {
            Capsule(style: .continuous)
                .fill(obsidianFill)
        }
        .overlay(alignment: .top) {
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.06), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
                .allowsHitTesting(false)
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(
                    selected ? accentColor.opacity(0.85) : Color.white.opacity(hovered ? 0.24 : 0.11),
                    lineWidth: selected ? 1.2 : 0.75
                )
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.46), radius: 14, y: 7)
        .shadow(color: Color.black.opacity(0.26), radius: 3, y: 1)
        .scaleEffect(hovered && !Theme.Motion.reduce ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: hovered)
        .overlay {
            if !avatarStatic {
                PersistentCursorClickCatcher(onInteract: onInteract)
            }
        }
        .onHover { inside in
            hovered = inside
            onHoverChanged?(inside)
        }
        .background(GeometryReader { g in
            Color.clear.preference(
                key: ActorBadgeFramesKey.self,
                value: [actor.id: g.frame(in: .named("overlay"))]
            )
        })
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(shortName), \(Self.liveWorkSubtitle(for: actor) ?? ActiveActors.callStatusLabel(for: actor, connectedNames: connectedNames))")
        .accessibilityAction(named: "Inspect \(shortName)") { onInteract(false) }
        .accessibilityAction(named: "Message \(shortName)") { onInteract(true) }
    }

    public var body: some View {
        let pointer = XdivePointerView(
            color: accentColor,
            size: Self.pointerSize,
            pressScale: pressScale
        )
        Group {
            if badgeOnLeft {
                HStack(alignment: .top, spacing: 6) {
                    pillContent
                        .padding(.top, 18)
                    pointer
                }
            } else {
                HStack(alignment: .top, spacing: -6) {
                    pointer
                    pillContent
                        .padding(.top, 18)
                }
            }
        }
        .fixedSize()
    }
}

/// Everything drawn on one screen: ink, buddy, bubble, pill, persistent multiplayer cursors, eye cursor.
struct OverlayRootView: View {
    @ObservedObject var model: BuddyModel
    @ObservedObject var actionState: FloatingActorActionState
    @ObservedObject var hoverGlanceState: ActorHoverGlanceState
    let displayID: CGDirectDisplayID
    /// Quartz origin of this screen (global points, top-left).
    let origin: CGPoint
    let size: CGSize
    /// Screen-local Quartz visible frame (excluding menu bar & Dock) for clamping the draggable pill.
    let visibleFrame: CGRect

    @ViewState private var measuredPillSize: CGSize = CGSize(width: 124, height: 30)
    @ViewState private var dragStartOffset: CGSize?
    @ViewState private var liveDragDelta: CGSize = .zero
    @ViewState private var hoveringListeningPill = false
    @ViewState private var cursorPushed = false

    init(
        model: BuddyModel,
        actionState: FloatingActorActionState = FloatingActorActionState(),
        hoverGlanceState: ActorHoverGlanceState = ActorHoverGlanceState(),
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        origin: CGPoint,
        size: CGSize,
        visibleFrame: CGRect? = nil
    ) {
        self.model = model
        self.actionState = actionState
        self.hoverGlanceState = hoverGlanceState
        self.displayID = displayID
        self.origin = origin
        self.size = size
        self.visibleFrame = visibleFrame ?? CGRect(origin: .zero, size: size)
    }

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - origin.x, y: p.y - origin.y) }

    /// Listening and Paused present ONE unified, serene floating capsule on screen (never stacking
    /// a duplicate floating orb or circular pause icon above the pill). Other active/resting states show the single companion.
    static func showsBuddyOrb(state: BuddyState, hasConfirm: Bool) -> Bool {
        !((state == .listening || state == .paused) && !hasConfirm)
    }

    /// The floating companion pill is smoothly draggable in every visible pill state (including Paused).
    static func isPillDraggable(state: BuddyState, hasConfirm: Bool) -> Bool {
        hasConfirm || state != .idle
    }

    private func updatePillCursor(hovering: Bool, dragging: Bool) {
        if dragging {
            if !cursorPushed {
                NSCursor.closedHand.push()
                cursorPushed = true
            } else {
                NSCursor.closedHand.set()
            }
        } else if hovering {
            if !cursorPushed {
                NSCursor.openHand.push()
                cursorPushed = true
            } else {
                NSCursor.openHand.set()
            }
        } else if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    private func releasePillInteraction() {
        dragStartOffset = nil
        liveDragDelta = .zero
        hoveringListeningPill = false
        if model.isDraggingPill { model.isDraggingPill = false }
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    /// Computes a clamped live GPU drag delta relative to the pill's resting position
    /// alongside the final committed offset/center — keeping `.onChanged` completely
    /// free of `@Published` `BuddyModel` mutations and `UserDefaults` writes for 120fps drag.
    static func clampedDragUpdate(
        startOffset: CGSize,
        translation: CGSize,
        anchor: CGPoint,
        pillSize: CGSize,
        in visibleFrame: CGRect,
        margin: CGFloat = BuddyModel.floatingPillEdgeMargin
    ) -> (liveDelta: CGSize, committedOffset: CGSize, committedCenter: CGPoint) {
        let base = BuddyModel.clampedFloatingPillPosition(
            anchor: anchor,
            offset: startOffset,
            pillSize: pillSize,
            in: visibleFrame,
            margin: margin
        )
        let proposed = CGSize(
            width: startOffset.width + translation.width,
            height: startOffset.height + translation.height
        )
        let clamped = BuddyModel.clampedFloatingPillPosition(
            anchor: anchor,
            offset: proposed,
            pillSize: pillSize,
            in: visibleFrame,
            margin: margin
        )
        let delta = CGSize(
            width: clamped.center.x - base.center.x,
            height: clamped.center.y - base.center.y
        )
        return (delta, clamped.offset, clamped.center)
    }

    var body: some View {
        let pose = model.pose
        let tip = local(pose.tip)
        let center = CGPoint(x: tip.x + Theme.Buddy.tipToCenter.width, y: tip.y + Theme.Buddy.tipToCenter.height)
        let onThisScreen = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60).contains(tip)
        let livingActive = model.state == .listening || model.state == .thinking || model.state == .working
        let showOrb = Self.showsBuddyOrb(state: model.state, hasConfirm: model.confirm != nil)
        let isDraggablePill = Self.isPillDraggable(state: model.state, hasConfirm: model.confirm != nil)

        let pillAnchor: CGPoint = !showOrb
            ? (model.followPointer ? center : BuddyModel.defaultFloatingPillAnchor(in: visibleFrame))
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
        let visibleActors = model.visibleCursorActors
        let screenGlobalBounds = CGRect(origin: origin, size: size)
        // Resolve every visible active agent's persistent, smoothly-gliding cursor position + click press scale.
        let anchoredActors: [(actor: ActorSeen, anchor: CGPoint, pressScale: CGFloat)] = visibleActors.enumerated().compactMap { idx, actor in
            if let rendered = model.renderedActorCursors[actor.id] {
                return (actor, rendered.point, rendered.pressScale)
            }
            guard let pt = model.cursorAnchor(for: actor, index: idx, defaultBounds: screenGlobalBounds) else { return nil }
            return (actor, pt, 1.0)
        }

        ZStack(alignment: .topLeading) {
            Color.clear
            OverlayPerimeterAuraLeaf(
                meter: model.audioMeter,
                active: model.state == .listening,
                hideForCapture: model.hideForCapture
            )
            if !model.ink.isEmpty { InkLayer(inks: model.ink, origin: origin, time: pose.time) }
            if model.visible && onThisScreen {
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
                            .allowsHitTesting(false)
                    }
                    if let b = model.bubble {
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
                    .livingMaterialize(visible: model.visible, active: false)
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

            // 3-part elastic Stretchy Pointing Arm overlay (click-through, uniform for humans & AI actors).
            if model.visible && model.pointerStyle == .stretchyArm && !model.hideForCapture {
                let localBounds = CGRect(origin: .zero, size: size)
                if let comp = model.companionArmGeometry, onThisScreen {
                    let localGeom = StretchyArmGeometry(
                        edge: comp.edge,
                        shoulder: local(comp.shoulder),
                        elbow: local(comp.elbow),
                        wrist: local(comp.wrist),
                        handOrigin: local(comp.handOrigin),
                        tip: local(comp.tip),
                        cuffAngle: comp.cuffAngle,
                        handAngle: comp.handAngle,
                        cuffWidth: comp.cuffWidth,
                        upperArmWidth: comp.upperArmWidth,
                        forearmWidth: comp.forearmWidth,
                        stretchRatio: comp.stretchRatio,
                        pokeOffset: comp.pokeOffset,
                        pokeRingProgress: comp.pokeRingProgress
                    )
                    StretchyPointingArmView(
                        geometry: localGeom,
                        accent: Theme.Palette.canopy
                    )
                    .frame(width: size.width, height: size.height)
                }
                ForEach(anchoredActors, id: \.actor.id) { entry in
                    let localPt = local(entry.anchor)
                    if localBounds.insetBy(dx: -80, dy: -80).contains(localPt) {
                        let resolved: StretchyArmGeometry = {
                            if let g = model.actorArmGeometries[entry.actor.id] {
                                return StretchyArmGeometry(
                                    edge: g.edge,
                                    shoulder: local(g.shoulder),
                                    elbow: local(g.elbow),
                                    wrist: local(g.wrist),
                                    handOrigin: local(g.handOrigin),
                                    tip: local(g.tip),
                                    cuffAngle: g.cuffAngle,
                                    handAngle: g.handAngle,
                                    cuffWidth: g.cuffWidth,
                                    upperArmWidth: g.upperArmWidth,
                                    forearmWidth: g.forearmWidth,
                                    stretchRatio: g.stretchRatio,
                                    pokeOffset: g.pokeOffset,
                                    pokeRingProgress: g.pokeRingProgress
                                )
                            }
                            var snap = StretchyArmSpringState()
                            return snap.advance(target: localPt, in: localBounds, dt: 0)
                        }()
                        StretchyPointingArmView(
                            geometry: resolved,
                            accent: StretchyPointingArmView.accentColor(for: entry.actor.id),
                            actorLabel: ActiveActors.shortName(for: entry.actor.name)
                        )
                        .frame(width: size.width, height: size.height)
                    }
                }
            }

            // Persistent, smoothly-gliding on-brand multiplayer cursors (XdivePointerSvg + Obsidian Glass Pill).
            // Hovering or clicking any agent's cursor pill opens our exact shared `ActorHoverGlanceCard`.
            if model.visible && !anchoredActors.isEmpty {
                ForEach(anchoredActors, id: \.actor.id) { entry in
                    let localPt = local(entry.anchor)
                    if CGRect(origin: .zero, size: size).insetBy(dx: -80, dy: -80).contains(localPt) {
                        let clampedTip = CGPoint(
                            x: min(max(visibleFrame.minX + 14, localPt.x), max(visibleFrame.minX + 14, visibleFrame.maxX - 18)),
                            y: min(max(visibleFrame.minY + 14, localPt.y), max(visibleFrame.minY + 14, visibleFrame.maxY - 56))
                        )
                        let badgeOnLeft = clampedTip.x > (visibleFrame.maxX - 240)
                        let isSelected = (hoverGlanceState.isPresented && hoverGlanceState.actor?.id == entry.actor.id)
                            || (actionState.isPresented && actionState.actor?.id == entry.actor.id)
                        PersistentMultiplayerCursorView(
                            actor: entry.actor,
                            connectedNames: model.connectedActorNames,
                            speechLevel: model.micLevel,
                            pressScale: entry.pressScale,
                            selected: isSelected,
                            badgeOnLeft: badgeOnLeft,
                            onHoverChanged: { hovering in
                                let fallbackRect = CGRect(
                                    x: origin.x + clampedTip.x + (badgeOnLeft ? -160 : 18),
                                    y: origin.y + clampedTip.y + 18,
                                    width: 148,
                                    height: PersistentMultiplayerCursorView.pillHeight
                                )
                                let rect = model.actorBadgeRects[entry.actor.id] ?? fallbackRect
                                model.onActorBadgeHover?(entry.actor, rect, hovering)
                            },
                            onInteract: { expandMessage in
                                let fallbackRect = CGRect(
                                    x: origin.x + clampedTip.x + (badgeOnLeft ? -160 : 18),
                                    y: origin.y + clampedTip.y + 18,
                                    width: 148,
                                    height: PersistentMultiplayerCursorView.pillHeight
                                )
                                let rect = model.actorBadgeRects[entry.actor.id] ?? fallbackRect
                                model.onActorBadgeInteract?(entry.actor, rect, expandMessage)
                            }
                        )
                        .offset(
                            x: badgeOnLeft ? (clampedTip.x - 196) : (clampedTip.x - XdivePointerShape.tipHotspot.x),
                            y: clampedTip.y - XdivePointerShape.tipHotspot.y
                        )
                    }
                }
            }

            // Guided 5-point spotlight Eye Gaze Calibration overlay (top layer when active,
            // zero dim layer and zero hit-test interference when inactive).
            if !model.hideForCapture {
                GazeCalibrationOverlayLeaf(gaze: model.gazeCursor, size: size)
            }
        }
        .coordinateSpace(name: "overlay")
        .frame(width: size.width, height: size.height)
        .onChange(of: anchoredActors.map(\.actor.id)) { _, ids in
            if ids.isEmpty {
                model.setActorBadgeRects([:], for: displayID)
            }
        }
        .onPreferenceChange(PillFrameKey.self) { r in
            // Skip hit-rect & size churn while actively dragging — `isDraggingPill` already holds mouse capture.
            guard !model.isDraggingPill else { return }
            if !r.isNull && !r.isEmpty && model.visible && onThisScreen {
                if abs(measuredPillSize.width - r.size.width) > 0.5 || abs(measuredPillSize.height - r.size.height) > 0.5 {
                    measuredPillSize = r.size
                }
                model.setPillRect(r.offsetBy(dx: origin.x, dy: origin.y), for: displayID)
            } else {
                model.setPillRect(nil, for: displayID)
            }
        }
        .onPreferenceChange(ActorBadgeFramesKey.self) { localRects in
            guard model.visible else {
                model.setActorBadgeRects([:], for: displayID)
                return
            }
            var globalRects: [String: CGRect] = [:]
            for (actorID, r) in localRects where !r.isNull && !r.isEmpty {
                globalRects[actorID] = r.offsetBy(dx: origin.x, dy: origin.y)
            }
            model.setActorBadgeRects(globalRects, for: displayID)
        }
        .onChange(of: model.visible) { _, visible in
            if !visible {
                model.setPillRect(nil, for: displayID)
                model.setActorBadgeRects([:], for: displayID)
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
            model.setActorBadgeRects([:], for: displayID)
            releasePillInteraction()
        }
        .accessibilityHidden(model.confirm == nil && anchoredActors.isEmpty)
    }

    @ViewBuilder
    private func pillInteractiveView(
        time: Double,
        draggable: Bool,
        anchor: CGPoint
    ) -> some View {
        let base = PillContent(
            model: model,
            time: time
        )
        if draggable {
            base
                .onHover { inside in
                    hoveringListeningPill = inside
                    updatePillCursor(hovering: inside, dragging: model.isDraggingPill)
                }
                .onTapGesture(count: 2) {
                    withAnimation(Theme.Motion.snappy) {
                        liveDragDelta = .zero
                        model.resetFloatingPillPosition()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 3, coordinateSpace: .named("overlay"))
                        .onChanged { value in
                            let start: CGSize
                            if let existing = dragStartOffset {
                                start = existing
                            } else {
                                start = model.floatingPillOffset
                                dragStartOffset = start
                                model.isDraggingPill = true
                                updatePillCursor(hovering: hoveringListeningPill, dragging: true)
                            }
                            let update = Self.clampedDragUpdate(
                                startOffset: start,
                                translation: value.translation,
                                anchor: anchor,
                                pillSize: measuredPillSize,
                                in: visibleFrame
                            )
                            var tx = Transaction(animation: nil)
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                liveDragDelta = update.liveDelta
                            }
                        }
                        .onEnded { value in
                            let start = dragStartOffset ?? model.floatingPillOffset
                            let update = Self.clampedDragUpdate(
                                startOffset: start,
                                translation: value.translation,
                                anchor: anchor,
                                pillSize: measuredPillSize,
                                in: visibleFrame
                            )
                            var tx = Transaction(animation: nil)
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                liveDragDelta = .zero
                                model.setFloatingPillOffset(update.committedOffset, persist: true)
                            }
                            let finalLocalRect = CGRect(
                                x: update.committedCenter.x - measuredPillSize.width * 0.5,
                                y: update.committedCenter.y - measuredPillSize.height * 0.5,
                                width: measuredPillSize.width,
                                height: measuredPillSize.height
                            )
                            model.setPillRect(finalLocalRect.offsetBy(dx: origin.x, dy: origin.y), for: displayID)
                            dragStartOffset = nil
                            model.isDraggingPill = false
                            updatePillCursor(hovering: hoveringListeningPill, dragging: false)
                        }
                )
        } else {
            base
        }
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

/// Sleek floating status/listening/confirmation pill (never dumps a horizontal train of idle/background agents beside it).
struct PillContent: View {
    @ObservedObject var model: BuddyModel
    let time: Double

    var body: some View {
        Group {
            if let c = model.confirm {
                ConfirmPill(summary: c.summary, remaining: c.remaining(at: time), total: c.total, hovering: c.hoverStart != nil,
                            onApprove: { model.answerConfirm(true, source: $0) }, onCancel: { model.answerConfirm(false) })
                    .onHover { model.hoverConfirm($0) }
            } else if model.state == .listening || model.state == .paused || (model.state != .idle && !model.labelText.isEmpty) {
                LabelPill(
                    state: model.state,
                    text: model.labelText.isEmpty && model.state == .paused ? "Paused" : model.labelText,
                    time: time,
                    micLevel: model.micLevel,
                    micBands: model.micBands,
                    audioMeter: model.audioMeter,
                    speakerName: model.activeSpeakerName,
                    speakerVerified: model.activeSpeakerVerified,
                    heardVoiceActive: model.heardVoiceActive,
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
    /// Lightweight anchored floating `NSPanel` for legacy programmatic `presentActorActions` callers.
    public let floatingActorActions = FloatingActorActionController()
    private var _actorHoverGlance: ActorHoverGlanceController?
    /// Canonical `ActorHoverGlanceController` reused directly by persistent on-screen agent cursors
    /// (ZERO duplicate card implementation — opens the exact same `ActorHoverGlanceCard`).
    @MainActor public var actorHoverGlance: ActorHoverGlanceController {
        if let existing = _actorHoverGlance { return existing }
        let controller = ActorHoverGlanceController(
            cursorVisibilityStore: model.cursorVisibility,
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
    private var hoveredCursorActorID: String?
    var panels: [OverlayPanel] = []
    var timer: Timer?
    var observer: NSObjectProtocol?

    public init(model: BuddyModel = BuddyModel()) {
        self.model = model
        self.model.onActorBadgeInteract = { [weak self] actor, anchorRect, expandMessage in
            Task { @MainActor [weak self] in
                self?.presentActorHoverGlance(for: actor, anchorRect: anchorRect, expandMessage: expandMessage)
            }
        }
        self.model.onActorBadgeHover = { [weak self] actor, anchorRect, hovering in
            Task { @MainActor [weak self] in
                self?.handleActorCursorHover(for: actor, anchorRect: anchorRect, hovering: hovering)
            }
        }
        self.floatingActorActions.isPointInActorBadge = { [weak self] quartzPt in
            guard let self else { return false }
            return Self.interactiveActorBadgeHitRects(
                visible: self.model.visible,
                actorBadgeRects: self.model.actorBadgeRects
            ).contains(where: { $0.contains(quartzPt) })
        }
    }

    @MainActor
    private func syncHoverGlanceHandlers(to controller: ActorHoverGlanceController) {
        let handlers = actorActions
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
        controller.onSendMessage = handlers.onSendMessage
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

    /// Presents our EXACT shared `ActorHoverGlanceCard` immediately when clicking or right-clicking
    /// an on-screen persistent agent cursor pill (`expandMessage: true` opens the inline composer ready to type).
    @MainActor
    public func presentActorHoverGlance(
        for actor: ActorSeen,
        anchorRect: CGRect,
        expandMessage: Bool = false,
        openPanelWindow: Bool = true
    ) {
        let controller = actorHoverGlance
        syncHoverGlanceHandlers(to: controller)
        controller.presentImmediately(
            actor: actor,
            avatarKey: ActiveActors.shortName(for: actor.name),
            anchorRect: anchorRect,
            connectedNames: model.connectedActorNames,
            needsAttention: false,
            speechLevel: actor.speaking ? model.micLevel : 0,
            expandMessage: expandMessage,
            openPanelWindow: openPanelWindow
        )
    }

    /// Routes on-screen cursor pill hover enter/exit directly into our shared `ActorHoverGlanceController`.
    @MainActor
    public func handleActorCursorHover(
        for actor: ActorSeen,
        anchorRect: CGRect,
        hovering: Bool,
        openPanelWindow: Bool = true
    ) {
        let controller = actorHoverGlance
        syncHoverGlanceHandlers(to: controller)
        if hovering {
            controller.beginHover(
                actor: actor,
                avatarKey: ActiveActors.shortName(for: actor.name),
                anchorRect: anchorRect,
                connectedNames: model.connectedActorNames,
                needsAttention: false,
                speechLevel: actor.speaking ? model.micLevel : 0,
                openPanelWindow: openPanelWindow
            )
        } else {
            controller.endHover(actorID: actor.id)
        }
    }

    /// Deterministic pointer hit-test bridge used by `step()` (and unit tests) so hovering onto an
    /// on-screen cursor pill opens `ActorHoverGlanceController` reliably even on the first frame
    /// `ignoresMouseEvents` flips from `true` to `false`.
    @MainActor
    public func handlePointerMoveForActorCursors(
        pointer: CGPoint,
        openPanelWindow: Bool = true
    ) {
        let hitID = Self.actorBadgeHitID(
            at: pointer,
            visible: model.visible,
            actorBadgeRects: model.actorBadgeRects
        )
        guard hitID != hoveredCursorActorID else { return }
        if let prevID = hoveredCursorActorID {
            _actorHoverGlance?.endHover(actorID: prevID)
        }
        hoveredCursorActorID = hitID
        if let nextID = hitID,
           let actor = model.visibleCursorActors.first(where: { $0.id == nextID }),
           let rect = model.actorBadgeRects[nextID] {
            handleActorCursorHover(
                for: actor,
                anchorRect: rect,
                hovering: true,
                openPanelWindow: openPanelWindow
            )
        }
    }

    @MainActor
    public func dismissActorHoverGlance() {
        hoveredCursorActorID = nil
        _actorHoverGlance?.dismissImmediately()
    }

    /// Presents the floating `ActorQuickActionCard` anchored to a clicked/right-clicked actor cursor badge.
    public func presentActorActions(
        for actor: ActorSeen,
        anchorRect: CGRect,
        expandMessage: Bool = false,
        openPanelWindow: Bool = true
    ) {
        floatingActorActions.present(
            actor: actor,
            anchorRect: anchorRect,
            connectedNames: model.connectedActorNames,
            speechLevel: model.micLevel,
            expandMessage: expandMessage,
            handlers: actorActions,
            openPanelWindow: openPanelWindow
        )
    }

    public func dismissActorActions() {
        floatingActorActions.dismiss()
        if Thread.isMainThread {
            MainActor.assumeIsolated { dismissActorHoverGlance() }
        }
    }

    public func show() {
        screenLayer.show()
        rebuild()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.screenLayer.rebuild()
                self?.rebuild()
            }
        }
    }

    public func hide() {
        timer?.invalidate()
        timer = nil
        floatingActorActions.dismiss()
        if Thread.isMainThread {
            MainActor.assumeIsolated { dismissActorHoverGlance() }
        }
        panels.forEach { $0.orderOut(nil) }
        OwnWindows.setTakingClicks([])
        screenLayer.hide()
    }

    /// Let the model see xdive: include the overlay in AI screen capture (via `SCContentFilter`).
    /// Overlay panels always remain `.readOnly` so user screenshots (`Cmd+Shift+4`) always work.
    public func setVisibleToCapture(_ on: Bool) {
        visibleToCapture = on
        model.hideForCapture = on
        panels.forEach { $0.sharingType = .readOnly }
        floatingActorActions.setVisibleToCapture(on)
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
        if let actionNum = floatingActorActions.windowNumber {
            nums.append(actionNum)
        }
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

    /// Global hit-test rectangles covering interactive floating actor cursor/avatar pills,
    /// or empty when hidden so every empty screen pixel remains 100% click-through.
    public static func interactiveActorBadgeHitRects(
        visible: Bool,
        actorBadgeRects: [String: CGRect],
        padding: CGFloat = 4
    ) -> [CGRect] {
        guard visible else { return [] }
        return actorBadgeRects.values.compactMap { rect in
            guard !rect.isNull, !rect.isEmpty else { return nil }
            return rect.insetBy(dx: -padding, dy: -padding)
        }
    }

    /// Returns the actor ID whose on-screen cursor pill contains `pointer`, or `nil` on empty desktop space.
    public static func actorBadgeHitID(
        at pointer: CGPoint,
        visible: Bool,
        actorBadgeRects: [String: CGRect],
        padding: CGFloat = 4
    ) -> String? {
        guard visible else { return nil }
        for actorID in actorBadgeRects.keys.sorted() {
            guard let rect = actorBadgeRects[actorID], !rect.isNull, !rect.isEmpty else { continue }
            if rect.insetBy(dx: -padding, dy: -padding).contains(pointer) {
                return actorID
            }
        }
        return nil
    }

    /// All interactive hit-test rectangles on the overlay (companion pill + floating actor cursor badges).
    public static func interactiveHitRects(
        visible: Bool,
        pillRect: CGRect?,
        actorBadgeRects: [String: CGRect] = [:],
        padding: CGFloat = 4
    ) -> [CGRect] {
        var rects: [CGRect] = []
        if let pill = interactivePillHitRect(visible: visible, pillRect: pillRect, padding: padding) {
            rects.append(pill)
        }
        rects.append(contentsOf: interactiveActorBadgeHitRects(visible: visible, actorBadgeRects: actorBadgeRects, padding: padding))
        return rects
    }

    /// True when the overlay panel must accept mouse events (hovering over the interactive pill,
    /// hovering over a floating actor cursor/avatar badge, or actively dragging the pill).
    /// Empty desktop space ALWAYS returns `false` so `ignoresMouseEvents` stays `true`.
    public static func shouldCaptureMouseEvents(
        pointer: CGPoint,
        visible: Bool,
        pillRect: CGRect?,
        actorBadgeRects: [String: CGRect] = [:],
        isDraggingPill: Bool
    ) -> Bool {
        if isDraggingPill { return true }
        let hitRects = interactiveHitRects(visible: visible, pillRect: pillRect, actorBadgeRects: actorBadgeRects)
        return hitRects.contains(where: { $0.contains(pointer) })
    }

    func rebuild() {
        for p in panels {
            p.orderOut(nil)
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: false)  // the number may go to another window of ours
        }
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        panels = NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let p = OverlayPanel(screen: screen, displayID: id)
            let b = CGDisplayBounds(id)
            let localVisible = Self.localVisibleFrame(for: screen, displayBounds: b, mainDisplayHeight: mainH)
            let hoverState = MainActor.assumeIsolated { actorHoverGlance.state }
            let host = NSHostingView(rootView: OverlayRootView(
                model: model,
                actionState: floatingActorActions.state,
                hoverGlanceState: hoverState,
                displayID: id,
                origin: b.origin,
                size: b.size,
                visibleFrame: localVisible
            ))
            p.contentView = host
            p.orderFrontRegardless()
            OwnWindows.set(p.windowNumber, ignoresMouseEvents: p.ignoresMouseEvents)
            return p
        }
    }

    func step() {
        let pointer = Displays.pointer
        model.advance(pointer: pointer)
        if floatingActorActions.isPresented {
            floatingActorActions.state.speechLevel = model.micLevel
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if let glance = _actorHoverGlance, glance.isPresented {
                    glance.state.speechLevel = model.micLevel
                    glance.state.connectedNames = model.connectedActorNames
                }
                handlePointerMoveForActorCursors(pointer: pointer, openPanelWindow: true)
            }
        }
        // Safety guard: if the mouse button was released outside our panel, never stay stuck in drag mode.
        if model.isDraggingPill && NSEvent.pressedMouseButtons == 0 {
            model.isDraggingPill = false
        }
        // Clicks pass through everywhere except over the floating pill, interactive floating actor badges, or during a drag.
        let hitRects = Self.interactiveHitRects(
            visible: model.visible,
            pillRect: model.pillRect,
            actorBadgeRects: model.actorBadgeRects
        )
        // Interactive pills take clicks once the pointer reaches them, so drive mode
        // treats them as windows on top even while the panel lets clicks through everywhere else.
        OwnWindows.setTakingClicks(hitRects)
        let captureMouse = Self.shouldCaptureMouseEvents(
            pointer: pointer,
            visible: model.visible,
            pillRect: model.pillRect,
            actorBadgeRects: model.actorBadgeRects,
            isDraggingPill: model.isDraggingPill
        )
        for p in panels where p.ignoresMouseEvents == captureMouse {
            p.ignoresMouseEvents = !captureMouse
        }
    }
}
