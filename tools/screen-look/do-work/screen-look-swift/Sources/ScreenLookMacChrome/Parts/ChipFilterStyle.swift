import SwiftUI

/// Button style for a chip that is one of several choices: the chosen one is raised, the others have a hover well, and
/// every chip has a small scale on hover and press. A symbol in it moves as its row says. Use as `.buttonStyle(ChipFilterStyle(chosen: isChosen))`.
public struct ChipFilterStyle: ButtonStyle {
    public var chosen: Bool

    public init(chosen: Bool = false) {
        self.chosen = chosen
    }

    public func makeBody(configuration: Configuration) -> some View {
        ChipFilterBody(label: configuration.label, chosen: chosen, isPressed: configuration.isPressed)
    }
}

/// The filter chip drawn from its inputs: the label in the chip's font and words colour, the raised face or the hover well,
/// and the hover and press scales. The button style sets the pointer and the press; a picture sets them directly.
public struct ChipFilterDrawing<Label: View>: View {
    public let label: Label
    public var chosen: Bool
    public var hovered: Bool
    public var pressed: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(label: Label, chosen: Bool, hovered: Bool, pressed: Bool) {
        self.label = label
        self.chosen = chosen
        self.hovered = hovered
        self.pressed = pressed
    }

    public var body: some View {
        let rows = look.rows(ChipLook.self).filter
        let seconds = look.rows(MotionRows.self).reducedSeconds
        label
            .font(.system(size: CGFloat(rows.fontSize), weight: .named(chosen ? rows.chosenWeight : rows.otherWeight)))
            .foregroundStyle(look.colour(chosen ? rows.ink.on : rows.ink.off, scheme: scheme))
            .padding(.horizontal, CGFloat(rows.horizontalPadding))
            .frame(height: CGFloat(rows.height))
            .fixedSize(horizontal: true, vertical: false)
            .background {
                if chosen {
                    TactileButtonFace(pressed: pressed, hovered: hovered, cornerRadius: CGFloat(rows.cornerRadius))
                } else if hovered {
                    RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous).fill(look.colour(rows.hoverFill, scheme: scheme))
                }
            }
            .scaleEffect(!reduceMotion ? (pressed ? CGFloat(rows.pressScale) : (hovered ? CGFloat(rows.hoverScale) : 1)) : 1)
            .opacity(isEnabled ? 1 : rows.disabledOpacity)
            .animation(rows.hoverMotion.animation(reduceMotion: reduceMotion, reducedSeconds: seconds), value: hovered)
            .animation(rows.pressMotion.animation(reduceMotion: reduceMotion, reducedSeconds: seconds), value: pressed)
    }
}

private struct ChipFilterBody<Label: View>: View {
    let label: Label
    let chosen: Bool
    let isPressed: Bool

    @State private var hovered = false

    var body: some View {
        ChipFilterDrawing(label: label, chosen: chosen, hovered: hovered, pressed: isPressed)
            .onHover { hovered = $0 }
    }
}
