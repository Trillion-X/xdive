import AppKit
import QuartzCore
import SwiftUI

private struct LivingAvatarStaticKey: EnvironmentKey { static let defaultValue = false }
private struct AvatarStyleOverrideKey: EnvironmentKey { static let defaultValue: AvatarStylePreference? = nil }

public extension EnvironmentValues {
    /// True inside deterministic static PNG renders (`ImageRenderer` / `--shot`). Always false in the live app.
    var livingAvatarStatic: Bool {
        get { self[LivingAvatarStaticKey.self] }
        set { self[LivingAvatarStaticKey.self] = newValue }
    }

    /// Optional per-subtree avatar style override (used by Settings visual previews and comparison shots).
    var avatarStyleOverride: AvatarStylePreference? {
        get { self[AvatarStyleOverrideKey.self] }
        set { self[AvatarStyleOverrideKey.self] = newValue }
    }
}

/// Deterministic Notion-style hand-drawn character traits matching the exact FNV-1a selector
/// and DATA tables in `Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/read-data/agent-shapes.json`.
/// Works identically for any actor (humans, AIs, scripts, raccoons).
public struct LivingCharacterTraits: Sendable, Equatable {
    public enum Backdrop: String, CaseIterable, Sendable, Equatable {
        case apricot, sage, lavender, sky, butter, blush

        public var lightHex: UInt32 {
            switch self {
            case .apricot: return 0xFAE6CF
            case .sage: return 0xDCECDF
            case .lavender: return 0xE7E1F7
            case .sky: return 0xDCEBFA
            case .butter: return 0xF8EFC9
            case .blush: return 0xF9DFE5
            }
        }

        public var darkHex: UInt32 {
            switch self {
            case .apricot: return 0x4A3728
            case .sage: return 0x2B4233
            case .lavender: return 0x393152
            case .sky: return 0x283B50
            case .butter: return 0x483F24
            case .blush: return 0x4B2D37
            }
        }

        public var accentHex: UInt32 {
            switch self {
            case .apricot: return 0xD97757
            case .sage: return 0x4F8A5B
            case .lavender: return 0x6B4F8A
            case .sky: return 0x3F7F8C
            case .butter: return 0xC9A227
            case .blush: return 0xB8475A
            }
        }
    }

    public enum HeadShape: String, CaseIterable, Sendable, Equatable {
        case round, oval, softSquare = "soft-square", pear

        public var rx: CGFloat {
            switch self {
            case .round: return 26
            case .oval: return 24
            case .softSquare: return 26
            case .pear: return 25
            }
        }

        public var ry: CGFloat {
            switch self {
            case .round: return 26
            case .oval: return 28
            case .softSquare: return 25
            case .pear: return 27
            }
        }

        public var chin: CGFloat {
            switch self {
            case .round: return 0
            case .oval: return 2
            case .softSquare: return -1.5
            case .pear: return 3
            }
        }
    }

    public enum Topper: String, CaseIterable, Sendable, Equatable {
        case tuft, bob, beanie, ears, curls, cap
    }

    public enum Eyewear: String, CaseIterable, Sendable, Equatable {
        case none, round, square
    }

    public enum Blush: String, CaseIterable, Sendable, Equatable {
        case none, rosy, freckles
    }

    public enum Brows: String, CaseIterable, Sendable, Equatable {
        case arched, straight, curious
    }

    public struct BlinkSchedule: Sendable, Equatable {
        public let firstSec: Double
        public let intervalSec: Double
        public let durationSec: Double

        public init(firstSec: Double, intervalSec: Double, durationSec: Double) {
            self.firstSec = firstSec
            self.intervalSec = intervalSec
            self.durationSec = durationSec
        }
    }

    public let actorId: String
    public let hash: UInt32
    public let backdrop: Backdrop
    public let head: HeadShape
    public let topper: Topper
    public let eyewear: Eyewear
    public let blush: Blush
    public let brows: Brows
    public let blink: BlinkSchedule

    /// Exact 32-bit FNV-1a over UTF-8 bytes (matches `fnv1a32` in `show-an-ai-as-a-living-face`).
    public static func fnv1a32(_ text: String) -> UInt32 {
        var h: UInt32 = 0x811C_9DC5
        for byte in text.utf8 {
            h = (h ^ UInt32(byte)) &* 0x0100_0193
        }
        return h
    }

    /// Deterministic traits for any actor id or display name.
    public static func forActor(_ id: String) -> LivingCharacterTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "xdive" : trimmed
        let h = fnv1a32(key)

        func pick<T>(_ list: [T], shift: UInt32) -> T {
            list[Int((h >> shift) % UInt32(list.count))]
        }

        let intervalFrac = Double((h >> 2) & 0xFF) / 255.0
        let phaseFrac = Double((h >> 10) & 0xFF) / 255.0
        let schedule = BlinkSchedule(
            firstSec: phaseFrac * 2.4,
            intervalSec: 2.8 + intervalFrac * 1.8,
            durationSec: 0.14
        )

        return LivingCharacterTraits(
            actorId: key,
            hash: h,
            backdrop: pick(Backdrop.allCases, shift: 19),
            head: pick(HeadShape.allCases, shift: 3),
            topper: pick(Topper.allCases, shift: 11),
            eyewear: pick(Eyewear.allCases, shift: 13),
            blush: pick(Blush.allCases, shift: 7),
            brows: pick(Brows.allCases, shift: 25),
            blink: schedule
        )
    }

    /// Subtle resting gaze hint for static renders so characters feel warm and present.
    public var staticPreviewGaze: CGPoint {
        let sx = Double(Int((hash >> 4) & 0x07) - 3) / 14.0
        let sy = Double(Int((hash >> 9) & 0x03) - 1) / 16.0
        return LivingCharacterMotion.clampedGaze(x: sx, y: sy)
    }
}

/// Pure deterministic motion math for living character avatars (shared by live SwiftUI canvas and unit tests).
public enum LivingCharacterMotion {
    @inline(__always)
    public static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        guard value.isFinite else { return lo }
        return Swift.min(hi, Swift.max(lo, value))
    }

    /// Clamps gaze coordinates into `[-1, 1] x [-1, 1]`.
    public static func clampedGaze(x: Double, y: Double) -> CGPoint {
        CGPoint(
            x: clamp(x.isFinite ? x : 0, min: -1, max: 1),
            y: clamp(y.isFinite ? y : 0, min: -1, max: 1)
        )
    }

    /// Smoothly maps screen-space pixel offset `(dx, dy)` (Canvas Y-down) to clamped gaze in `[-1, 1]`.
    /// Uses `tanh` falloff so close cursor movement is lively and distant cursor never snaps.
    public static func gazeFromScreenDelta(dx: Double, dy: Double, radius: Double = 220.0) -> CGPoint {
        guard dx.isFinite, dy.isFinite else { return .zero }
        let scale = max(1.0, radius.isFinite ? radius : 220.0)
        return clampedGaze(x: tanh(dx / scale), y: tanh(dy / scale))
    }

    /// Exact blink weight in `[0, 1]` matching `do-work/blink.mjs`:
    /// 0 = eyes open, 1 = eyes fully closed, repeating every `intervalSec` for `durationSec`.
    public static func blinkWeight(at t: Double, schedule: LivingCharacterTraits.BlinkSchedule) -> Double {
        guard t.isFinite, schedule.intervalSec > 0, schedule.durationSec > 0 else { return 0 }
        if t < schedule.firstSec { return 0 }
        let phase = (t - schedule.firstSec).truncatingRemainder(dividingBy: schedule.intervalSec)
        if phase < 0 || phase > schedule.durationSec { return 0 }
        return clamp(1.0 - abs((2.0 * phase) / schedule.durationSec - 1.0), min: 0, max: 1)
    }

    /// Harmonic syllable lip-sync mouth aperture in `[0, 1]`.
    /// Quiet -> `0`; speaking -> continuous organic syllable rhythm modulated by `speechLevel`.
    public static func mouthAperture(
        speaking: Bool,
        speechLevel: Double,
        time: Double,
        seed: UInt32 = 0,
        reduceMotion: Bool = false
    ) -> Double {
        guard speaking else { return 0 }
        let level = clamp(speechLevel.isFinite ? speechLevel : 0, min: 0, max: 1)
        if reduceMotion {
            return clamp(0.38 + 0.24 * level, min: 0, max: 1)
        }
        let t = time.isFinite ? time : 0
        let phase = Double(seed & 0xFF) * 0.09
        let syllable = 0.50
            + 0.26 * sin(t * 11.4 + phase)
            + 0.16 * sin(t * 17.8 + phase * 1.73 + 0.9)
            + 0.08 * cos(t * 6.3 - phase * 0.6)
        let drive = max(0.52, level)
        return clamp(0.14 + syllable * 0.82 * drive, min: 0, max: 1)
    }
}

/// Smooth 60fps exponential gaze follower (zero lag on first frame, zero sudden jumps).
public final class LivingGazeSmoother {
    private var initialized = false
    private var lastTime: Double = 0
    private var current: CGPoint = .zero

    public init() {}

    public func sample(target: CGPoint, now: Double, reduceMotion: Bool) -> CGPoint {
        let clamped = LivingCharacterMotion.clampedGaze(x: Double(target.x), y: Double(target.y))
        if reduceMotion {
            current = .zero
            initialized = true
            return .zero
        }
        if !initialized || !now.isFinite {
            initialized = true
            lastTime = now.isFinite ? now : 0
            current = clamped
            return current
        }
        let rawDt = now - lastTime
        if rawDt <= 1e-4 { return current }
        lastTime = now
        let dtMs = min(50.0, max(1.0, rawDt * 1000.0))
        let alpha = 1.0 - exp(-dtMs / 68.0)
        current = CGPoint(
            x: current.x + (clamped.x - current.x) * alpha,
            y: current.y + (clamped.y - current.y) * alpha
        )
        return current
    }
}

/// Zero-overhead AppKit anchor to read this avatar's live screen-space center for cursor eye-tracking.
private final class AvatarWindowAnchor {
    weak var view: NSView?

    @MainActor
    func screenCenter() -> CGPoint? {
        guard let view, let window = view.window else { return nil }
        let inWindow = view.convert(view.bounds, to: nil)
        let onScreen = window.convertToScreen(inWindow)
        return CGPoint(x: onScreen.midX, y: onScreen.midY)
    }
}

private struct AvatarAnchorRepresentable: NSViewRepresentable {
    let anchor: AvatarWindowAnchor

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.wantsLayer = false
        anchor.view = v
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}

/// Visual status ring state subsumed directly around `LivingActorAvatar`
/// (replaces floating top-trailing status dots with a single clean status ring).
public enum ActorAvatarStatus: String, CaseIterable, Sendable, Equatable {
    case idle
    case working
    case needsYou
    case speaking

    /// Stroke width of the status ring around the avatar circle.
    public var ringWidth: CGFloat {
        switch self {
        case .speaking: return 1.75
        case .needsYou: return 1.75
        case .working: return 1.5
        case .idle: return 1.0
        }
    }

    /// Ring color tuned for crisp contrast in both light and dark Liquid Glass modes.
    public var ringColor: Color {
        switch self {
        case .speaking: return Theme.Palette.canopy
        case .needsYou: return Theme.dynamic(0xEA580C, 0xFF7A45)
        case .working: return Theme.Palette.landed
        case .idle: return Theme.Palette.hairlineStrong
        }
    }
}

/// Charming Notion-style minimalist hand-drawn ink character avatar with:
/// - Deterministic FNV-1a traits matching `show-an-ai-as-a-living-face`
/// - Smooth 60fps cursor-tracking pupils
/// - Natural staggered periodic blinking
/// - Live audio lip-sync mouth aperture + single clean status ring
/// - Automatic Reduce Motion & static screenshot fallbacks
public struct LivingActorAvatar: View {
    public let actorId: String
    public let size: CGFloat
    public let speaking: Bool
    public let speechLevel: Double
    public let provider: String?
    public let showCornerBadge: Bool
    public let statusRing: ActorAvatarStatus?
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?
    public let styleOverride: AvatarStylePreference?
    public let definitionOverride: AvatarStyleDefinition?

    @ViewState private var anchor = AvatarWindowAnchor()
    @ViewState private var gazeSmoother = LivingGazeSmoother()
    @ObservedObject private var styleStore = AvatarStyleStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot
    @Environment(\.avatarStyleOverride) private var styleOverrideEnv

    public init(
        actorId: String,
        size: CGFloat = 20,
        speaking: Bool = false,
        speechLevel: Double = 0,
        provider: String? = nil,
        showCornerBadge: Bool = true,
        statusRing: ActorAvatarStatus? = nil,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil,
        styleOverride: AvatarStylePreference? = nil,
        definitionOverride: AvatarStyleDefinition? = nil
    ) {
        self.actorId = actorId
        self.size = size
        self.speaking = speaking
        self.speechLevel = speechLevel
        self.provider = provider
        self.showCornerBadge = showCornerBadge
        self.statusRing = statusRing
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
        self.styleOverride = styleOverride
        self.definitionOverride = definitionOverride
    }

    /// Resolved avatar style: explicit override -> environment override -> live user preference.
    public var effectiveStyle: AvatarStylePreference {
        styleOverride ?? styleOverrideEnv ?? styleStore.style
    }

    /// Resolved DATA-driven style definition from `AvatarStyleRegistry`.
    public var effectiveStyleDefinition: AvatarStyleDefinition {
        definitionOverride ?? styleStore.registry.definition(for: effectiveStyle)
    }

    private var traits: LivingCharacterTraits {
        LivingCharacterTraits.forActor(actorId)
    }

    private var globTraits: GlobCharacterTraits {
        GlobCharacterTraits.forActor(actorId)
    }

    private var geometricTraits: GeometricActorTraits {
        GeometricActorTraits.forActor(actorId)
    }

    private var vrmTraits: VrmActorTraits {
        let requestedModel = effectiveStyle.canonicalId
        let overrideId = requestedModel == "vrm" ? nil : requestedModel
        return VrmActorTraits.forActor(actorId, registry: styleStore.registry, modelIdOverride: overrideId)
    }

    private var globEmotion: GlobEmotion {
        switch statusRing {
        case .speaking: return .happy
        case .needsYou: return .surprised
        case .working:  return .neutral
        case .idle, .none: return speaking ? .happy : .neutral
        }
    }

    /// Resolves the provider brand from explicit `provider` metadata or actor identifier tokens.
    public var resolvedBrand: ProviderBrand? {
        ProviderBrand.infer(actorId: actorId, actorName: nil, explicitProvider: provider)
    }

    /// Corner provider badge diameter: 46% of avatar size, minimum 13pt so official marks stay razor-sharp.
    public static func cornerBadgeSize(for avatarSize: CGFloat) -> CGFloat {
        max(13, round(avatarSize * 0.46))
    }

    public var body: some View {
        let paused = reduceMotion || staticShot
        let tTraits = traits
        let gTraits = globTraits
        let geoTraits = geometricTraits
        let vTraits = vrmTraits
        let activeDefinition = effectiveStyleDefinition
        let activeKind = activeDefinition.kind
        let activeEmotion = globEmotion
        let badgeBrand = resolvedBrand
        let badgeSize = Self.cornerBadgeSize(for: size)
        // Throttle idle chip avatars to 15 Hz (30 Hz when speaking) instead of 120 Hz ProMotion
        // so blinking and gaze stay smooth while cutting avatar CPU & AppKit coordinate load by ~8x.
        let frameInterval: TimeInterval = speaking ? (1.0 / 30.0) : (1.0 / 15.0)

        return Group {
            if paused {
                avatarCanvas(
                    now: 0,
                    paused: true,
                    tTraits: tTraits,
                    gTraits: gTraits,
                    geoTraits: geoTraits,
                    vTraits: vTraits,
                    activeDefinition: activeDefinition,
                    activeKind: activeKind,
                    activeEmotion: activeEmotion
                )
            } else {
                TimelineView(.periodic(from: .now, by: frameInterval)) { ctx in
                    avatarCanvas(
                        now: ctx.date.timeIntervalSinceReferenceDate,
                        paused: false,
                        tTraits: tTraits,
                        gTraits: gTraits,
                        geoTraits: geoTraits,
                        vTraits: vTraits,
                        activeDefinition: activeDefinition,
                        activeKind: activeKind,
                        activeEmotion: activeEmotion
                    )
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            if let statusRing {
                Circle()
                    .strokeBorder(statusRing.ringColor, lineWidth: statusRing.ringWidth)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showCornerBadge, let badgeBrand, size >= 15 {
                ProviderCornerBadge(brand: badgeBrand, badgeSize: badgeSize)
                    .offset(x: size * 0.12, y: size * 0.10)
            }
        }
        .background {
            if !staticShot {
                AvatarAnchorRepresentable(anchor: anchor)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func avatarCanvas(
        now: Double,
        paused: Bool,
        tTraits: LivingCharacterTraits,
        gTraits: GlobCharacterTraits,
        geoTraits: GeometricActorTraits,
        vTraits: VrmActorTraits,
        activeDefinition: AvatarStyleDefinition,
        activeKind: AvatarStyleKind,
        activeEmotion: GlobEmotion
    ) -> some View {
        let gaze = resolvedGaze(traits: tTraits, now: now, paused: paused)
        let blink = resolvedBlink(traits: tTraits, now: now, paused: paused)
        let mouth = resolvedMouth(traits: tTraits, now: now, paused: paused)

        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, canvasSize in
            switch activeKind {
            case .illustratedCharacter:
                Self.drawCharacter(
                    in: &context,
                    size: canvasSize,
                    traits: tTraits,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    suppressInternalBorder: statusRing != nil
                )
            case .imagePack:
                ImagePackAvatarRenderer.drawImagePackPortrait(
                    in: &context,
                    size: canvasSize,
                    actorId: actorId,
                    definition: activeDefinition,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    suppressInternalBorder: statusRing != nil
                )
            case .globs:
                GlobsAvatarView.drawGlob(
                    in: &context,
                    size: canvasSize,
                    traits: gTraits,
                    emotion: activeEmotion,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    time: paused ? 0 : now,
                    circularFrame: true,
                    suppressInternalBorder: statusRing != nil
                )
            case .generated, .custom:
                GeometricAvatarView.drawShape(
                    in: &context,
                    size: canvasSize,
                    traits: geoTraits,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    circularFrame: true,
                    suppressInternalBorder: statusRing != nil
                )
            case .vrm:
                VrmAvatarView.drawVrmBust(
                    in: &context,
                    size: canvasSize,
                    traits: vTraits,
                    isDark: colorScheme == .dark,
                    look: gaze,
                    blink: blink,
                    mouthOpen: mouth,
                    speaking: speaking,
                    suppressInternalBorder: statusRing != nil
                )
            }
        }
    }

    @MainActor
    private func resolvedGaze(traits: LivingCharacterTraits, now: Double, paused: Bool) -> CGPoint {
        if let override = lookOverride {
            return LivingCharacterMotion.clampedGaze(x: Double(override.x), y: Double(override.y))
        }
        if reduceMotion { return .zero }
        if staticShot { return traits.staticPreviewGaze }
        if paused { return .zero }

        let target: CGPoint
        if let center = anchor.screenCenter() {
            let mouse = NSEvent.mouseLocation
            // AppKit screen Y grows upward; SwiftUI Canvas Y grows downward.
            let dx = Double(mouse.x - center.x)
            let dy = -Double(mouse.y - center.y)
            target = LivingCharacterMotion.gazeFromScreenDelta(dx: dx, dy: dy, radius: 220.0)
        } else {
            let driftX = 0.22 * sin(now * 0.45 + Double(traits.hash & 0xFF) * 0.05)
            let driftY = 0.12 * cos(now * 0.35 + Double((traits.hash >> 8) & 0xFF) * 0.05)
            target = LivingCharacterMotion.clampedGaze(x: driftX, y: driftY)
        }
        return gazeSmoother.sample(target: target, now: now, reduceMotion: reduceMotion)
    }

    private func resolvedBlink(traits: LivingCharacterTraits, now: Double, paused: Bool) -> Double {
        if let override = blinkOverride {
            return LivingCharacterMotion.clamp(override, min: 0, max: 1)
        }
        if reduceMotion || staticShot || paused { return 0 }
        // Normalize elapsed time modulo a clean cycle so periodic blinking starts smoothly.
        let positiveT = abs(now.truncatingRemainder(dividingBy: 3600.0))
        return LivingCharacterMotion.blinkWeight(at: positiveT, schedule: traits.blink)
    }

    private func resolvedMouth(traits: LivingCharacterTraits, now: Double, paused: Bool) -> Double {
        if let override = mouthOverride {
            return LivingCharacterMotion.clamp(override, min: 0, max: 1)
        }
        if !speaking { return 0 }
        if staticShot { return 0.56 }
        return LivingCharacterMotion.mouthAperture(
            speaking: speaking,
            speechLevel: speechLevel,
            time: paused ? 0 : now,
            seed: traits.hash,
            reduceMotion: reduceMotion
        )
    }

    // MARK: - Vector Drawing (100x100 canonical coordinate grid matching show-an-ai-as-a-living-face)

    private static func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(.sRGB,
              red: Double((hex >> 16) & 0xFF) / 255.0,
              green: Double((hex >> 8) & 0xFF) / 255.0,
              blue: Double(hex & 0xFF) / 255.0,
              opacity: opacity)
    }

    private static func drawCharacter(
        in context: inout GraphicsContext,
        size: CGSize,
        traits: LivingCharacterTraits,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        suppressInternalBorder: Bool = false
    ) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }
        let s = side / 100.0
        let ox = (size.width - side) * 0.5
        let oy = (size.height - side) * 0.5

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s)
        }

        // Crisp stroke thickness calibrated so 20pt chips stay razor-sharp like Notion editorial ink.
        let inkWidth = max(0.85, side * 0.044)
        let fineWidth = max(0.65, side * 0.032)

        let bgColor = srgb(isDark ? traits.backdrop.darkHex : traits.backdrop.lightHex)
        let accentColor = srgb(traits.backdrop.accentHex)
        let paperColor = srgb(isDark ? 0xF7F2E8 : 0xFFFDF8)
        let inkColor = srgb(0x1C1917)
        let blushColor = srgb(0xE58A8A, opacity: 0.52)
        let tongueColor = srgb(0xD96B6B)

        // When an explicit statusRing owns the outer border, fill edge-to-edge cleanly
        // with zero internal accent halo or clashing purple border underneath.
        let ringInset: CGFloat = suppressInternalBorder ? 0.0 : (speaking ? 4.5 : 2.5)
        let circleRect = rect(ringInset, ringInset, 100 - ringInset * 2, 100 - ringInset * 2)
        let circlePath = Path(ellipseIn: circleRect)

        if speaking && !suppressInternalBorder {
            let haloAlpha = 0.28 + 0.26 * mouthOpen
            context.stroke(
                Path(ellipseIn: rect(1.2, 1.2, 97.6, 97.6)),
                with: .color(accentColor.opacity(haloAlpha)),
                lineWidth: max(1.2, side * 0.075)
            )
        }

        // 1. Warm pastel circular backdrop
        context.fill(circlePath, with: .color(bgColor))

        // 2. Clipped character portrait inside the circular frame
        context.drawLayer { layer in
            layer.clip(to: circlePath)

            let cx: CGFloat = 50
            let cy: CGFloat = 56
            let rx = traits.head.rx
            let ry = traits.head.ry
            let chin = traits.head.chin

            // Shoulders / cozy sweater neckline
            var shoulders = Path()
            shoulders.move(to: pt(cx - 29, 99))
            shoulders.addQuadCurve(to: pt(cx, 82), control: pt(cx - 23, 82))
            shoulders.addQuadCurve(to: pt(cx + 29, 99), control: pt(cx + 23, 82))
            shoulders.closeSubpath()
            layer.fill(shoulders, with: .color(accentColor))
            layer.stroke(shoulders, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth, lineJoin: .round))

            // Back topper layer (bob silhouette, curly halo, or animal/raccoon ears)
            drawTopperBack(
                in: &layer,
                topper: traits.topper,
                cx: cx, cy: cy, rx: rx, ry: ry,
                pt: pt, rect: rect,
                ink: inkColor, blush: blushColor
            )

            // Side ears when not covered by bob or curls
            if traits.topper != .bob && traits.topper != .curls {
                for sign: CGFloat in [-1, 1] {
                    let earRect = rect(cx + sign * (rx - 1) - 4.6, cy + 2 - 4.6, 9.2, 9.2)
                    let earPath = Path(ellipseIn: earRect)
                    layer.fill(earPath, with: .color(paperColor))
                    layer.stroke(earPath, with: .color(inkColor), lineWidth: inkWidth)
                }
            }

            // Head silhouette (warm cream paper + clean charcoal ink)
            var headPath = Path()
            headPath.move(to: pt(cx - rx, cy - 2))
            headPath.addCurve(
                to: pt(cx + rx, cy - 2),
                control1: pt(cx - rx, cy - ry - 1),
                control2: pt(cx + rx, cy - ry - 1)
            )
            headPath.addCurve(
                to: pt(cx, cy + ry + chin * 0.4),
                control1: pt(cx + rx, cy + ry - chin),
                control2: pt(cx + rx * 0.55, cy + ry + chin * 0.4)
            )
            headPath.addCurve(
                to: pt(cx - rx, cy - 2),
                control1: pt(cx - rx * 0.55, cy + ry + chin * 0.4),
                control2: pt(cx - rx, cy + ry - chin)
            )
            headPath.closeSubpath()
            layer.fill(headPath, with: .color(paperColor))
            layer.stroke(headPath, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth, lineJoin: .round))

            // Blush or freckles
            let leftEyeX = cx - 9.8
            let rightEyeX = cx + 9.8
            let eyeY = cy - 1.5
            let cheekY = eyeY + 8.5

            switch traits.blush {
            case .none:
                break
            case .rosy:
                layer.fill(Path(ellipseIn: rect(cx - 17.5 - 4.4, cheekY - 2.6, 8.8, 5.2)), with: .color(blushColor))
                layer.fill(Path(ellipseIn: rect(cx + 17.5 - 4.4, cheekY - 2.6, 8.8, 5.2)), with: .color(blushColor))
            case .freckles:
                let dots: [(CGFloat, CGFloat)] = [
                    (cx - 19, cheekY - 0.8), (cx - 16, cheekY + 1.2), (cx - 13.5, cheekY - 0.6),
                    (cx + 19, cheekY - 0.8), (cx + 16, cheekY + 1.2), (cx + 13.5, cheekY - 0.6),
                ]
                for (fx, fy) in dots {
                    layer.fill(Path(ellipseIn: rect(fx - 1.1, fy - 1.1, 2.2, 2.2)), with: .color(inkColor.opacity(0.36)))
                }
            }

            // Expressive eyes with live gaze-tracking pupils + natural blink
            let pupilDx = look.x * 3.1
            let pupilDy = look.y * 2.3
            let eyeScaleY = CGFloat(max(0.08, 1.0 - blink))

            if blink >= 0.78 {
                for ex in [leftEyeX, rightEyeX] {
                    var lid = Path()
                    lid.move(to: pt(ex - 4.2, eyeY + 0.5))
                    lid.addQuadCurve(to: pt(ex + 4.2, eyeY + 0.5), control: pt(ex, eyeY + 3.8))
                    layer.stroke(lid, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth, lineCap: .round))
                }
            } else {
                for ex in [leftEyeX, rightEyeX] {
                    let scleraRx: CGFloat = 5.4
                    let scleraRy: CGFloat = 5.6 * eyeScaleY
                    let scleraPath = Path(ellipseIn: rect(ex - scleraRx, eyeY - scleraRy, scleraRx * 2, scleraRy * 2))
                    layer.fill(scleraPath, with: .color(.white))
                    if traits.eyewear == .none {
                        layer.stroke(scleraPath, with: .color(inkColor.opacity(0.32)), lineWidth: fineWidth * 0.65)
                    }

                    let px = ex + pupilDx
                    let py = eyeY + pupilDy
                    let prx: CGFloat = 2.75
                    let pry: CGFloat = max(0.75, 2.85 * eyeScaleY)
                    let pupilPath = Path(ellipseIn: rect(px - prx, py - pry, prx * 2, pry * 2))
                    layer.fill(pupilPath, with: .color(inkColor))

                    if blink < 0.45 {
                        let clR: CGFloat = 1.05
                        let clPath = Path(ellipseIn: rect(px - 0.95 - clR, py - 0.95 * eyeScaleY - clR, clR * 2, clR * 2))
                        layer.fill(clPath, with: .color(.white))
                    }
                }
            }

            // Brows (respond gently to gaze Y)
            let browBaseY = eyeY - 9.4 + look.y * 1.1
            let leftCuriousLift: CGFloat = traits.brows == .curious ? -1.5 : 0
            let browArch: CGFloat = traits.brows == .straight ? 0 : -2.0

            var leftBrow = Path()
            leftBrow.move(to: pt(leftEyeX - 5.0, browBaseY + leftCuriousLift))
            leftBrow.addQuadCurve(
                to: pt(leftEyeX + 4.4, browBaseY + leftCuriousLift),
                control: pt(leftEyeX, browBaseY + browArch + leftCuriousLift)
            )
            layer.stroke(leftBrow, with: .color(inkColor), style: StrokeStyle(lineWidth: fineWidth * 0.92, lineCap: .round))

            var rightBrow = Path()
            rightBrow.move(to: pt(rightEyeX - 4.4, browBaseY))
            rightBrow.addQuadCurve(
                to: pt(rightEyeX + 5.0, browBaseY),
                control: pt(rightEyeX, browBaseY + browArch)
            )
            layer.stroke(rightBrow, with: .color(inkColor), style: StrokeStyle(lineWidth: fineWidth * 0.92, lineCap: .round))

            // Optional eyewear (clean thin wire round or square glasses so eyes stay bright & readable)
            let wireWidth = fineWidth * 0.78
            switch traits.eyewear {
            case .none:
                break
            case .round:
                let r: CGFloat = 8.4
                layer.stroke(Path(ellipseIn: rect(leftEyeX - r, eyeY - r, r * 2, r * 2)), with: .color(inkColor), lineWidth: wireWidth)
                layer.stroke(Path(ellipseIn: rect(rightEyeX - r, eyeY - r, r * 2, r * 2)), with: .color(inkColor), lineWidth: wireWidth)
                var bridge = Path()
                bridge.move(to: pt(leftEyeX + r, eyeY))
                bridge.addQuadCurve(to: pt(rightEyeX - r, eyeY), control: pt(cx, eyeY - 2.0))
                layer.stroke(bridge, with: .color(inkColor), style: StrokeStyle(lineWidth: wireWidth, lineCap: .round))
            case .square:
                let leftFrame = Path(roundedRect: rect(leftEyeX - 8.6, eyeY - 7.1, 17.2, 14.2), cornerRadius: 3.4 * s)
                let rightFrame = Path(roundedRect: rect(rightEyeX - 8.6, eyeY - 7.1, 17.2, 14.2), cornerRadius: 3.4 * s)
                layer.stroke(leftFrame, with: .color(inkColor), lineWidth: wireWidth)
                layer.stroke(rightFrame, with: .color(inkColor), lineWidth: wireWidth)
                var bridge = Path()
                bridge.move(to: pt(leftEyeX + 8.6, eyeY))
                bridge.addLine(to: pt(rightEyeX - 8.6, eyeY))
                layer.stroke(bridge, with: .color(inkColor), lineWidth: wireWidth)
            }

            // Speaking lip-sync mouth or calm Notion smile
            let mouthY = cy + 12.2
            if mouthOpen > 0.05 {
                let mRx = CGFloat(4.2 + 2.6 * mouthOpen)
                let mRy = CGFloat(1.8 + 5.6 * mouthOpen)
                let mouthPath = Path(ellipseIn: rect(cx - mRx, mouthY - mRy, mRx * 2, mRy * 2))
                layer.fill(mouthPath, with: .color(inkColor))
                if mouthOpen > 0.45 {
                    let tRx = CGFloat(2.6 + 1.0 * mouthOpen)
                    let tRy = CGFloat(1.2 + 1.4 * mouthOpen)
                    let tonguePath = Path(ellipseIn: rect(cx - tRx, mouthY + CGFloat(2.4 * mouthOpen) - tRy, tRx * 2, tRy * 2))
                    layer.fill(tonguePath, with: .color(tongueColor))
                }
            } else {
                var smile = Path()
                smile.move(to: pt(cx - 6.4, mouthY))
                smile.addQuadCurve(to: pt(cx + 6.4, mouthY), control: pt(cx, mouthY + 4.0))
                layer.stroke(smile, with: .color(inkColor), style: StrokeStyle(lineWidth: inkWidth * 0.95, lineCap: .round))
            }

            // Front topper layer (tuft, bob bangs, beanie, cap, front curls, ear tuft)
            drawTopperFront(
                in: &layer,
                topper: traits.topper,
                cx: cx, cy: cy, rx: rx, ry: ry,
                s: s,
                pt: pt, rect: rect,
                ink: inkColor, accent: accentColor,
                inkWidth: inkWidth
            )
        }

        // 3. Crisp outer circular frame border (omitted when an explicit statusRing owns the ring)
        if !suppressInternalBorder {
            let borderColor = speaking
                ? accentColor.opacity(0.92)
                : (isDark ? Color.white.opacity(0.22) : inkColor.opacity(0.20))
            context.stroke(
                circlePath,
                with: .color(borderColor),
                lineWidth: speaking ? max(1.0, side * 0.055) : max(0.6, side * 0.028)
            )
        }
    }

    private static func drawTopperBack(
        in layer: inout GraphicsContext,
        topper: LivingCharacterTraits.Topper,
        cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat,
        pt: (CGFloat, CGFloat) -> CGPoint,
        rect: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect,
        ink: Color,
        blush: Color
    ) {
        switch topper {
        case .bob:
            var bob = Path()
            bob.move(to: pt(cx - rx - 4, cy + 14))
            bob.addQuadCurve(to: pt(cx, cy - ry - 9), control: pt(cx - rx - 6, cy - ry - 6))
            bob.addQuadCurve(to: pt(cx + rx + 4, cy + 14), control: pt(cx + rx + 6, cy - ry - 6))
            bob.addLine(to: pt(cx + rx - 2, cy + 15))
            bob.addQuadCurve(to: pt(cx, cy - ry + 4), control: pt(cx + rx - 1, cy - 6))
            bob.addQuadCurve(to: pt(cx - rx + 2, cy + 15), control: pt(cx - rx + 1, cy - 6))
            bob.closeSubpath()
            layer.fill(bob, with: .color(ink))
        case .curls:
            let puffs: [(CGFloat, CGFloat, CGFloat)] = [
                (cx - rx + 1, cy - 8, 10),
                (cx + rx - 1, cy - 8, 10),
                (cx - rx + 6, cy - ry + 2, 11),
                (cx + rx - 6, cy - ry + 2, 11),
                (cx, cy - ry - 3, 12),
            ]
            for (px, py, r) in puffs {
                layer.fill(Path(ellipseIn: rect(px - r, py - r, r * 2, r * 2)), with: .color(ink))
            }
        case .ears:
            for sign: CGFloat in [-1, 1] {
                var outer = Path()
                outer.move(to: pt(cx + sign * 21, cy - ry + 11))
                outer.addLine(to: pt(cx + sign * 26, cy - ry - 11))
                outer.addQuadCurve(to: pt(cx + sign * 9, cy - ry + 3), control: pt(cx + sign * 17, cy - ry - 11))
                outer.closeSubpath()
                layer.fill(outer, with: .color(ink))

                var inner = Path()
                inner.move(to: pt(cx + sign * 19, cy - ry + 7))
                inner.addLine(to: pt(cx + sign * 22, cy - ry - 5))
                inner.addLine(to: pt(cx + sign * 12, cy - ry + 3))
                inner.closeSubpath()
                layer.fill(inner, with: .color(blush.opacity(0.85)))
            }
        case .tuft, .beanie, .cap:
            break
        }
    }

    private static func drawTopperFront(
        in layer: inout GraphicsContext,
        topper: LivingCharacterTraits.Topper,
        cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat,
        s: CGFloat,
        pt: (CGFloat, CGFloat) -> CGPoint,
        rect: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect,
        ink: Color,
        accent: Color,
        inkWidth: CGFloat
    ) {
        switch topper {
        case .tuft:
            var tuft = Path()
            tuft.move(to: pt(cx - 15, cy - ry + 5))
            tuft.addQuadCurve(to: pt(cx + 4, cy - ry - 3), control: pt(cx - 6, cy - ry - 12))
            tuft.addQuadCurve(to: pt(cx + 16, cy - ry + 2), control: pt(cx + 10, cy - ry - 13))
            tuft.addQuadCurve(to: pt(cx - 15, cy - ry + 5), control: pt(cx + 4, cy - ry + 8))
            tuft.closeSubpath()
            layer.fill(tuft, with: .color(ink))
        case .bob:
            var bangs = Path()
            bangs.move(to: pt(cx - rx + 1, cy - 8))
            bangs.addQuadCurve(to: pt(cx + rx - 1, cy - 12), control: pt(cx - 6, cy - ry + 6))
            bangs.addQuadCurve(to: pt(cx, cy - ry - 7), control: pt(cx + rx - 3, cy - ry - 5))
            bangs.addQuadCurve(to: pt(cx - rx + 1, cy - 8), control: pt(cx - rx + 3, cy - ry - 5))
            bangs.closeSubpath()
            layer.fill(bangs, with: .color(ink))
        case .beanie:
            let brimY = cy - ry + 9
            let pom = Path(ellipseIn: rect(cx - 5, cy - ry - 15, 10, 10))
            layer.fill(pom, with: .color(accent))
            layer.stroke(pom, with: .color(ink), lineWidth: inkWidth)

            var dome = Path()
            dome.move(to: pt(cx - rx - 1, brimY))
            dome.addQuadCurve(to: pt(cx, cy - ry - 10), control: pt(cx - rx + 2, cy - ry - 11))
            dome.addQuadCurve(to: pt(cx + rx + 1, brimY), control: pt(cx + rx - 2, cy - ry - 11))
            dome.closeSubpath()
            layer.fill(dome, with: .color(accent))
            layer.stroke(dome, with: .color(ink), style: StrokeStyle(lineWidth: inkWidth, lineJoin: .round))

            let cuff = Path(roundedRect: rect(cx - rx - 2, brimY - 4, (rx + 2) * 2, 8), cornerRadius: 4 * s)
            layer.fill(cuff, with: .color(accent))
            layer.stroke(cuff, with: .color(ink), lineWidth: inkWidth)
        case .cap:
            let brimY = cy - ry + 8
            var crown = Path()
            crown.move(to: pt(cx - rx, brimY))
            crown.addQuadCurve(to: pt(cx, cy - ry - 10), control: pt(cx - rx + 3, cy - ry - 11))
            crown.addQuadCurve(to: pt(cx + rx, brimY), control: pt(cx + rx - 3, cy - ry - 11))
            crown.closeSubpath()
            layer.fill(crown, with: .color(accent))
            layer.stroke(crown, with: .color(ink), style: StrokeStyle(lineWidth: inkWidth, lineJoin: .round))

            var brim = Path()
            brim.move(to: pt(cx - rx - 2, brimY))
            brim.addQuadCurve(to: pt(cx + rx + 11, brimY + 1.5), control: pt(cx + 6, brimY - 3))
            brim.addQuadCurve(to: pt(cx - rx - 1, brimY + 2), control: pt(cx + 8, brimY + 5))
            brim.closeSubpath()
            layer.fill(brim, with: .color(ink))
        case .curls:
            let frontCurls: [(CGFloat, CGFloat, CGFloat)] = [
                (cx - 10, cy - ry + 2, 7.5),
                (cx + 2, cy - ry, 8.0),
                (cx + 13, cy - ry + 3, 7.0),
            ]
            for (fx, fy, r) in frontCurls {
                layer.fill(Path(ellipseIn: rect(fx - r, fy - r, r * 2, r * 2)), with: .color(ink))
            }
        case .ears:
            var tuft = Path()
            tuft.move(to: pt(cx - 7, cy - ry + 4))
            tuft.addQuadCurve(to: pt(cx + 8, cy - ry + 4), control: pt(cx, cy - ry - 5))
            tuft.addQuadCurve(to: pt(cx - 7, cy - ry + 4), control: pt(cx, cy - ry + 6))
            tuft.closeSubpath()
            layer.fill(tuft, with: .color(ink))
        }
    }
}

/// Even-odd crescent cutout shape that carves an exact `cutoutRadius` arc out of the
/// overlapped right circle so the separation gap shows the real surface underneath.
private struct AvatarOverlapCutoutShape: Shape {
    let stepX: CGFloat
    let cutoutRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect.insetBy(dx: -4, dy: -4))
        let leftCenter = CGPoint(x: rect.midX - stepX, y: rect.midY)
        path.addEllipse(in: CGRect(
            x: leftCenter.x - cutoutRadius,
            y: leftCenter.y - cutoutRadius,
            width: cutoutRadius * 2,
            height: cutoutRadius * 2
        ))
        return path
    }
}

/// Full-bleed circular provider medallion matching the exact diameter of `LivingActorAvatar`
/// inside an `ActorIdentityStack`.
public struct ProviderCircleBadge: View {
    public let brand: ProviderBrand
    public let size: CGFloat

    public init(brand: ProviderBrand, size: CGFloat) {
        self.brand = brand
        self.size = size
    }

    private var backdropFill: Color {
        switch brand {
        case .t3Code:
            return Color(.sRGB, red: 0.09, green: 0.09, blue: 0.24, opacity: 1.0)
        case .aider:
            return Color(.sRGB, red: 0.02, green: 0.16, blue: 0.08, opacity: 1.0)
        default:
            return Theme.Palette.surfaceRaised
        }
    }

    public var body: some View {
        let isAppIcon = brand.preservesOriginalIconColors
        let logoSize = isAppIcon ? size * 0.90 : size * 0.68
        let opticalOffsetX: CGFloat = isAppIcon ? size * 0.10 : size * 0.06

        ZStack {
            Circle()
                .fill(backdropFill)
            ProviderLogoView(brand: brand, size: logoSize)
                .offset(x: opticalOffsetX)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }
}

/// Supplemental vector provider marks rendered inside `ActorIdentityStack`
/// when `ProviderBrand` does not bundle a matching icon (e.g., Qwen purple mark
/// from `tools/screens/read-data/provider-icons.json`).
public enum SupplementalProviderBadgeBrand: String, CaseIterable, Sendable, Equatable {
    case qwen

    /// Official Qwen brand purple (`#615CED`, matching `provider-icons.json`).
    public static let qwenBrandColor = Color(.sRGB, red: 0x61 / 255.0, green: 0x5C / 255.0, blue: 0xED / 255.0, opacity: 1.0)

    /// Matches canonical provider/model tokens for supplemental marks.
    public static func resolve(actorId: String, explicitProvider: String?) -> SupplementalProviderBadgeBrand? {
        func matchesQwen(_ raw: String?) -> Bool {
            guard let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !cleaned.isEmpty else {
                return false
            }
            if cleaned == "qwen" || cleaned == "qwen4" || cleaned == "qwen3" || cleaned == "qwen2" || cleaned == "splash" {
                return true
            }
            let tokens = cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            return tokens.contains(where: { tok in
                tok == "qwen" || tok == "qwen4" || tok == "qwen3" || tok == "qwen2" || tok == "splash" || tok.hasPrefix("qwen")
            })
        }
        if matchesQwen(explicitProvider) || matchesQwen(actorId) {
            return .qwen
        }
        return nil
    }
}

/// Exact 24×24 vector geometry for the official Qwen mark (`tools/screens/read-data/provider-icons.json`).
private struct QwenMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return Path() }
        let s = side / 24.0
        let ox = rect.minX + (rect.width - side) * 0.5
        let oy = rect.minY + (rect.height - side) * 0.5
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }

        var path = Path()
        // Top-right bar
        path.move(to: p(19.713, 2.825))
        path.addLine(to: p(13.806, 2.825))
        path.addCurve(to: p(13.610, 2.097), control1: p(13.806, 2.574), control2: p(13.740, 2.322))
        path.addLine(to: p(12.819, 0.728))
        path.addCurve(to: p(11.559, 0.000), control1: p(12.558, 0.278), control2: p(12.079, 0.001))
        path.addLine(to: p(9.979, 0.000))
        path.addCurve(to: p(8.719, 0.728), control1: p(9.459, 0.000), control2: p(8.979, 0.275))
        path.addLine(to: p(6.299, 4.918))
        path.addCurve(to: p(6.299, 6.371), control1: p(6.039, 5.367), control2: p(6.039, 5.922))
        path.addLine(to: p(7.090, 7.741))
        path.addCurve(to: p(8.350, 8.468), control1: p(7.350, 8.189), control2: p(7.830, 8.468))
        path.addLine(to: p(19.710, 8.468))
        path.addCurve(to: p(20.970, 7.740), control1: p(20.230, 8.468), control2: p(20.710, 8.193))
        path.addLine(to: p(21.760, 6.370))
        path.addCurve(to: p(21.760, 4.919), control1: p(22.019, 5.921), control2: p(22.019, 5.368))
        path.addLine(to: p(20.970, 3.549))
        path.addCurve(to: p(19.710, 2.821), control1: p(20.709, 3.099), control2: p(20.230, 2.822))
        path.closeSubpath()

        // Left-bottom bar
        path.move(to: p(0.195, 9.905))
        path.addLine(to: p(3.146, 15.020))
        path.addCurve(to: p(2.615, 15.551), control1: p(2.926, 15.148), control2: p(2.743, 15.331))
        path.addLine(to: p(1.824, 16.921))
        path.addCurve(to: p(1.824, 18.373), control1: p(1.564, 17.370), control2: p(1.564, 17.924))
        path.addLine(to: p(2.614, 19.743))
        path.addCurve(to: p(3.874, 20.470), control1: p(2.874, 20.191), control2: p(3.354, 20.470))
        path.addLine(to: p(8.714, 20.470))
        path.addCurve(to: p(9.974, 19.742), control1: p(9.234, 20.470), control2: p(9.714, 20.195))
        path.addLine(to: p(10.764, 18.372))
        path.addCurve(to: p(10.764, 16.921), control1: p(11.023, 17.923), control2: p(11.023, 17.370))
        path.addLine(to: p(5.086, 7.083))
        path.addCurve(to: p(3.826, 6.355), control1: p(4.825, 6.633), control2: p(4.346, 6.356))
        path.addLine(to: p(2.246, 6.355))
        path.addCurve(to: p(0.986, 7.083), control1: p(1.726, 6.355), control2: p(1.246, 6.631))
        path.addLine(to: p(0.196, 8.453))
        path.addCurve(to: p(0.196, 9.905), control1: p(-0.064, 8.902), control2: p(-0.064, 9.456))
        path.closeSubpath()

        // Bottom-right bar
        path.move(to: p(16.084, 23.272))
        path.addLine(to: p(19.035, 18.157))
        path.addCurve(to: p(19.763, 18.353), control1: p(19.252, 18.282), control2: p(19.504, 18.353))
        path.addLine(to: p(21.345, 18.353))
        path.addCurve(to: p(22.605, 17.625), control1: p(21.865, 18.353), control2: p(22.345, 18.078))
        path.addLine(to: p(23.395, 16.255))
        path.addCurve(to: p(23.395, 14.804), control1: p(23.654, 15.806), control2: p(23.654, 15.253))
        path.addLine(to: p(20.975, 10.613))
        path.addCurve(to: p(19.716, 9.885), control1: p(20.715, 10.164), control2: p(20.235, 9.887))
        path.addLine(to: p(18.134, 9.885))
        path.addCurve(to: p(16.875, 10.613), control1: p(17.614, 9.885), control2: p(17.134, 10.161))
        path.addLine(to: p(11.197, 20.451))
        path.addCurve(to: p(11.197, 21.903), control1: p(10.937, 20.900), control2: p(10.937, 21.454))
        path.addLine(to: p(11.987, 23.273))
        path.addCurve(to: p(13.247, 24.000), control1: p(12.247, 23.721), control2: p(12.727, 24.000))
        path.addLine(to: p(14.829, 24.000))
        path.addCurve(to: p(16.089, 23.272), control1: p(15.349, 24.000), control2: p(15.829, 23.725))
        path.closeSubpath()

        return path
    }
}

/// Full-bleed circular provider medallion matching `ProviderCircleBadge` geometry 1:1
/// for supplemental provider marks (such as Qwen purple).
public struct SupplementalProviderCircleBadge: View {
    public let brand: SupplementalProviderBadgeBrand
    public let size: CGFloat

    public init(brand: SupplementalProviderBadgeBrand, size: CGFloat) {
        self.brand = brand
        self.size = size
    }

    public var body: some View {
        let logoSize = size * 0.66
        let opticalOffsetX = size * 0.06

        ZStack {
            Circle()
                .fill(Theme.Palette.surfaceRaised)
            switch brand {
            case .qwen:
                QwenMarkShape()
                    .fill(SupplementalProviderBadgeBrand.qwenBrandColor)
                    .frame(width: logoSize, height: logoSize)
                    .offset(x: opticalOffsetX)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }
}

/// Horizontally level, equal-diameter overlapping identity stack:
/// `[LivingActorAvatar (with status ring)] ⫘ [HarnessBadge] ⫘ [ModelBadge]`.
///
/// - Circle 1 (`zIndex(3)`): `LivingActorAvatar` at full `size`, `showCornerBadge: false`,
///   wrapped in its single clean `statusRing`.
/// - Circle 2 (`zIndex(2)`): equal-diameter Harness badge (when known) overlapped by
///   `overlap(for: size)` (`30%`) with a crisp `1.5pt` negative-space cutout arc.
/// - Circle 3 (`zIndex(1)`): equal-diameter Model badge (when known and distinct from harness)
///   overlapped by `overlap(for: size)` (`30%`) with the same `1.5pt` negative-space cutout arc.
public struct ActorIdentityStack: View {
    public static let overlapFraction: CGFloat = 0.30
    public static let cutoutWidth: CGFloat = 1.5

    public let actorId: String
    public let size: CGFloat
    public let status: ActorAvatarStatus
    public let speechLevel: Double
    public let provider: String?
    public let harness: String?
    public let model: String?
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?

    public init(
        actorId: String,
        size: CGFloat = 22,
        status: ActorAvatarStatus = .idle,
        speechLevel: Double = 0,
        provider: String? = nil,
        harness: String? = nil,
        model: String? = nil,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil
    ) {
        self.actorId = actorId
        self.size = size
        self.status = status
        self.speechLevel = speechLevel
        self.provider = provider
        self.harness = harness
        self.model = model
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
    }

    private enum ResolvedBadge: Equatable {
        case brand(ProviderBrand)
        case supplemental(SupplementalProviderBadgeBrand)

        var dedupeKey: String {
            switch self {
            case .brand(let b): return "brand:\(b.rawValue)"
            case .supplemental(let s): return "supp:\(s.rawValue)"
            }
        }
    }

    private func resolveBadge(explicit: String?, allowActorIdInference: Bool) -> ResolvedBadge? {
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            if let supp = SupplementalProviderBadgeBrand.resolve(actorId: "", explicitProvider: trimmed) {
                return .supplemental(supp)
            }
            if let brand = ProviderBrand.infer(actorId: "", actorName: nil, explicitProvider: trimmed),
               brand != .custom,
               brand.assetName != nil {
                return .brand(brand)
            }
        }
        if allowActorIdInference {
            if let supp = SupplementalProviderBadgeBrand.resolve(actorId: actorId, explicitProvider: trimmed) {
                return .supplemental(supp)
            }
            if let brand = ProviderBrand.infer(actorId: actorId, actorName: nil, explicitProvider: trimmed),
               brand != .custom,
               brand.assetName != nil {
                return .brand(brand)
            }
        }
        return nil
    }

    private var resolvedBadges: [ResolvedBadge] {
        var badges: [ResolvedBadge] = []
        let primaryHarness = resolveBadge(explicit: harness, allowActorIdInference: harness == nil && model == nil)
            ?? resolveBadge(explicit: provider, allowActorIdInference: true)
        if let primaryHarness {
            badges.append(primaryHarness)
        }
        if let modelBadge = resolveBadge(explicit: model, allowActorIdInference: false),
           !badges.contains(modelBadge) {
            badges.append(modelBadge)
        }
        return badges
    }

    /// Supplemental provider brand rendered when explicit/inferred metadata targets a brand
    /// not covered by `ProviderBrand` (e.g., Qwen).
    public var resolvedSupplementalBrand: SupplementalProviderBadgeBrand? {
        for badge in resolvedBadges {
            if case .supplemental(let s) = badge { return s }
        }
        return nil
    }

    /// Official provider brand to render in the first logo circle (`nil` when unknown or supplemental).
    public var resolvedBrand: ProviderBrand? {
        for badge in resolvedBadges {
            if case .brand(let b) = badge { return b }
        }
        return nil
    }

    /// Number of overlapping logo circles rendered beside the living avatar (`0`, `1`, or `2`).
    public var badgeCount: Int { resolvedBadges.count }

    /// True when at least one overlapping logo circle is rendered alongside the living avatar.
    public var hasProviderBadge: Bool {
        !resolvedBadges.isEmpty
    }

    /// Horizontal overlap in points (`round(size * 0.30)` -> 7pt at 22pt, 8pt at 26pt).
    public static func overlap(for size: CGFloat) -> CGFloat {
        round(size * overlapFraction)
    }

    /// Combined width of the stack (`size + badgeCount * (size - overlap)`).
    public var totalWidth: CGFloat {
        let count = badgeCount
        guard count > 0 else { return size }
        return size + CGFloat(count) * (size - Self.overlap(for: size))
    }

    @ViewBuilder
    private func badgeCircle(_ badge: ResolvedBadge) -> some View {
        switch badge {
        case .supplemental(let supplemental):
            SupplementalProviderCircleBadge(brand: supplemental, size: size)
        case .brand(let brand):
            ProviderCircleBadge(brand: brand, size: size)
        }
    }

    public var body: some View {
        let overlap = Self.overlap(for: size)
        let badges = resolvedBadges

        HStack(alignment: .center, spacing: -overlap) {
            LivingActorAvatar(
                actorId: actorId,
                size: size,
                speaking: status == .speaking,
                speechLevel: speechLevel,
                provider: harness ?? provider ?? model,
                showCornerBadge: false,
                statusRing: status,
                lookOverride: lookOverride,
                blinkOverride: blinkOverride,
                mouthOverride: mouthOverride
            )
            .zIndex(Double(badges.count + 2))

            ForEach(Array(badges.enumerated()), id: \.offset) { index, badge in
                badgeCircle(badge)
                    .mask(
                        AvatarOverlapCutoutShape(
                            stepX: size - overlap,
                            cutoutRadius: size * 0.5 + Self.cutoutWidth
                        )
                        .fill(style: FillStyle(eoFill: true))
                    )
                    .zIndex(Double(badges.count + 1 - index))
            }
        }
        .frame(height: size)
        .accessibilityHidden(true)
    }
}
