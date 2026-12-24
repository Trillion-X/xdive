import SwiftUI

/// The arrow of somebody else's pointer: a rounded point, a cut tail. Drawn in a box of 28 by 30; its tip is `tip`.
public struct PointerShape: Shape {
    public static let box = CGSize(width: 28, height: 30)
    public static let tip = CGPoint(x: 4, y: 3.4)

    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 4.8, y: 3.2))
        path.addCurve(to: CGPoint(x: 3.65, y: 4.06), control1: CGPoint(x: 4.2, y: 2.85), control2: CGPoint(x: 3.45, y: 3.38))
        path.addLine(to: CGPoint(x: 9.45, y: 25.05))
        path.addCurve(to: CGPoint(x: 11.24, y: 25.36), control1: CGPoint(x: 9.68, y: 25.85), control2: CGPoint(x: 10.76, y: 26.05))
        path.addLine(to: CGPoint(x: 15.18, y: 19.32))
        path.addCurve(to: CGPoint(x: 16.31, y: 18.52), control1: CGPoint(x: 15.44, y: 18.92), control2: CGPoint(x: 15.84, y: 18.64))
        path.addLine(to: CGPoint(x: 23.58, y: 16.78))
        path.addCurve(to: CGPoint(x: 23.88, y: 15.08), control1: CGPoint(x: 24.38, y: 16.59), control2: CGPoint(x: 24.58, y: 15.52))
        path.closeSubpath()
        return path.applying(Self.fitting(rect))
    }

    static func fitting(_ rect: CGRect) -> CGAffineTransform {
        CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: rect.width / box.width, y: rect.height / box.height)
    }
}

/// The light along the arrow's upper edge.
struct PointerShine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 6.4, y: 5.9))
            path.addLine(to: CGPoint(x: 19.6, y: 14.35))
        }
        .applying(PointerShape.fitting(rect))
    }
}

/// Somebody else's pointer, in their colour. Its frame is `CursorPointerRows.size`; it points at `tip` in that frame,
/// and everything it does turns around that point. Give `steps` a new value for each thing they really do: one small press.
public struct CursorPointer: View {
    public var colour: Color
    public var steps: Int
    /// A new value for each real click on the screen: a ring goes out from the tip.
    public var clicks: Int
    /// A new value makes it nod: done.
    public var nods: Int

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(colour: Color, steps: Int = 0, clicks: Int = 0, nods: Int = 0) {
        self.colour = colour
        self.steps = steps
        self.clicks = clicks
        self.nods = nods
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self)
        let pointer = rows.pointer
        let motion = rows.motion
        let anchor = UnitPoint(x: PointerShape.tip.x / PointerShape.box.width, y: PointerShape.tip.y / PointerShape.box.height)
        let line = { (width: Double) in StrokeStyle(lineWidth: width * pointer.scale, lineCap: .round, lineJoin: .round) }
        let still = reduceMotion

        ZStack {
            PointerShape().fill(colour)
            PointerShape().stroke(look.colour(pointer.outline, scheme: scheme), style: line(pointer.outlineWidth))
            PointerShine().stroke(look.colour(pointer.shine, scheme: scheme), style: line(pointer.shineWidth))
        }
        .frame(width: pointer.size.width, height: pointer.size.height)
        .shadow(color: look.colour(pointer.shadow.colour, scheme: scheme), radius: pointer.shadow.radius, y: pointer.shadow.y)
        .phaseAnimator([1, still ? 1 : motion.pressScale], trigger: steps) { view, scale in
            view.scaleEffect(scale, anchor: anchor)
        } animation: { scale in
            (scale == 1 ? motion.release : motion.press).animation(reduceMotion: still)
        }
        .phaseAnimator([0, still ? 0 : motion.nodDegrees], trigger: nods) { view, degrees in
            view.rotationEffect(.degrees(degrees), anchor: anchor)
        } animation: { _ in motion.nod.animation(reduceMotion: still) }
        .background(alignment: .topLeading) {
            if !still {
                CursorRing(colour: colour, rows: motion.ring, clicks: clicks).offset(x: pointer.tip.x, y: pointer.tip.y)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The ring a real click leaves. It draws around its own top left corner.
private struct CursorRing: View {
    let colour: Color
    let rows: CursorRingRows
    let clicks: Int

    var body: some View {
        Color.clear.frame(width: 0, height: 0).overlay {
            Circle()
                .stroke(colour, lineWidth: rows.width)
                .frame(width: rows.to * 2, height: rows.to * 2)
                .keyframeAnimator(initialValue: 1.0, trigger: clicks) { ring, gone in
                    ring.scaleEffect((rows.from + (rows.to - rows.from) * gone) / rows.to).opacity(1 - gone)
                } keyframes: { _ in
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: rows.seconds)
                }
        }
    }
}
