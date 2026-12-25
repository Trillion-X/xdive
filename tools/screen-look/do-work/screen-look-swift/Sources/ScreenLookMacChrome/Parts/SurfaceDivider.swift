import SwiftUI

/// A rule one hairline thick, drawn across the width it is given. Padding belongs to the caller. Rows: `surface.hairline`.
public struct HairlineDivider: View {
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init() {}

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).hairline
        Rectangle()
            .fill(look.colour(rows.colour, scheme: scheme))
            .frame(height: CGFloat(rows.thickness))
            .accessibilityHidden(true)
    }
}
