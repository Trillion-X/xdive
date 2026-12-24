import SwiftUI

/// The colours of one tone (primary or secondary) of the tactile button face. Part of `ButtonFaceLook`.
public struct ButtonToneLook: Codable, Sendable, Equatable {
    public var fill: Stated<LookColour>
    public var sheenTop: Stated<LookColour>
    public var sheenBottom: Stated<LookColour>
    public var highlight: Stated<LookColour>
    public var edge: Stated<LookColour>
    public var contact: Stated<LookColour>
    public var drop: Stated<LookColour>

    public init(
        fill: Stated<LookColour>, sheenTop: Stated<LookColour>, sheenBottom: Stated<LookColour>,
        highlight: Stated<LookColour>, edge: Stated<LookColour>, contact: Stated<LookColour>, drop: Stated<LookColour>
    ) {
        self.fill = fill
        self.sheenTop = sheenTop
        self.sheenBottom = sheenBottom
        self.highlight = highlight
        self.edge = edge
        self.contact = contact
        self.drop = drop
    }
}

/// The whole button face look. Family `button`: `read-data/mac-look/button.json`.
public struct ButtonFaceLook: LookRows {
    public static var key: String { "button" }

    /// Corner radius when the call passes none.
    public var cornerRadius: Double
    public var primary: ButtonToneLook
    public var secondary: ButtonToneLook
    public var contactShadow: ShadowLook
    public var dropShadow: Stated<ShadowLook>
    /// Motion of the hover change. Nil means the face does not animate on hover.
    public var hoverMotion: AnimationLook?

    public init(
        cornerRadius: Double, primary: ButtonToneLook, secondary: ButtonToneLook,
        contactShadow: ShadowLook, dropShadow: Stated<ShadowLook>, hoverMotion: AnimationLook?
    ) {
        self.cornerRadius = cornerRadius
        self.primary = primary
        self.secondary = secondary
        self.contactShadow = contactShadow
        self.dropShadow = dropShadow
        self.hoverMotion = hoverMotion
    }
}

/// The five-layer tactile keycap face: fill, sheen, inset highlight, outer edge, contact and drop shadow.
public struct TactileButtonFace: View {
    public var primary: Bool
    public var pressed: Bool
    public var hovered: Bool
    /// Nil uses the look's corner radius.
    public var cornerRadius: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(primary: Bool = false, pressed: Bool = false, hovered: Bool = false, cornerRadius: CGFloat? = nil) {
        self.primary = primary
        self.pressed = pressed
        self.hovered = hovered
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let rows = look.rows(ButtonFaceLook.self)
        let tone = primary ? rows.primary : rows.secondary
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? CGFloat(rows.cornerRadius), style: .continuous)
        let drop = rows.dropShadow.value(hovered: hovered, pressed: pressed)

        ZStack {
            shape.fill(paint(tone.fill))
                .shadow(color: paint(tone.contact), radius: CGFloat(rows.contactShadow.radius), y: CGFloat(rows.contactShadow.y))
                .shadow(color: paint(tone.drop), radius: CGFloat(drop.radius), y: CGFloat(drop.y))
            shape.fill(LinearGradient(colors: [paint(tone.sheenTop), paint(tone.sheenBottom)], startPoint: .top, endPoint: .bottom))
            shape.inset(by: 0.5).stroke(paint(tone.highlight), lineWidth: 1)
                .offset(y: 1)
                .mask(shape)
            shape.strokeBorder(paint(tone.edge), lineWidth: 1)
        }
        .animation(
            rows.hoverMotion?.animation(
                reduceMotion: reduceMotion,
                reducedSeconds: look.rows(MotionRows.self).reducedSeconds
            ),
            value: hovered
        )
    }

    private func paint(_ value: Stated<LookColour>) -> Color {
        look.colour(value.value(hovered: hovered, pressed: pressed), scheme: scheme)
    }
}
