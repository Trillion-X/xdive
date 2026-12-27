import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

private struct AvatarStyleOverrideKey: EnvironmentKey { static let defaultValue: AvatarStylePreference? = nil }

public extension EnvironmentValues {
    /// xdive's name for `livingFaceStill`: a still picture is drawn (`ImageRenderer`, `--shot`). Always false in the live app.
    var livingAvatarStatic: Bool {
        get { livingFaceStill }
        set { livingFaceStill = newValue }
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

public enum ActorAvatarStatus: String, CaseIterable, Sendable, Equatable {
    case idle
    case working
    case needsYou
    case speaking

    public var ringColor: Color {
        switch self {
        case .speaking: return Theme.Palette.canopy
        case .needsYou: return Theme.dynamic(0xEA580C, 0xFF7A45)
        case .working, .idle: return .clear
        }
    }
}

/// A decision has its own ID. A question asked in a chat has the time that step began.
public enum QuestionMotion {
    static let name = "bounce"

    public static func call(id: String?, work: AIAtWork?) -> MotionCall? {
        if let id { return MotionCall(name, run: id.hashValue) }
        guard let work, work.needsYou else { return nil }
        return MotionCall(name, run: work.since_ms.hashValue)
    }
}

/// A character and its live expression. Only speech and calls for attention colour its outline.
public struct LivingActorAvatar: View {
    public let actorId: String
    public let size: CGFloat
    public let speaking: Bool
    public let speechLevel: Double?
    public let status: ActorAvatarStatus?
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?
    public let styleOverride: AvatarStylePreference?
    public let definitionOverride: AvatarStyleDefinition?
    public let cutOut: FaceCutOut
    private var preview: Drawing?
    @ViewState private var revision = 0
    @ViewState private var anchor = AvatarWindowAnchor()
    @ViewState private var gazeSmoother = LivingGazeSmoother()
    @ObservedObject private var styleStore = AvatarStyleStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot
    @Environment(\.avatarStyleOverride) private var styleOverrideEnv
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    public init(
        actorId: String,
        size: CGFloat = 20,
        speaking: Bool = false,
        speechLevel: Double? = nil,
        status: ActorAvatarStatus? = nil,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil,
        styleOverride: AvatarStylePreference? = nil,
        definitionOverride: AvatarStyleDefinition? = nil,
        cutOut: FaceCutOut? = nil
    ) {
        self.actorId = actorId
        self.size = size
        self.speaking = speaking || status == .speaking
        self.speechLevel = speechLevel
        self.status = status ?? (speaking ? .speaking : nil)
        var face = cutOut ?? FaceCutOut(longest: size)
        if let call = self.status, call == .needsYou || call == .speaking {
            if face.edge == 0 { face.edge = min(call == .needsYou ? 2.25 : 1.75, face.longest * 0.1) }
            face.colour = call.ringColor
        }
        self.cutOut = face
        self.lookOverride = lookOverride
        self.blinkOverride = blinkOverride
        self.mouthOverride = mouthOverride
        self.styleOverride = styleOverride
        self.definitionOverride = definitionOverride
    }

    /// Resolved avatar style: explicit override -> environment override -> live user preference.
    public var effectiveStyle: AvatarStylePreference {
        styleOverride ?? styleOverrideEnv ?? character?.style ?? styleStore.style ?? .illustratedCharacter
    }

    /// The character this AI has, unless whoever draws it asks for a style.
    private var character: AvatarCharacter? {
        styleOverride == nil && styleOverrideEnv == nil && definitionOverride == nil ? styleStore.character(for: actorId) : nil
    }

    /// One AI has one face, whatever name it is drawn by. Whoever asks for a style draws a picture by its name.
    private var drawnAs: String { character?.name ?? (styleOverride == nil && definitionOverride == nil ? styleStore.face(for: actorId) : actorId) }

    /// Resolved DATA-driven style definition from `AvatarStyleRegistry`.
    public var effectiveStyleDefinition: AvatarStyleDefinition {
        definitionOverride ?? styleStore.registry.definition(for: effectiveStyle)
    }

    @MainActor enum Drawing {
        case character(LivingCharacterTraits)
        case glob(GlobCharacterTraits, GlobEmotion)
        case shape(GeometricActorTraits)
        case bust(VrmActorTraits)

        var key: String {
            switch self {
            case .character(let t): "ink \(t.actorId)"
            case .glob(let t, _): "glob \(t.actorId) \(t.kind)"
            case .shape(let t): "shape \(t.actorId) \(t.shape.id)"
            case .bust(let t): "bust \(t.actorId) \(t.hairStyle) \(t.accessory)"
            }
        }

        func draw(_ context: inout GraphicsContext, _ size: CGSize, dark: Bool, at m: Moment) {
            switch self {
            case .character(let t):
                LivingActorAvatar.drawCharacter(in: &context, size: size, traits: t, isDark: dark,
                                                look: m.gaze, blink: m.blink, mouthOpen: m.mouth)
            case .glob(let t, let emotion):
                GlobsAvatarView.drawGlob(in: &context, size: size, traits: t, emotion: emotion,
                                         look: m.gaze, blink: m.blink, mouthOpen: m.mouth, time: m.time)
            case .shape(let t):
                GeometricAvatarView.drawShape(in: &context, size: size, traits: t, isDark: dark,
                                              look: m.gaze, blink: m.blink, mouthOpen: m.mouth)
            case .bust(let t):
                VrmAvatarView.drawVrmBust(in: &context, size: size, traits: t, look: m.gaze, blink: m.blink, mouthOpen: m.mouth)
            }
        }

        func outline(dark: Bool, edge: CGFloat) -> CutOutPicture? {
            CutOutPicture.pose("\(key) \(dark)", edge: edge) { context, size in
                draw(&context, size, dark: dark, at: Moment(gaze: .zero, blink: 0, mouth: 0, time: 0))
            }
        }
    }

    func showing(_ drawing: Drawing) -> Self {
        var copy = self
        copy.preview = drawing
        return copy
    }

    func drawing(_ kind: AvatarStyleKind, name: String) -> Drawing {
        if let preview { return preview }
        switch kind {
        case .illustratedCharacter: return .character(.forActor(name))
        case .globs:
            let emotion: GlobEmotion = status == .needsYou ? .surprised : speaking ? .happy : .neutral
            return .glob(.forActor(name), emotion)
        case .generated, .custom, .imagePack: return .shape(.forActor(name))
        case .vrm:
            let model = effectiveStyle.canonicalId
            return .bust(.forActor(name, registry: styleStore.registry, modelIdOverride: model == "vrm" ? nil : model))
        }
    }

    /// A bare glyph with a fine contrasting edge, even where it overlaps the character.
    private static let question: Path = {
        let font = NSFont.systemFont(ofSize: 100, weight: .heavy)
        var code = "?".utf16.first!, glyph = CGGlyph()
        guard CTFontGetGlyphsForCharacters(font, &code, &glyph, 1),
              let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return Path() }
        let box = path.boundingBoxOfPath
        return Path(path).applying(CGAffineTransform(scaleX: 1 / box.height, y: -1 / box.height).translatedBy(x: -box.midX, y: -box.midY))
    }()

    static func questionMark(longest: CGFloat, size: CGFloat) -> Path {
        let height = longest * 0.44
        return question.applying(CGAffineTransform(translationX: size / 2 + longest * 0.37, y: size / 2 - longest * 0.42)
            .scaledBy(x: height, y: height))
    }

    public var body: some View {
        let definition = effectiveStyleDefinition, name = drawnAs
        let portrait = definition.kind == .imagePack ? ImagePackAvatarRenderer.resolve(actorId: name, definition: definition) : nil
        let art = portrait == nil ? drawing(definition.kind, name: name) : nil
        let edge = cutOut.edge / max(1, cutOut.longest), dark = colorScheme == .dark
        let _ = revision
        func pose(_ width: CGFloat) -> CutOutPicture? {
            portrait.flatMap { ImagePackAvatarCache.shared.cutOut($0, edge: width) } ?? art?.outline(dark: dark, edge: width)
        }
        let resting = pose(edge)
        let lift = edge == 0 && resting?.needsEdge(dark: dark) == true
        // Keep a point of light along dark hair even on the smallest faces.
        let rim = max(1.0 / 32, (dark ? 1.15 : 1) / max(20, cutOut.longest))
        let picture = lift ? pose(rim) : resting
        let colour = lift ? (dark ? Color.white.opacity(0.74) : Color.black.opacity(0.40)) : cutOut.colour
        let traits = LivingCharacterTraits.forActor(name)
        let side = cutOut.longest * 1.16 + cutOut.edge * 2
        func frame(_ m: Moment, _ picture: CutOutPicture) -> some View {
            // Five cached widths share the mouth's clock. A measured zero means silence.
            var outline = picture
            if status == .speaking && !reduceMotion {
                let level = LivingSignalMath.clamp01(speechLevel ?? ((m.mouth - 0.14) / 0.42))
                let step = (level * 4).rounded()
                if step < 4 { outline = pose(edge * (0.32 + 0.17 * step)) ?? picture }
            }
            return avatarCanvas(m, outline, portrait, art, dark: dark, kind: definition.kind, colour: colour)
        }
        return Group {
            if let picture {
                if reduceMotion || staticShot {
                    frame(moment(traits, definition.kind, now: nil), picture)
                } else {
                    TimelineWhileSeen(framesPerSecond: speaking ? 30 : 15, look: {
                        moment(traits, definition.kind, now: $0.timeIntervalSinceReferenceDate)
                    }) { frame($0, picture) }
                }
            } else if let url = portrait?.imageURL {
                Color.clear.task(id: url) {
                    await ImagePackAvatarCache.shared.prepare(url)
                    revision += 1
                }
            }
        }
        .frame(width: side, height: side)
        .frame(width: size, height: size)
        .overlay {
            if status == .needsYou {
                let mark = Self.questionMark(longest: cutOut.longest, size: size)
                mark.stroke(dark ? Color.black : Color.white, lineWidth: max(2, cutOut.longest * 0.08))
                mark.fill(cutOut.colour)
            }
        }
        .background {
            if !staticShot {
                AvatarAnchorRepresentable(anchor: anchor).allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
    }

    /// What moves in a face. While that stays the same, nothing is drawn.
    struct Moment: Equatable {
        var gaze: CGPoint, blink: Double, mouth: Double
        /// Only a glob moves all over, all the time.
        var time: Double
    }

    /// `now` nil: it stands still.
    private func moment(_ traits: LivingCharacterTraits, _ kind: AvatarStyleKind, now: Double?) -> Moment {
        let gaze = resolvedGaze(traits: traits, now: now ?? 0, paused: now == nil)
        return Moment(
            gaze: CGPoint(x: (gaze.x * 100).rounded() / 100, y: (gaze.y * 100).rounded() / 100),  // eyes that have arrived rest
            blink: resolvedBlink(traits: traits, now: now ?? 0, paused: now == nil),
            mouth: resolvedMouth(traits: traits, now: now ?? 0, paused: now == nil),
            time: kind == .globs ? now ?? 0 : 0
        )
    }

    /// A picture is always drawn in the usual colours, wherever it stands. macOS 15 keeps a copy of it for each way it was drawn, and
    /// with copies for linear colours beside the usual ones it crashes (RB::TextureCache::use_entry) once graphics memory is short.
    static func colours(for kind: AvatarStyleKind) -> ColorRenderingMode { kind == .imagePack ? .nonLinear : .linear }

    private func avatarCanvas(_ m: Moment, _ picture: CutOutPicture, _ portrait: ResolvedImagePackAvatar?,
                              _ art: Drawing?, dark: Bool, kind: AvatarStyleKind, colour: Color) -> some View {
        let face = cutOut
        return Canvas(opaque: false, colorMode: Self.colours(for: kind), rendersAsynchronously: false) { context, size in
            #if DEBUG
            let began = CACurrentMediaTime()
            defer { probe?.faces += 1; probe?.faceSeconds += CACurrentMediaTime() - began }
            #endif
            if let portrait {
                let place = picture.draw(in: &context, size: size, longest: face.longest, colour: colour, look: m.gaze, mouthOpen: m.mouth)
                ImagePackAvatarRenderer.drawEyelids(of: portrait, in: &context, imageRect: place, blink: m.blink)
            } else if let art {
                if case .glob(let t, _) = art {
                    GlobsAvatarView.move(&context, size: size, longest: face.longest, traits: t, look: m.gaze, mouth: m.mouth, time: m.time)
                }
                _ = picture.draw(in: &context, size: size, longest: face.longest, colour: colour) { layer, grid in
                    art.draw(&layer, grid, dark: dark, at: m)
                }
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
            speechLevel: speechLevel ?? 0,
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
        mouthOpen: Double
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

        let accentColor = srgb(traits.backdrop.accentHex)
        let paperColor = srgb(isDark ? 0xF7F2E8 : 0xFFFDF8)
        let inkColor = srgb(0x1C1917)
        let blushColor = srgb(0xE58A8A, opacity: 0.52)
        let tongueColor = srgb(0xD96B6B)

        context.drawLayer { layer in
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

/// A character followed by the app and, when distinct, the model. Each keeps its own shape.
public struct ActorIdentityStack: View {
    static let bareLogo: CGFloat = 0.72, bareGap: CGFloat = 0.2

    public let actorId: String
    public let size: CGFloat
    public let status: ActorAvatarStatus
    public let speechLevel: Double?
    public let provider: String?
    public let harness: String?
    public let model: String?
    public let lookOverride: CGPoint?
    public let blinkOverride: Double?
    public let mouthOverride: Double?
    /// Without them it is only the face.
    public let showsLogos: Bool
    public let cutOut: FaceCutOut?

    public init(
        actorId: String,
        size: CGFloat = 22,
        status: ActorAvatarStatus = .idle,
        speechLevel: Double? = nil,
        provider: String? = nil,
        harness: String? = nil,
        model: String? = nil,
        lookOverride: CGPoint? = nil,
        blinkOverride: Double? = nil,
        mouthOverride: Double? = nil,
        showsLogos: Bool = true,
        cutOut: FaceCutOut? = nil
    ) {
        self.cutOut = cutOut
        self.showsLogos = showsLogos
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

    private struct Badge {
        let name: String
        var brand: ProviderBrand { ProviderBrand.resolve(name) ?? .custom }
    }

    private func resolveBadge(explicit: String?, allowActorIdInference: Bool) -> Badge? {
        func real(_ name: String) -> Badge? {
            name.isEmpty || AppIcons.shared.source(of: name) == .symbol ? nil : Badge(name: name)
        }
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, let badge = real(trimmed) { return badge }
        guard allowActorIdInference,
              let brand = ProviderBrand.infer(actorId: actorId, actorName: nil, explicitProvider: trimmed) else { return nil }
        return real(brand.rawValue)
    }

    private var resolvedBadges: [Badge] {
        guard showsLogos else { return [] }
        var badges: [Badge] = []
        let primaryHarness = resolveBadge(explicit: harness, allowActorIdInference: harness == nil && model == nil)
            ?? resolveBadge(explicit: provider, allowActorIdInference: true)
        if let primaryHarness {
            badges.append(primaryHarness)
        }
        if let modelBadge = resolveBadge(explicit: model, allowActorIdInference: false),
           !badges.contains(where: { $0.brand == modelBadge.brand }) {
            badges.append(modelBadge)
        }
        return badges
    }

    /// The brand of the first logo (`nil` when there is none).
    public var resolvedBrand: ProviderBrand? { resolvedBadges.first?.brand }

    /// Number of logos rendered beside the living avatar (`0`, `1`, or `2`).
    public var badgeCount: Int { resolvedBadges.count }

    /// True when at least one logo is rendered alongside the living avatar.
    public var hasProviderBadge: Bool {
        !resolvedBadges.isEmpty
    }

    /// How far a face that stands on its own reaches out of its room, on each side.
    var overhang: CGFloat { cutOut.map { ($0.longest - size) / 2 } ?? 0 }

    /// Leave the same room for the widest part of a cheer even when the face is still.
    private var beforeLogo: CGFloat { overhang * 2 }

    public var totalWidth: CGFloat {
        let count = badgeCount
        guard count > 0 else { return size }
        return size + beforeLogo + CGFloat(count) * size * (Self.bareLogo + Self.bareGap)
    }

    public var body: some View { withFace { $0 } }

    /// `onLeft`: it opens to the left, so the face stands at the right end and the logos before it.
    func withFace<Face: View>(onLeft: Bool = false, _ draw: (LivingActorAvatar) -> Face) -> some View {
        let badges = resolvedBadges
        let logos = ForEach(badges, id: \.name) { ProviderLogoView(provider: $0.name, size: size * Self.bareLogo) }
        return HStack(alignment: .center, spacing: size * Self.bareGap) {
            if onLeft { logos }
            draw(LivingActorAvatar(
                actorId: actorId,
                size: size,
                speaking: status == .speaking,
                speechLevel: speechLevel,
                status: status,
                lookOverride: lookOverride,
                blinkOverride: blinkOverride,
                mouthOverride: mouthOverride,
                cutOut: cutOut
            ))
            .padding(onLeft ? .leading : .trailing, badges.isEmpty ? 0 : beforeLogo)
            if !onLeft { logos }
        }
        .frame(height: size)
        .accessibilityHidden(true)
    }
}
