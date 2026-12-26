import SwiftUI

/// Which hand-drawn face an id always has: the same selector and numbers as tools/show-an-ai-as-a-living-face, so a person or
/// an AI looks the same on the Mac and on the phone.
struct FaceTraits: Equatable {
    enum Topper: Int { case tuft, bob, beanie, ears, curls, cap }
    enum Eyewear: Int { case none, round, square }
    enum Cheeks: Int { case none, rosy, freckles }
    enum Brows: Int { case arched, straight, curious }

    let hash: UInt32
    let ground: Int
    let rx, ry, chin: CGFloat
    let topper: Topper
    let eyewear: Eyewear
    let cheeks: Cheeks
    let brows: Brows

    private static let heads: [(CGFloat, CGFloat, CGFloat)] = [(26, 26, 0), (24, 28, 2), (26, 25, -1.5), (25, 27, 3)]

    static func of(_ id: String) -> FaceTraits {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        // 32-bit FNV-1a over the UTF-8 bytes.
        let hash = (trimmed.isEmpty ? "nobody" : trimmed).utf8.reduce(UInt32(0x811C_9DC5)) { ($0 ^ UInt32($1)) &* 0x0100_0193 }
        func pick(_ count: UInt32, _ shift: UInt32) -> Int { Int((hash >> shift) % count) }
        let head = heads[pick(4, 3)]
        return FaceTraits(hash: hash, ground: pick(6, 19), rx: head.0, ry: head.1, chin: head.2, topper: Topper(rawValue: pick(6, 11))!,
                          eyewear: Eyewear(rawValue: pick(3, 13))!, cheeks: Cheeks(rawValue: pick(3, 7))!, brows: Brows(rawValue: pick(3, 25))!)
    }

    /// 0 while the eyes are open, 1 when they are shut.
    func blink(at now: Double) -> Double {
        let first = Double((hash >> 10) & 0xFF) / 255 * 2.4, every = 2.8 + Double((hash >> 2) & 0xFF) / 255 * 1.8
        let phase = (now - first).truncatingRemainder(dividingBy: every)
        return now < first || phase > 0.14 ? 0 : 1 - abs(phase / 0.07 - 1)
    }

    /// Where the eyes wander when nobody touches the screen.
    func idle(at now: Double) -> CGPoint {
        CGPoint(x: 0.22 * sin(now * 0.45 + Double(hash & 0xFF) * 0.05), y: 0.12 * cos(now * 0.35 + Double((hash >> 8) & 0xFF) * 0.05))
    }

    var resting: CGPoint { CGPoint(x: Double(Int((hash >> 4) & 7) - 3) / 14, y: Double(Int((hash >> 9) & 3) - 1) / 16) }

    /// How far the mouth is open while they speak this loud.
    func mouth(at now: Double, level: Double) -> Double {
        let phase = Double(hash & 0xFF) * 0.09
        let syllable = 0.5 + 0.26 * sin(now * 11.4 + phase) + 0.16 * sin(now * 17.8 + phase * 1.73 + 0.9) + 0.08 * cos(now * 6.3 - phase * 0.6)
        return min(1, max(0, 0.14 + syllable * 0.82 * max(0.52, level)))
    }
}

/// What a face does, in numbers on its own 100 by 100 grid (the rows of read-data/mac-look/face.json).
public struct FaceMood: Equatable, Sendable {
    var eyes = 1.0, lids = 0.0, browLift = 0.0, browTilt = 0.0, smile = 4.0, mouth = 0.0
    public static let calm = FaceMood()
    public static let asking = FaceMood(eyes: 1.15, browLift: -2.4, smile: 0.8, mouth: 0.16)
    public static let glad = FaceMood(browLift: -0.9, smile: 7)
    public static let asleep = FaceMood(lids: 1, browLift: 0.8, smile: 2.6)
    public static let sad = FaceMood(eyes: 0.9, browTilt: -1.8, smile: -3.4)
}

/// Where the finger is, in the display's own points. The faces look at it.
@MainActor
final class RoomGaze {
    var finger: CGPoint?
}

/// One living face, filling the size it is given. The name beside it is what a screen reader says.
struct RoomFace: View {
    let id: String
    var mood = FaceMood.calm
    /// How loud they are now, read while drawing. nil: they are quiet.
    var voice: (@MainActor (TimeInterval) -> Double)?
    var gaze: RoomGaze?
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var eyes = Eyes()

    private final class Eyes { var centre = CGPoint.zero, now = CGPoint.zero, last = 0.0 }

    var body: some View {
        let traits = FaceTraits.of(id)
        let dark = look.isDark
        let outline = CutOutPicture.pose("room \(id) \(dark)", edge: voice != nil || mood == .asking ? 0.06 : 0) { context, size in
            traits.draw(in: &context, size: size, isDark: dark, look: .zero, blink: 0, mouth: 0, mood: .calm)
        }
        let colour = voice != nil ? look.brandAccentColor : look.warningColor
        TimelineView(.animation(minimumInterval: voice == nil ? 1.0 / 20 : 1.0 / 30, paused: reduceMotion)) { time in
            let now = time.date.timeIntervalSinceReferenceDate
            let level = voice?(now) ?? 0
            let at = reduceMotion ? traits.resting : follow(traits, now)
            Canvas { context, size in
                let blink = max(mood.lids, reduceMotion ? 0 : traits.blink(at: now.truncatingRemainder(dividingBy: 3600)))
                let mouth = level > 0.02 ? traits.mouth(at: reduceMotion ? 0 : now, level: level) : mood.mouth
                _ = outline?.draw(in: &context, size: size, longest: min(size.width, size.height) * 0.88, colour: colour) { layer, grid in
                    traits.draw(in: &layer, size: grid, isDark: dark, look: at, blink: blink, mouth: mouth, mood: mood)
                }
            }
        }
        .background { GeometryReader { place in Color.clear.onAppear { eyes.centre = Self.middle(place) }.onChange(of: Self.middle(place)) { _, new in eyes.centre = new } } }
        .accessibilityHidden(true)
    }

    private static func middle(_ place: GeometryProxy) -> CGPoint { let frame = place.frame(in: .global); return CGPoint(x: frame.midX, y: frame.midY) }

    private func follow(_ traits: FaceTraits, _ now: Double) -> CGPoint {
        let to = gaze?.finger.map { CGPoint(x: tanh(($0.x - eyes.centre.x) / 160), y: tanh(($0.y - eyes.centre.y) / 160)) } ?? traits.idle(at: now)
        let part = eyes.last == 0 ? 1 : 1 - exp(-min(0.05, max(0.001, now - eyes.last)) / 0.068)
        eyes.last = now
        eyes.now = CGPoint(x: eyes.now.x + (to.x - eyes.now.x) * part, y: eyes.now.y + (to.y - eyes.now.y) * part)
        return eyes.now
    }
}

// MARK: - The drawing, on the 100 by 100 grid

private extension FaceTraits {
    /// A pen that knows where the grid lies in the canvas.
    struct Grid {
        let origin: CGPoint, scale: CGFloat
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        func round(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> Path {
            Path(ellipseIn: CGRect(origin: at(x - rx, y - ry), size: CGSize(width: rx * 2 * scale, height: ry * 2 * scale)))
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ corner: CGFloat) -> Path {
            Path(roundedRect: CGRect(origin: at(x, y), size: CGSize(width: width * scale, height: height * scale)), cornerRadius: corner * scale)
        }
        /// A line that starts at the first point and bends through pairs of (control, end).
        func bend(_ start: (CGFloat, CGFloat), _ parts: [((CGFloat, CGFloat)?, (CGFloat, CGFloat))], closed: Bool = true) -> Path {
            Path { path in
                path.move(to: at(start.0, start.1))
                for (control, end) in parts {
                    if let control { path.addQuadCurve(to: at(end.0, end.1), control: at(control.0, control.1)) } else { path.addLine(to: at(end.0, end.1)) }
                }
                if closed { path.closeSubpath() }
            }
        }
    }

    func draw(in context: inout GraphicsContext, size: CGSize, isDark: Bool, look: CGPoint, blink: Double, mouth: Double, mood: FaceMood) {
        let side = min(size.width, size.height)
        guard side > 1 else { return }
        let grid = Grid(origin: CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2), scale: side / 100)
        let thick = max(0.85, side * 0.044), thin = max(0.65, side * 0.032)
        let ground = FaceInk.grounds[ground], ink = GraphicsContext.Shading.color(FaceInk.ink), paper = GraphicsContext.Shading.color(isDark ? FaceInk.paperOnDark : FaceInk.paperOnLight)
        let accent = GraphicsContext.Shading.color(ground.accent.color), blush = GraphicsContext.Shading.color(FaceInk.blush), eye = GraphicsContext.Shading.color(FaceInk.eye)
        let cx: CGFloat = 50, cy: CGFloat = 56
        func line(_ width: CGFloat) -> StrokeStyle { StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round) }

        // Shoulders
        let shoulders = grid.bend((cx - 29, 99), [((cx - 23, 82), (cx, 82)), ((cx + 23, 82), (cx + 29, 99))])
        context.fill(shoulders, with: accent)
        context.stroke(shoulders, with: ink, style: line(thick))
        back(&context, grid, cx, cy, ink, blush)
        if topper != .bob, topper != .curls {
            for side: CGFloat in [-1, 1] {
                let ear = grid.round(cx + side * (rx - 1), cy + 2, 4.6, 4.6)
                context.fill(ear, with: paper)
                context.stroke(ear, with: ink, lineWidth: thick)
            }
        }

        // Head
        let head = Path { path in
            path.move(to: grid.at(cx - rx, cy - 2))
            path.addCurve(to: grid.at(cx + rx, cy - 2), control1: grid.at(cx - rx, cy - ry - 1), control2: grid.at(cx + rx, cy - ry - 1))
            path.addCurve(to: grid.at(cx, cy + ry + chin * 0.4), control1: grid.at(cx + rx, cy + ry - chin), control2: grid.at(cx + rx * 0.55, cy + ry + chin * 0.4))
            path.addCurve(to: grid.at(cx - rx, cy - 2), control1: grid.at(cx - rx * 0.55, cy + ry + chin * 0.4), control2: grid.at(cx - rx, cy + ry - chin))
            path.closeSubpath()
        }
        context.fill(head, with: paper)
        context.stroke(head, with: ink, style: line(thick))

        // Cheeks
        let eyeY = cy - 1.5, cheekY = eyeY + 8.5, eyes = [cx - 9.8, cx + 9.8]
        if cheeks == .rosy { for side: CGFloat in [-17.5, 17.5] { context.fill(grid.round(cx + side, cheekY, 4.4, 2.6), with: blush) } }
        if cheeks == .freckles {
            for side: CGFloat in [-1, 1] {
                for (x, y): (CGFloat, CGFloat) in [(19, -0.8), (16, 1.2), (13.5, -0.6)] { context.fill(grid.round(cx + side * x, cheekY + y, 1.1, 1.1), with: .color(FaceInk.ink.opacity(0.36))) }
            }
        }

        // Eyes
        let open = CGFloat(max(0.08, 1 - blink) * mood.eyes)
        for x in eyes {
            guard blink < 0.78 else {
                context.stroke(grid.bend((x - 4.2, eyeY + 0.5), [((x, eyeY + 3.8), (x + 4.2, eyeY + 0.5))], closed: false), with: ink, style: line(thick))
                continue
            }
            let white = grid.round(x, eyeY, 5.4, 5.6 * open)
            context.fill(white, with: eye)
            if eyewear == .none { context.stroke(white, with: .color(FaceInk.ink.opacity(0.32)), lineWidth: thin * 0.65) }
            let px = x + look.x * 3.1, py = eyeY + look.y * 2.3
            context.fill(grid.round(px, py, 2.75, max(0.75, 2.85 * open)), with: ink)
            if blink < 0.45 { context.fill(grid.round(px - 0.95, py - 0.95 * open, 1.05, 1.05), with: eye) }
        }

        // Brows
        let browY = eyeY - 9.4 + look.y * 1.1 + mood.browLift, arch: CGFloat = brows == .straight ? 0 : -2, lift: CGFloat = brows == .curious ? -1.5 : 0
        context.stroke(grid.bend((eyes[0] - 5, browY - mood.browTilt + lift), [((eyes[0], browY + arch + lift), (eyes[0] + 4.4, browY + mood.browTilt + lift))], closed: false), with: ink, style: line(thin * 0.92))
        context.stroke(grid.bend((eyes[1] - 4.4, browY + mood.browTilt), [((eyes[1], browY + arch), (eyes[1] + 5, browY - mood.browTilt))], closed: false), with: ink, style: line(thin * 0.92))

        // Glasses
        if eyewear != .none {
            let half: CGFloat = eyewear == .round ? 8.4 : 8.6
            for x in eyes { context.stroke(eyewear == .round ? grid.round(x, eyeY, 8.4, 8.4) : grid.box(x - 8.6, eyeY - 7.1, 17.2, 14.2, 3.4), with: ink, lineWidth: thin * 0.78) }
            context.stroke(grid.bend((eyes[0] + half, eyeY), [((cx, eyeY - (eyewear == .round ? 2 : 0)), (eyes[1] - half, eyeY))], closed: false), with: ink, style: line(thin * 0.78))
        }

        // Mouth
        let mouthY = cy + 12.2
        if mouth > 0.05 {
            context.fill(grid.round(cx, mouthY, 4.2 + 2.6 * mouth, 1.8 + 5.6 * mouth), with: ink)
            if mouth > 0.45 { context.fill(grid.round(cx, mouthY + 2.4 * mouth, 2.6 + mouth, 1.2 + 1.4 * mouth), with: .color(FaceInk.tongue)) }
        } else {
            context.stroke(grid.bend((cx - 6.4, mouthY), [((cx, mouthY + mood.smile), (cx + 6.4, mouthY))], closed: false), with: ink, style: line(thick * 0.95))
        }
        front(&context, grid, cx, cy, ink, accent, line(thick))
    }

    /// What of the hair is behind the head.
    private func back(_ context: inout GraphicsContext, _ grid: Grid, _ cx: CGFloat, _ cy: CGFloat, _ ink: GraphicsContext.Shading, _ blush: GraphicsContext.Shading) {
        switch topper {
        case .bob:
            context.fill(grid.bend((cx - rx - 4, cy + 14), [
                ((cx - rx - 6, cy - ry - 6), (cx, cy - ry - 9)), ((cx + rx + 6, cy - ry - 6), (cx + rx + 4, cy + 14)), (nil, (cx + rx - 2, cy + 15)),
                ((cx + rx - 1, cy - 6), (cx, cy - ry + 4)), ((cx - rx + 1, cy - 6), (cx - rx + 2, cy + 15)),
            ]), with: ink)
        case .curls:
            for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(1 - rx, -8, 10), (rx - 1, -8, 10), (6 - rx, 2 - ry, 11), (rx - 6, 2 - ry, 11), (0, -ry - 3, 12)] { context.fill(grid.round(cx + x, cy + y, r, r), with: ink) }
        case .ears:
            for side: CGFloat in [-1, 1] {
                context.fill(grid.bend((cx + side * 21, cy - ry + 11), [(nil, (cx + side * 26, cy - ry - 11)), ((cx + side * 17, cy - ry - 11), (cx + side * 9, cy - ry + 3))]), with: ink)
                context.fill(grid.bend((cx + side * 19, cy - ry + 7), [(nil, (cx + side * 22, cy - ry - 5)), (nil, (cx + side * 12, cy - ry + 3))]), with: blush)
            }
        case .tuft, .beanie, .cap: break
        }
    }

    /// What of the hair, or the hat, is in front of it.
    private func front(_ context: inout GraphicsContext, _ grid: Grid, _ cx: CGFloat, _ cy: CGFloat, _ ink: GraphicsContext.Shading, _ accent: GraphicsContext.Shading, _ line: StrokeStyle) {
        let top = cy - ry
        func lined(_ path: Path) { context.fill(path, with: accent); context.stroke(path, with: ink, style: line) }
        switch topper {
        case .tuft:
            context.fill(grid.bend((cx - 15, top + 5), [((cx - 6, top - 12), (cx + 4, top - 3)), ((cx + 10, top - 13), (cx + 16, top + 2)), ((cx + 4, top + 8), (cx - 15, top + 5))]), with: ink)
        case .bob:
            context.fill(grid.bend((cx - rx + 1, cy - 8), [((cx - 6, top + 6), (cx + rx - 1, cy - 12)), ((cx + rx - 3, top - 5), (cx, top - 7)), ((cx - rx + 3, top - 5), (cx - rx + 1, cy - 8))]), with: ink)
        case .beanie:
            lined(grid.round(cx, top - 10, 5, 5))
            lined(grid.bend((cx - rx - 1, top + 9), [((cx - rx + 2, top - 11), (cx, top - 10)), ((cx + rx - 2, top - 11), (cx + rx + 1, top + 9))]))
            lined(grid.box(cx - rx - 2, top + 5, (rx + 2) * 2, 8, 4))
        case .cap:
            lined(grid.bend((cx - rx, top + 8), [((cx - rx + 3, top - 11), (cx, top - 10)), ((cx + rx - 3, top - 11), (cx + rx, top + 8))]))
            context.fill(grid.bend((cx - rx - 2, top + 8), [((cx + 6, top + 5), (cx + rx + 11, top + 9.5)), ((cx + 8, top + 13), (cx - rx - 1, top + 10))]), with: ink)
        case .curls:
            for (x, y, r): (CGFloat, CGFloat, CGFloat) in [(-10, 2, 7.5), (2, 0, 8), (13, 3, 7)] { context.fill(grid.round(cx + x, top + y, r, r), with: ink) }
        case .ears:
            context.fill(grid.bend((cx - 7, top + 4), [((cx, top - 5), (cx + 8, top + 4)), ((cx, top + 6), (cx - 7, top + 4))]), with: ink)
        }
    }
}
