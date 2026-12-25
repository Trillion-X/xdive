import SwiftUI

/// One of the three shadows under the thumb. The thumb has three, in order. `on` and `off` are the colour when the switch is on or off.
public struct ThumbShadowLook: Codable, Sendable, Equatable {
    public var radius: Double
    public var y: Double
    public var on: LookColour
    public var off: LookColour

    public init(radius: Double, y: Double, on: LookColour, off: LookColour) {
        self.radius = radius
        self.y = y
        self.on = on
        self.off = off
    }
}

/// A soft line drawn just inside the track when it is on. Row path: `switchTrack.onInnerShadow` (null for none).
public struct InnerShadowLook: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var lineWidth: Double
    public var blur: Double
    public var offsetY: Double

    public init(colour: LookColour, lineWidth: Double, blur: Double, offsetY: Double) {
        self.colour = colour
        self.lineWidth = lineWidth
        self.blur = blur
        self.offsetY = offsetY
    }
}

/// The concentric rounded-square switch track and its thumb. Family `switch`: `read-data/mac-look/switch.json`.
public struct SwitchLook: LookRows {
    public static var key: String { "switch" }

    public var trackWidth: Double
    public var trackHeight: Double
    public var trackCornerRadius: Double
    public var trackInset: Double
    public var thumbWidth: Double
    public var thumbHeight: Double
    public var thumbCornerRadius: Double
    public var gradientScale: Double
    public var offBorderWidth: Double
    public var onStrokeWidth: Double
    /// The track's colour at the 35% stop of its gradient.
    public var accent: LookColour
    /// The track's colour at the 65% stop of its gradient.
    public var muted: LookColour
    public var onStroke: LookColour
    public var offBorder: LookColour
    public var thumbFill: LookColour
    public var thumbShadows: [ThumbShadowLook]
    /// Opacity while the control is disabled.
    public var onInnerShadow: InnerShadowLook?
    public var disabledOpacity: Double
    public var onMotion: AnimationLook
    public var offMotion: AnimationLook

    public init(
        trackWidth: Double, trackHeight: Double, trackCornerRadius: Double, trackInset: Double,
        thumbWidth: Double, thumbHeight: Double, thumbCornerRadius: Double, gradientScale: Double,
        offBorderWidth: Double, onStrokeWidth: Double, accent: LookColour, muted: LookColour,
        onStroke: LookColour, offBorder: LookColour, thumbFill: LookColour, thumbShadows: [ThumbShadowLook],
        onInnerShadow: InnerShadowLook?, disabledOpacity: Double, onMotion: AnimationLook, offMotion: AnimationLook
    ) {
        self.onInnerShadow = onInnerShadow
        self.trackWidth = trackWidth
        self.trackHeight = trackHeight
        self.trackCornerRadius = trackCornerRadius
        self.trackInset = trackInset
        self.thumbWidth = thumbWidth
        self.thumbHeight = thumbHeight
        self.thumbCornerRadius = thumbCornerRadius
        self.gradientScale = gradientScale
        self.offBorderWidth = offBorderWidth
        self.onStrokeWidth = onStrokeWidth
        self.accent = accent
        self.muted = muted
        self.onStroke = onStroke
        self.offBorder = offBorder
        self.thumbFill = thumbFill
        self.thumbShadows = thumbShadows
        self.disabledOpacity = disabledOpacity
        self.onMotion = onMotion
        self.offMotion = offMotion
    }
}

/// The on/off switch track. Use as the visual of a Button bound to a Bool.
public struct CanopySwitchTrack: View {
    public var isOn: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isOn: Bool) {
        self.isOn = isOn
    }

    public var body: some View {
        let rows = look.rows(SwitchLook.self)
        let trackWidth = CGFloat(rows.trackWidth)
        let trackHeight = CGFloat(rows.trackHeight)
        let thumbWidth = CGFloat(rows.thumbWidth)
        let inset = CGFloat(rows.trackInset)
        let travel = trackWidth - thumbWidth - inset * 2
        let trackShape = RoundedRectangle(cornerRadius: CGFloat(rows.trackCornerRadius), style: .continuous)
        let thumbShape = RoundedRectangle(cornerRadius: CGFloat(rows.thumbCornerRadius), style: .continuous)
        let motion: Animation? = reduceMotion ? nil : (isOn ? rows.onMotion : rows.offMotion).animation()

        var thumb = AnyView(thumbShape.fill(look.colour(rows.thumbFill, scheme: scheme))
            .frame(width: thumbWidth, height: CGFloat(rows.thumbHeight)))
        for shadow in rows.thumbShadows {
            thumb = AnyView(thumb.shadow(
                color: look.colour(isOn ? shadow.on : shadow.off, scheme: scheme),
                radius: CGFloat(shadow.radius),
                x: 0,
                y: CGFloat(shadow.y)
            ))
        }

        return ZStack(alignment: .leading) {
            // A strip of colour, longer than the track, that slides along behind it. Its ends are told to one shape: a longer view that is
            // cut off gets its colours squeezed into the track on macOS 15, and every switch looked half on.
            trackShape.fill(LinearGradient(
                stops: [
                    .init(color: look.colour(rows.accent, scheme: scheme), location: 0.35),
                    .init(color: look.colour(rows.muted, scheme: scheme), location: 0.65),
                ],
                startPoint: UnitPoint(x: isOn ? 0 : 1 - rows.gradientScale, y: 0.5),
                endPoint: UnitPoint(x: isOn ? rows.gradientScale : 1, y: 0.5)
            ))
            .frame(width: trackWidth, height: trackHeight)

            if isOn {
                trackShape.strokeBorder(look.colour(rows.onStroke, scheme: scheme), lineWidth: CGFloat(rows.onStrokeWidth))
                    .frame(width: trackWidth, height: trackHeight)
                if let inner = rows.onInnerShadow {
                    trackShape.stroke(look.colour(inner.colour, scheme: scheme), lineWidth: CGFloat(inner.lineWidth))
                        .blur(radius: CGFloat(inner.blur))
                        .offset(y: CGFloat(inner.offsetY))
                        .frame(width: trackWidth, height: trackHeight)
                        .mask(trackShape.frame(width: trackWidth, height: trackHeight))
                }
            } else {
                trackShape.strokeBorder(look.colour(rows.offBorder, scheme: scheme), lineWidth: CGFloat(rows.offBorderWidth))
                    .frame(width: trackWidth, height: trackHeight)
            }

            thumb
                .padding(.leading, inset)
                .offset(x: isOn ? travel : 0)
        }
        .frame(width: trackWidth, height: trackHeight, alignment: .leading)
        .contentShape(trackShape)
        .opacity(isEnabled ? 1 : rows.disabledOpacity)
        .animation(motion, value: isOn)
    }
}
