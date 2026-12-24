import SwiftUI

/// How a pressable label moves when pressed or hovered. Family `press`: `read-data/mac-look/press.json`.
public struct PressLook: LookRows {
    public static var key: String { "press" }

    /// Scale while pressed.
    public var pressScale: TextAndIcon
    /// Scale while hovered. Nil means no hover lift.
    public var hoverScale: TextAndIcon?
    /// Brightness added while hovered and not pressed. Zero means none.
    public var hoverBrightness: Double
    public var pressedOpacity: Double
    /// True: press and hover do nothing while the control is disabled.
    public var gatedByEnabled: Bool
    public var pressMotion: AnimationLook
    public var releaseMotion: AnimationLook
    public var hoverMotion: AnimationLook

    public init(
        pressScale: TextAndIcon, hoverScale: TextAndIcon?, hoverBrightness: Double, pressedOpacity: Double,
        gatedByEnabled: Bool, pressMotion: AnimationLook, releaseMotion: AnimationLook, hoverMotion: AnimationLook
    ) {
        self.pressScale = pressScale
        self.hoverScale = hoverScale
        self.hoverBrightness = hoverBrightness
        self.pressedOpacity = pressedOpacity
        self.gatedByEnabled = gatedByEnabled
        self.pressMotion = pressMotion
        self.releaseMotion = releaseMotion
        self.hoverMotion = hoverMotion
    }
}

/// The pressable label drawn from its state. Hover and pressed are plain inputs, so a picture can set them.
public struct TactilePressFace<Label: View>: View {
    public var label: Label
    public var isPressed: Bool
    public var hovered: Bool
    public var isIcon: Bool

    @Environment(\.macLook) private var look
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(label: Label, isPressed: Bool, hovered: Bool = false, isIcon: Bool = false) {
        self.label = label
        self.isPressed = isPressed
        self.hovered = hovered
        self.isIcon = isIcon
    }

    public var body: some View {
        let rows = look.rows(PressLook.self)
        let seconds = look.rows(MotionRows.self).reducedSeconds
        label
            .scaleEffect(scale(rows))
            .brightness(brightness(rows))
            .opacity(opacity(rows))
            .animation(
                (isPressed ? rows.pressMotion : rows.releaseMotion).animation(reduceMotion: reduceMotion, reducedSeconds: seconds),
                value: isPressed
            )
            .animation(
                rows.hoverMotion.animation(reduceMotion: reduceMotion, reducedSeconds: seconds),
                value: hovered
            )
    }

    /// Pressing and hovering move the label only when the control is enabled (or the look does not gate on that) and Reduce Motion is off.
    private func live(_ rows: PressLook) -> Bool {
        isEnabled || !rows.gatedByEnabled
    }

    private func scale(_ rows: PressLook) -> CGFloat {
        guard live(rows) && !reduceMotion else { return 1 }
        if isPressed { return CGFloat(isIcon ? rows.pressScale.icon : rows.pressScale.text) }
        if hovered, let lift = rows.hoverScale { return CGFloat(isIcon ? lift.icon : lift.text) }
        return 1
    }

    private func brightness(_ rows: PressLook) -> Double {
        hovered && !isPressed && live(rows) ? rows.hoverBrightness : 0
    }

    private func opacity(_ rows: PressLook) -> Double {
        isPressed && live(rows) ? rows.pressedOpacity : 1
    }
}

/// Press and hover feedback for any button label. Use as `.buttonStyle(TactilePressStyle(isIcon: true))`.
public struct TactilePressStyle: ButtonStyle {
    public var isIcon: Bool

    public init(isIcon: Bool = false) {
        self.isIcon = isIcon
    }

    public func makeBody(configuration: Configuration) -> some View {
        TactilePressBody(label: configuration.label, isPressed: configuration.isPressed, isIcon: isIcon)
    }
}

private struct TactilePressBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    let isIcon: Bool
    @State private var hovered = false

    var body: some View {
        TactilePressFace(label: label, isPressed: isPressed, hovered: hovered, isIcon: isIcon)
            .onHover { hovered = $0 }
    }
}
