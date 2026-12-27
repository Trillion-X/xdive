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

    /// Somebody pulls at the arrow, and it gives like rubber: the side they hold comes along to `end`, the other side stays, and it gets
    /// thinner. All of it from the tip. An `end` that it reaches anyway changes nothing.
    public static func pulled(to end: CGVector, size: Double = 1) -> CGAffineTransform {
        let far = hypot(end.dx, end.dy), x = end.dx / max(far, 1), y = end.dy / max(far, 1)
        let along = corners.map { ($0.dx * x + $0.dy * y) * size }.sorted(), back = along[0], front = along[along.count - 1]
        guard far > front, far >= 1 else { return .identity }
        let long = (far - back) / (front - back) - 1, thin = 1 / (long + 1).squareRoot() - 1
        let middle = (middle.dy * x - middle.dx * y) * size
        return CGAffineTransform(a: 1 + long * x * x + thin * y * y, b: (long - thin) * x * y, c: (long - thin) * x * y, d: 1 + long * y * y + thin * x * x,
                                 tx: thin * middle * y - long * back * x, ty: -thin * middle * x - long * back * y)
    }

    /// Its tip, its tail and its other end, and its middle, from the tip.
    static let corners = [CGVector(dx: 0, dy: 0), CGVector(dx: 6.4, dy: 22.2), CGVector(dx: 20.2, dy: 12.6)]
    static let middle = CGVector(dx: 8.8, dy: 11.6)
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
/// and everything it does turns around that point.
public struct CursorPointer: View {
    public var colour: Color
    /// What it does now.
    public var plays: MotionCall?
    /// A new value for each real click on the screen: a ring goes out from the tip.
    public var clicks: Int
    private let ringID: Int
    /// How far it is turned around its tip, in degrees.
    public var turn = 0.0

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cursorSize) private var size
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(colour: Color, plays: MotionCall? = nil, clicks: Int = 0, ringID: Int = 0) {
        self.colour = colour
        self.plays = plays
        self.clicks = clicks
        self.ringID = ringID
    }

    public var body: some View {
        let rows = look.rows(CursorLook.self).sized(size)
        let pointer = rows.pointer
        let anchor = UnitPoint(x: PointerShape.tip.x / PointerShape.box.width, y: PointerShape.tip.y / PointerShape.box.height)
        let line = { (width: Double) in StrokeStyle(lineWidth: width * pointer.scale, lineCap: .round, lineJoin: .round) }

        ZStack {
            PointerShape().fill(colour)
            PointerShape().stroke(look.colour(pointer.outline, scheme: scheme), style: line(pointer.outlineWidth))
            PointerShine().stroke(look.colour(pointer.shine, scheme: scheme), style: line(pointer.shineWidth))
        }
        .frame(width: pointer.size.width, height: pointer.size.height)
        .shadow(color: look.colour(pointer.shadow.colour, scheme: scheme), radius: pointer.shadow.radius, y: pointer.shadow.y)
        .plays(plays, light: colour, around: anchor)
        .rotationEffect(.degrees(turn), anchor: anchor)
        .background(alignment: .topLeading) {
            if !reduceMotion {
                CursorRing(colour: colour, rows: rows.motion.ring, clicks: clicks).id(ringID).offset(x: pointer.tip.x, y: pointer.tip.y)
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
