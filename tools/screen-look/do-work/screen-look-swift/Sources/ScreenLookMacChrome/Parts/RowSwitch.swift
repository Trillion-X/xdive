import SwiftUI

/// A settings row with an on/off switch at the end. The whole row can take a hover well, and the switch can press,
/// both from the row's numbers (`hoverWell`, `switchPressFeedback`). Toggling calls `onToggle` with the new value.
public struct SettingsToggleRow: View {
    public var title: String
    public var subtitle: String?
    public var help: AnyView?
    public var isOn: Bool
    public var onToggle: (Bool) -> Void

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: Bool

    public init(
        title: String,
        subtitle: String? = nil,
        help: AnyView? = nil,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) {
        self.init(title: title, subtitle: subtitle, help: help, isOn: isOn, onToggle: onToggle, startsHovered: false)
    }

    /// The same row, already under the pointer. Pictures use it to draw the hover state; apps do not need it.
    init(
        title: String,
        subtitle: String? = nil,
        help: AnyView? = nil,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void,
        startsHovered: Bool
    ) {
        self.title = title
        self.subtitle = subtitle
        self.help = help
        self.isOn = isOn
        self.onToggle = onToggle
        _hovered = State(initialValue: startsHovered)
    }

    /// The same row, with its title given as a label.
    public init(label: String, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        self.init(title: label, isOn: isOn, onToggle: onToggle)
    }

    /// The same row, bound to a flag.
    public init(title: String, subtitle: String? = nil, help: AnyView? = nil, isOn: Binding<Bool>) {
        self.init(title: title, subtitle: subtitle, help: help, isOn: isOn.wrappedValue, onToggle: { isOn.wrappedValue = $0 })
    }

    public var body: some View {
        let rows = look.rows(RowLook.self)
        MacSettingsRow(title: title, subtitle: subtitle, help: help) {
            switchControl(rows: rows)
        }
        .background {
            if let well = rows.hoverWell {
                RoundedRectangle(cornerRadius: CGFloat(well.cornerRadius), style: .continuous)
                    .fill(hovered ? look.colour(well.colour, scheme: scheme) : Color.clear)
                    .animation(well.motion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds), value: hovered)
            }
        }
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private func switchControl(rows: RowLook) -> some View {
        let button = Button {
            onToggle(!isOn)
        } label: {
            CanopySwitchTrack(isOn: isOn)
        }
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? look.rows(RowLook.self).onWord : look.rows(RowLook.self).offWord)

        if rows.switchPressFeedback {
            button.buttonStyle(TactilePressStyle(isIcon: true))
        } else {
            button.buttonStyle(.plain)
        }
    }
}
