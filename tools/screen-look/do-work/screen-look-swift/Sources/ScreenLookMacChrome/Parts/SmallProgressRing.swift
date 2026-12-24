import SwiftUI

/// A small ring that drains as `progress` goes from 1 to 0. `label` (for example the seconds left) sits in its middle.
public struct ProgressRing: View {
    public var progress: Double
    public var tint: Color
    public var label: String?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(progress: Double, tint: Color, label: String? = nil) {
        self.progress = progress
        self.tint = tint
        self.label = label
    }

    public var body: some View {
        let rows = look.rows(SmallLook.self).progressRing
        let diameter = CGFloat(rows.diameter)
        let line = CGFloat(rows.lineWidth)
        let track = look.colour(rows.track, scheme: scheme)
        let amount = min(1, max(0, progress))
        ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 - CGFloat(rows.inset)
                let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: circle).strokedPath(StrokeStyle(lineWidth: line, lineCap: .round)), with: .color(track))
                if amount > 0.001 {
                    var arc = Path()
                    arc.addArc(
                        center: center,
                        radius: radius,
                        startAngle: .degrees(-90),
                        endAngle: .degrees(-90 + 360 * amount),
                        clockwise: false
                    )
                    context.fill(arc.strokedPath(StrokeStyle(lineWidth: line, lineCap: .round)), with: .color(tint))
                }
            }
            .frame(width: diameter, height: diameter)

            if let label {
                Text(label)
                    .font(.system(size: CGFloat(rows.labelFontSize), weight: .named(rows.labelFontWeight)).monospacedDigit())
                    .foregroundStyle(look.colour(rows.label, scheme: scheme))
            }
        }
        .frame(width: diameter, height: diameter)
    }
}
