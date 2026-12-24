import SwiftUI

/// The glass face behind a control: a flat well, or a raised tactile face when elevated. `active` adds the row's
/// overlay over the raised face. Rows: `surface.glass`.
public struct GlassSurfaceBackground: View {
    public var elevated: Bool
    public var hovered: Bool
    public var active: Bool
    /// Nil uses the row's corner radius.
    public var cornerRadius: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(elevated: Bool = false, hovered: Bool = false, active: Bool = false, cornerRadius: CGFloat? = nil) {
        self.elevated = elevated
        self.hovered = hovered
        self.active = active
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).glass
        let radius = cornerRadius ?? CGFloat(rows.cornerRadius)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if elevated || active {
            let face = TactileButtonFace(primary: false, pressed: false, hovered: hovered && rows.raisedFaceFollowsHover, cornerRadius: radius)
            if active, let overlay = rows.activeOverlay {
                ZStack {
                    face
                    shape.fill(look.colour(overlay, scheme: scheme))
                }
            } else {
                face
            }
        } else {
            shape.fill(look.colour(hovered ? rows.hover : rows.well, scheme: scheme))
        }
    }
}

/// The glass face as a modifier: the same drawing as `GlassSurfaceBackground`, with the control's hit area clipped to it.
public struct GlassSurfaceModifier: ViewModifier {
    public var elevated: Bool
    public var hovered: Bool
    public var active: Bool
    public var cornerRadius: CGFloat?

    @Environment(\.macLook) private var look

    public func body(content: Content) -> some View {
        let radius = cornerRadius ?? CGFloat(look.rows(SurfaceLook.self).glass.cornerRadius)
        content
            .background(GlassSurfaceBackground(elevated: elevated, hovered: hovered, active: active, cornerRadius: radius))
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

public extension View {
    /// The glass face behind a control. The apps' call name: `glassControlFace(elevated:hovered:active:cornerRadius:)`.
    func glassControlFace(elevated: Bool = false, hovered: Bool = false, active: Bool = false, cornerRadius: CGFloat? = nil) -> some View {
        modifier(GlassSurfaceModifier(elevated: elevated, hovered: hovered, active: active, cornerRadius: cornerRadius))
    }
}
