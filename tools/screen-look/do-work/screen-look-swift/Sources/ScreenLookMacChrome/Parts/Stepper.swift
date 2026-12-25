#if os(macOS)
import SwiftUI

/// The flat icon buttons of the stepper. Row path: `stepper.button`.
public struct StepperButtonLook: Codable, Sendable, Equatable {
    /// Least width of a button.
    public var width: Double
    public var height: Double
    public var cornerRadius: Double
    public var iconSize: Double
    public var iconWeight: LookWeight
    /// The symbol colour, at rest and hovered.
    public var ink: Stated<LookColour>
    /// The button's fill, at rest and hovered (the hover fill shows only while the button is enabled).
    public var fill: Stated<LookColour>
    public var disabledOpacity: Double
}

/// Every number and colour of the stepper. Row path: `stepper`.
public struct StepperRows: LookRows {
    public static var key: String { "stepper" }
    /// The value text in front of the buttons.
    public var figure: LookText
    public var figureColour: LookColour
    public var figureMinWidth: Double
    public var spacing: Double
    public var button: StepperButtonLook
}

/// A number with a minus and a plus button. The caller keeps the number and its text.
public struct SettingsStepperControl: View {
    @Binding public var value: Int
    public var range: ClosedRange<Int>
    public var valueText: String
    public var accessibilityLabel: String

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(value: Binding<Int>, range: ClosedRange<Int>, valueText: String, accessibilityLabel: String = "") {
        self._value = value
        self.range = range
        self.valueText = valueText
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        let rows = look.rows(StepperRows.self)
        HStack(spacing: CGFloat(rows.spacing)) {
            Text(valueText)
                .font(rows.figure.font)
                .foregroundStyle(look.colour(rows.figureColour, scheme: scheme))
                .frame(minWidth: CGFloat(rows.figureMinWidth), alignment: .trailing)

            StepperButton(symbol: "minus", label: "Decrease \(accessibilityLabel)") {
                if value > range.lowerBound { value -= 1 }
            }
            .disabled(value <= range.lowerBound)

            StepperButton(symbol: "plus", label: "Increase \(accessibilityLabel)") {
                if value < range.upperBound { value += 1 }
            }
            .disabled(value >= range.upperBound)
        }
    }
}

/// One flat icon button. Its hover and its enabled state come from the environment and its own hover.
private struct StepperButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let rows = look.rows(StepperRows.self).button
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)

        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: CGFloat(rows.iconSize), weight: rows.iconWeight.font))
                .foregroundStyle(look.colour(rows.ink.value(hovered: hovered, pressed: false), scheme: scheme))
                .frame(minWidth: CGFloat(rows.width))
                .frame(height: CGFloat(rows.height))
                .background {
                    shape.fill(look.colour(rows.fill.value(hovered: hovered && isEnabled, pressed: false), scheme: scheme))
                }
                .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle(isIcon: true))
        .fixedSize(horizontal: true, vertical: false)
        .opacity(isEnabled ? 1 : rows.disabledOpacity)
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
    }
}
#endif
