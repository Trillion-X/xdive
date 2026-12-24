import SwiftUI

/// The prismatic light along the top of a panel: four blurred glows that fade down to nothing. Rows: `surface.prism`.
/// `width` is the panel's width. `boost` and `height` replace the rows when a call passes them.
public struct PrismaticLiquidGlassHorizon: View {
    public var width: CGFloat
    public var boost: Double?
    public var height: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(width: CGFloat, boost: Double? = nil, height: CGFloat? = nil) {
        self.width = width
        self.boost = boost
        self.height = height
    }

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).prism
        let scale = max(CGFloat(rows.minimumScale), width / CGFloat(rows.referenceWidth))
        let opacity = boost ?? rows.boost
        ZStack(alignment: .top) {
            HStack(spacing: CGFloat(rows.spacing) * scale) {
                ForEach(Array(rows.glows.enumerated()), id: \.offset) { _, glow in
                    Ellipse()
                        .fill(look.colour(glow.colour, scheme: scheme).opacity(opacity))
                        .frame(width: CGFloat(glow.width) * scale, height: CGFloat(glow.height))
                        .blur(radius: CGFloat(glow.blur))
                }
            }
            .offset(x: CGFloat(rows.offsetX), y: CGFloat(rows.offsetY))
        }
        .frame(width: width, height: height ?? CGFloat(rows.height), alignment: .top)
        .mask(
            LinearGradient(
                stops: rows.maskStops.map { .init(color: .black.opacity($0.value), location: $0.location) },
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .drawingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
