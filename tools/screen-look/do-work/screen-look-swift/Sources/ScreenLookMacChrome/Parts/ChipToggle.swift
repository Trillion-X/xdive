import SwiftUI

/// A chip that is on or off. On, it shows a check mark and its words are heavier.
/// `spokenName` is what a screen reader says; `valueWhenOn` and `valueWhenOff` are the spoken values.
public struct ChipToggle: View {
    public var title: String
    public var isOn: Bool
    public var spokenName: String
    public var valueWhenOn: String
    public var valueWhenOff: String
    public var help: String?
    public let onToggle: () -> Void

    public init(
        _ title: String,
        isOn: Bool,
        spokenName: String,
        valueWhenOn: String,
        valueWhenOff: String,
        help: String? = nil,
        onToggle: @escaping () -> Void
    ) {
        self.title = title
        self.isOn = isOn
        self.spokenName = spokenName
        self.valueWhenOn = valueWhenOn
        self.valueWhenOff = valueWhenOff
        self.help = help
        self.onToggle = onToggle
    }

    public var body: some View {
        Button(action: onToggle) {
            Text(title)
        }
        .buttonStyle(ChipToggleStyle(isOn: isOn))
        .modifier(ChipToggleHelp(help: help))
        .accessibilityLabel(spokenName)
        .accessibilityValue(isOn ? valueWhenOn : valueWhenOff)
    }
}

/// The toggle chip's button style: the press and the pointer go to its drawing.
public struct ChipToggleStyle: ButtonStyle {
    public var isOn: Bool

    public init(isOn: Bool) {
        self.isOn = isOn
    }

    public func makeBody(configuration: Configuration) -> some View {
        ChipToggleBody(label: configuration.label, isOn: isOn, isPressed: configuration.isPressed)
    }
}

/// The toggle chip drawn from its inputs: the check mark while on, the words, the fill and the outline.
/// The press feedback is the shared press face, so a picture sets the press and the pointer the same way.
public struct ChipToggleDrawing<Label: View>: View {
    public let label: Label
    public var isOn: Bool
    public var hovered: Bool
    public var pressed: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(label: Label, isOn: Bool, hovered: Bool, pressed: Bool) {
        self.label = label
        self.isOn = isOn
        self.hovered = hovered
        self.pressed = pressed
    }

    public var body: some View {
        let rows = look.rows(ChipLook.self).toggle
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        TactilePressFace(
            label: HStack(spacing: CGFloat(rows.gap)) {
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: CGFloat(rows.checkSize), weight: .named(rows.checkWeight)))
                }
                label
                    .font(.system(size: CGFloat(rows.fontSize), weight: .named(isOn ? rows.onWeight : rows.offWeight)))
                    .lineLimit(1)
            }
            .foregroundStyle(look.colour(isOn ? rows.ink.on : rows.ink.off, scheme: scheme))
            .padding(.horizontal, CGFloat(rows.horizontalPadding))
            .frame(height: CGFloat(rows.height))
            .background(shape.fill(look.colour(isOn ? rows.fill.on : rows.fill.off, scheme: scheme)))
            .overlay(
                shape.strokeBorder(look.colour(isOn ? rows.stroke.on : rows.stroke.off, scheme: scheme), lineWidth: CGFloat(rows.strokeWidth))
            ),
            isPressed: pressed,
            hovered: hovered,
            isIcon: false
        )
    }
}

private struct ChipToggleBody<Label: View>: View {
    let label: Label
    let isOn: Bool
    let isPressed: Bool

    @State private var hovered = false

    var body: some View {
        ChipToggleDrawing(label: label, isOn: isOn, hovered: hovered, pressed: isPressed)
            .onHover { hovered = $0 }
    }
}

private struct ChipToggleHelp: ViewModifier {
    let help: String?

    func body(content: Content) -> some View {
        if let help {
            content.help(help)
        } else {
            content
        }
    }
}
