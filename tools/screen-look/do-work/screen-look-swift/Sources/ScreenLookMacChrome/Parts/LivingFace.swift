// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/LivingFace.swift
//
// PURPOSE
//   The hand-drawn character every person and every AI has: the same id always gives the same face, in every app and in
//   the pictures of tools/show-an-ai-as-a-living-face (same selector, same numbers). It blinks, its eyes follow the
//   pointer (on a phone the finger, `LivingFacePointer`), its mouth moves while it speaks, and its mood says what it does
//   (asleep, asking, glad ...).
//
// NON-NEGOTIABLE INVARIANTS
//   1. The face comes from the id alone (32-bit FNV-1a over its UTF-8 bytes). No name, person or company is in this file.
//   2. It moves only while `lively` is on, at most 15 pictures a second (30 while speaking), and never with Reduce Motion, in
//      a still picture (`livingFaceStill`) or in a window nobody can see. While nothing in it changes it is not drawn again.
//   3. A mood is rows of numbers (read-data/mac-look/face.json); this file knows none by name but the calm one.

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI

private struct LivingFaceStillKey: EnvironmentKey { static let defaultValue = false }

public extension EnvironmentValues {
    /// True while a still picture is drawn (a proof, a test). Always false in the live app.
    var livingFaceStill: Bool {
        get { self[LivingFaceStillKey.self] }
        set { self[LivingFaceStillKey.self] = newValue }
    }
}

/// How a face looks while it does something: numbers on the character's own grid.
public struct LivingFaceMood: Codable, Sendable, Equatable {
    /// How open the eyes are (1 is normal, more is surprised).
    public var eyes: Double
    /// 1: the eyes are closed (asleep). 0: they are open and may blink.
    public var lids: Double
    /// Above zero lowers the brows, below zero lifts them.
    public var browLift: Double
    /// Below zero: the inner ends go up (sad).
    public var browTilt: Double
    /// How far the mouth curves: above zero smiles, below zero is sad.
    public var smile: Double
    /// How open the mouth is, 0 to 1.
    public var mouth: Double

    public init(eyes: Double = 1, lids: Double = 0, browLift: Double = 0, browTilt: Double = 0, smile: Double = 4, mouth: Double = 0) {
        self.eyes = eyes; self.lids = lids; self.browLift = browLift; self.browTilt = browTilt; self.smile = smile; self.mouth = mouth
    }

    public static let calm = LivingFaceMood()
}

/// Deterministic Notion-style hand-drawn character traits matching the exact FNV-1a selector
/// and DATA tables in `Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/read-data/agent-shapes.json`.
/// Works identically for any actor (humans, AIs, scripts, raccoons).
public struct LivingFaceTraits: Sendable, Equatable {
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
    public static func forActor(_ id: String) -> LivingFaceTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? "nobody" : trimmed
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

        return LivingFaceTraits(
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
        return LivingFaceMotion.clampedGaze(x: sx, y: sy)
    }
}

/// Pure deterministic motion math for living character avatars (shared by live SwiftUI canvas and unit tests).
public enum LivingFaceMotion {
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

    /// Where eyes look when nothing leads them: somewhere else every few seconds and still in between, often straight ahead.
    /// Each face keeps its own time.
    public static func idleGaze(at now: Double, seed: UInt32) -> CGPoint {
        guard now.isFinite else { return .zero }
        let turn = ((now + Double(seed & 0xFF) * 0.11) / (2.2 + Double((seed >> 8) & 0x3) * 0.6)).rounded(.down)
        var mix = seed ^ (UInt32(truncatingIfNeeded: Int64(turn)) &* 2_654_435_761)
        mix = (mix ^ (mix >> 15)) &* 2_246_822_519
        mix ^= mix >> 13
        guard mix % 5 > 1 else { return .zero }
        return CGPoint(x: Double(mix & 0xFFFF) / 65_535 * 1.1 - 0.55, y: Double(mix >> 16) / 65_535 * 0.6 - 0.3)
    }

    /// Exact blink weight in `[0, 1]` matching `do-work/blink.mjs`:
    /// 0 = eyes open, 1 = eyes fully closed, repeating every `intervalSec` for `durationSec`.
    public static func blinkWeight(at t: Double, schedule: LivingFaceTraits.BlinkSchedule) -> Double {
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
public final class LivingFaceGaze {
    private var initialized = false
    private var lastTime: Double = 0
    private var current: CGPoint = .zero

    public init() {}

    public func sample(target: CGPoint, now: Double, reduceMotion: Bool) -> CGPoint {
        let clamped = LivingFaceMotion.clampedGaze(x: Double(target.x), y: Double(target.y))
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

#if os(macOS)
/// Reads where a face is on the screen, so its eyes can follow the pointer.
private final class LivingFaceAnchor {
    weak var view: NSView?

    /// How far the pointer is from the middle of the face, down and to the right.
    @MainActor
    func pointer() -> CGPoint? {
        guard let view, let window = view.window else { return nil }
        let onScreen = window.convertToScreen(view.convert(view.bounds, to: nil))
        let mouse = NSEvent.mouseLocation // the screen's y grows upward, the canvas's downward
        return CGPoint(x: mouse.x - onScreen.midX, y: onScreen.midY - mouse.y)
    }
}

private struct LivingFaceAnchorView: NSViewRepresentable {
    let anchor: LivingFaceAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}
#else
/// Where the finger is in the window, as the app that reads it says. Nil: nobody touches, and eyes look around by themselves.
@MainActor
public enum LivingFacePointer {
    public static var finger: CGPoint?
}

private final class LivingFaceAnchor {
    weak var view: UIView?

    @MainActor
    func pointer() -> CGPoint? {
        guard let view, view.window != nil, let finger = LivingFacePointer.finger else { return nil }
        let middle = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        return CGPoint(x: finger.x - middle.x, y: finger.y - middle.y)
    }
}

private struct LivingFaceAnchorView: UIViewRepresentable {
    let anchor: LivingFaceAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}
#endif

/// One living face, filling the size it is given (a circle). Decoration: the name beside it is what a screen reader says.
public struct LivingFace: View {
    public let id: String
    public var mood: LivingFaceMood
    /// Its eyes follow the pointer and blink. Off: it stands still, and nothing runs for it.
    public var lively: Bool
    public var speaking: Bool
    /// How loud it speaks now, 0 to 1.
    public var speechLevel: Double
    /// A ring around the face takes the place of its own thin border.
    public var hasRing: Bool

    @State private var anchor = LivingFaceAnchor()
    @State private var gaze = LivingFaceGaze()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingFaceStill) private var still

    public init(id: String, mood: LivingFaceMood = .calm, lively: Bool = false, speaking: Bool = false, speechLevel: Double = 0, hasRing: Bool = false) {
        self.id = id
        self.mood = mood
        self.lively = lively
        self.speaking = speaking
        self.speechLevel = speechLevel
        self.hasRing = hasRing
    }

    public var body: some View {
        let traits = LivingFaceTraits.forActor(id)
        Group {
            if (lively || speaking) && !reduceMotion && !still {
                TimelineWhileSeen(framesPerSecond: speaking ? 30 : 15, look: { moment(traits, now: $0.timeIntervalSinceReferenceDate) }) {
                    canvas(traits, $0)
                }
                .background { LivingFaceAnchorView(anchor: anchor).allowsHitTesting(false) }
            } else {
                canvas(traits, moment(traits, now: nil))
            }
        }
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private struct Moment: Equatable {
        var look: CGPoint
        var blink: Double
        var mouth: Double
    }

    /// `now` nil: it stands still, with the small resting look of its own.
    private func moment(_ traits: LivingFaceTraits, now: Double?) -> Moment {
        let look = now.map { looksAt(traits, now: $0) } ?? (reduceMotion ? .zero : traits.staticPreviewGaze)
        let blink = max(mood.lids, now.map { LivingFaceMotion.blinkWeight(at: abs($0.truncatingRemainder(dividingBy: 3600)), schedule: traits.blink) } ?? 0)
        let mouth = speaking
            ? LivingFaceMotion.mouthAperture(speaking: true, speechLevel: speechLevel, time: now ?? 0, seed: traits.hash, reduceMotion: now == nil)
            : mood.mouth
        return Moment(look: look, blink: blink, mouth: mouth)
    }

    private func canvas(_ traits: LivingFaceTraits, _ moment: Moment) -> some View {
        Canvas(opaque: false, colorMode: .linear, rendersAsynchronously: false) { context, size in
            Self.drawCharacter(in: &context, size: size, traits: traits, isDark: scheme == .dark, look: moment.look, blink: moment.blink,
                               mouthOpen: moment.mouth, speaking: speaking, mood: mood, suppressInternalBorder: hasRing)
        }
    }

    private func looksAt(_ traits: LivingFaceTraits, now: Double) -> CGPoint {
        let target: CGPoint
        if let away = anchor.pointer() {
            target = LivingFaceMotion.gazeFromScreenDelta(dx: Double(away.x), dy: Double(away.y))
        } else {
            target = LivingFaceMotion.idleGaze(at: now, seed: traits.hash)
        }
        // To a hundredth: eyes that have arrived rest
        let gaze = gaze.sample(target: target, now: now, reduceMotion: reduceMotion)
        return CGPoint(x: (gaze.x * 100).rounded() / 100, y: (gaze.y * 100).rounded() / 100)
    }

    // MARK: - Drawing, on the 100 by 100 grid of show-an-ai-as-a-living-face

    private static func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(.sRGB,
              red: Double((hex >> 16) & 0xFF) / 255.0,
              green: Double((hex >> 8) & 0xFF) / 255.0,
              blue: Double(hex & 0xFF) / 255.0,
              opacity: opacity)
    }

    /// Draws the character into any canvas: the portrait on its round ground, and its own thin border unless a ring takes its place.
    public static func drawCharacter(
        in context: inout GraphicsContext,
        size: CGSize,
        traits: LivingFaceTraits,
        isDark: Bool,
        look: CGPoint,
        blink: Double,
        mouthOpen: Double,
        speaking: Bool,
        mood: LivingFaceMood = .calm,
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
            let eyeScaleY = CGFloat(max(0.08, 1.0 - blink) * mood.eyes)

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
            let browBaseY = eyeY - 9.4 + look.y * 1.1 + CGFloat(mood.browLift)
            let browTilt = CGFloat(mood.browTilt)
            let leftCuriousLift: CGFloat = traits.brows == .curious ? -1.5 : 0
            let browArch: CGFloat = traits.brows == .straight ? 0 : -2.0

            var leftBrow = Path()
            leftBrow.move(to: pt(leftEyeX - 5.0, browBaseY - browTilt + leftCuriousLift))
            leftBrow.addQuadCurve(
                to: pt(leftEyeX + 4.4, browBaseY + browTilt + leftCuriousLift),
                control: pt(leftEyeX, browBaseY + browArch + leftCuriousLift)
            )
            layer.stroke(leftBrow, with: .color(inkColor), style: StrokeStyle(lineWidth: fineWidth * 0.92, lineCap: .round))

            var rightBrow = Path()
            rightBrow.move(to: pt(rightEyeX - 4.4, browBaseY + browTilt))
            rightBrow.addQuadCurve(
                to: pt(rightEyeX + 5.0, browBaseY - browTilt),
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
                smile.addQuadCurve(to: pt(cx + 6.4, mouthY), control: pt(cx, mouthY + CGFloat(mood.smile)))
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
        topper: LivingFaceTraits.Topper,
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
        topper: LivingFaceTraits.Topper,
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
