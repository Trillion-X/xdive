import AppKit
import AVFoundation
import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Unified Screen Look Design Tokens

/// Single source of truth for `Screen Look` Settings & Popover control geometry so alignment,
/// corner radii, dropdowns, sliders, and tactile controls can never drift across panes.
enum ScreenLookMetrics {
    /// Unified `10pt` continuous corner radius for inputs, search bars, dropdowns, sidebar items, and control rows.
    static let cornerRadius: CGFloat = 10
    /// Concentric nested corner radius (`10 - 2 = 8`) for inner chips, thumbs, and micro-pills.
    static let nestedCornerRadius: CGFloat = 8
    /// Canonical row horizontal inset matching `SettingsMetrics.rowHorizontalPadding`.
    static let rowHorizontalPadding: CGFloat = SettingsMetrics.rowHorizontalPadding
    /// Canonical row vertical inset matching `SettingsMetrics.rowVerticalPadding`.
    static let rowVerticalPadding: CGFloat = SettingsMetrics.rowVerticalPadding
    /// Canonical row minimum height matching `SettingsMetrics.rowMinHeight`.
    static let rowMinHeight: CGFloat = SettingsMetrics.rowMinHeight
    /// Uniform spacing inside right-aligned trailing action clusters.
    static let actionClusterSpacing: CGFloat = 8
    /// Uniform tactile control height (parity with `PrimaryButton` / `SecondaryButton`).
    static let controlHeight: CGFloat = TactileButtonStyle.height
    /// Uniform text / search input field height.
    static let fieldHeight: CGFloat = 30
    /// Standard spring confirmation animation (Emil Kowalski / Apple snappy curve).
    static func confirmationSpring(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.82)
    }
}

// MARK: - 1. Canonical Settings Row (`ScreenLookSettingsRow`)

/// Single reusable Settings row primitive: left title + optional `?` help + optional subtitle,
/// `Spacer(minLength: 12)`, and right-aligned trailing action cluster.
/// Carries ZERO hover state so non-interactive rows never mutate background on hover.
struct ScreenLookSettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = P.ink3
    var help: SettingHelpContent? = nil
    var preventTitleTruncation: Bool = false
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Space.s12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                        .modifier(ConditionalHorizontalFixedSize(enabled: preventTitleTruncation))
                    if let help {
                        SettingHelpButton(help)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(T.caption)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(preventTitleTruncation ? 1 : 0)

            Spacer(minLength: Theme.Space.s12)

            trailing()
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.vertical, ScreenLookMetrics.rowVerticalPadding)
        .frame(minHeight: ScreenLookMetrics.rowMinHeight)
    }
}

private struct ConditionalHorizontalFixedSize: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.fixedSize(horizontal: true, vertical: false)
        } else {
            content
        }
    }
}

// MARK: - 2. Right-Aligned Switch Control (ZERO Greedy Internal Spacer!)

/// Standalone `CanopySwitchTrack` button with NO internal `Spacer()`.
/// Use this inside any trailing `HStack` action cluster so preceding controls (`Edit`, `Chime|File|Silent`,
/// `Trash`, `▶`) stay locked right-aligned alongside the switch instead of being pushed left.
struct ScreenLookSwitchButton: View {
    @Binding var isOn: Bool
    var accessibilityLabel: String

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            CanopySwitchTrack(isOn: isOn)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

// MARK: - 3. Shared Tactile Button (`ScreenLookTactileButton`)

/// Reusable on-brand tactile button built on `TactileButtonFace` + `TactilePressStyle`
/// with uniform corner radius, height, hover lift, active state, and optional tooltip.
struct ScreenLookTactileButton: View {
    enum Variant {
        case primary
        case secondary
        case subtle
        case destructive
    }

    var title: String? = nil
    var symbol: String? = nil
    var shortcut: String? = nil
    var variant: Variant = .secondary
    var isActive: Bool = false
    var minWidth: CGFloat? = nil
    var height: CGFloat = ScreenLookMetrics.controlHeight
    var cornerRadius: CGFloat = ScreenLookMetrics.nestedCornerRadius
    var tooltip: String? = nil
    var accessibilityLabelText: String? = nil
    let action: () -> Void

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    private var foregroundColor: Color {
        switch variant {
        case .primary:
            return P.buttonPrimaryText
        case .destructive:
            return hovered ? P.cutaway : P.ink2
        case .secondary:
            return isActive ? P.ink : (hovered ? P.ink : P.ink2)
        case .subtle:
            return isActive ? P.canopy : (hovered ? P.ink : P.ink2)
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isIconOnly = (title == nil || title?.isEmpty == true)

        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: isIconOnly ? 12 : 11, weight: isActive ? .semibold : .medium))
                }
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 12, weight: (variant == .primary || isActive) ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if let shortcut, !shortcut.isEmpty {
                    Text(shortcut)
                        .font(T.mono)
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, isIconOnly ? 0 : 10)
            .frame(minWidth: minWidth ?? (isIconOnly ? height : nil), minHeight: height)
            .frame(height: height)
            .background {
                switch variant {
                case .primary:
                    TactileButtonFace(primary: true, pressed: false, cornerRadius: cornerRadius)
                case .secondary:
                    if isActive {
                        ZStack {
                            TactileButtonFace(primary: false, pressed: false, cornerRadius: cornerRadius)
                            shape.strokeBorder(P.canopy.opacity(isDark ? 0.65 : 0.55), lineWidth: 1)
                        }
                    } else {
                        TactileButtonFace(primary: false, pressed: false, cornerRadius: cornerRadius)
                    }
                case .subtle:
                    shape
                        .fill(
                            isActive
                                ? P.canopySoft
                                : (hovered ? P.glassHover : (isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)))
                        )
                        .overlay(
                            shape.strokeBorder(
                                isActive ? P.canopy.opacity(0.45) : P.glassBorder,
                                lineWidth: 0.5
                            )
                        )
                case .destructive:
                    if hovered {
                        shape
                            .fill(P.cutaway.opacity(isDark ? 0.16 : 0.11))
                            .overlay(shape.strokeBorder(P.cutaway.opacity(0.35), lineWidth: 0.5))
                    } else {
                        TactileButtonFace(primary: false, pressed: false, cornerRadius: cornerRadius)
                    }
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: true, vertical: false)
        .opacity(isEnabled ? 1.0 : 0.48)
        .onHover { hovered = $0 }
        .modifier(OptionalXdiveTooltip(tooltip: tooltip, visibleLabel: title))
        .accessibilityLabel(accessibilityLabelText ?? title ?? tooltip ?? "Button")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct OptionalXdiveTooltip: ViewModifier {
    let tooltip: String?
    let visibleLabel: String?

    func body(content: Content) -> some View {
        if let tooltip, !tooltip.isEmpty {
            content.xdiveTooltip(tooltip, visibleTriggerLabel: visibleLabel)
        } else {
            content
        }
    }
}

// MARK: - 4. Shared Custom Dropdown (`ScreenLookDropdown`) — Zero System NSPopUpButton

struct ScreenLookDropdownOption<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var isDividerBefore: Bool = false

    var id: Value { value }
}

/// Custom `Screen Look` popover dropdown matching the Profiles switcher aesthetic:
/// tactile rounded trigger + crisp hover-highlighted `10pt` continuous popover menu + `P.canopy` checkmark.
/// Completely replaces macOS's ugly default blue `NSPopUpButton` across Settings.
struct ScreenLookDropdown<Selection: Hashable>: View {
    @Binding var selection: Selection
    let options: [ScreenLookDropdownOption<Selection>]
    var placeholder: String = "Select"
    var leadingSymbol: String? = nil
    var minWidth: CGFloat? = nil
    var maxWidth: CGFloat? = 240
    var popoverMinWidth: CGFloat = 216
    var accessibilityLabel: String = ""

    @ViewState private var isPresented = false
    @ViewState private var hoveredValue: Selection?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    init(
        selection: Binding<Selection>,
        options: [ScreenLookDropdownOption<Selection>],
        placeholder: String = "Select",
        leadingSymbol: String? = nil,
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat? = 240,
        popoverMinWidth: CGFloat = 216,
        accessibilityLabel: String = ""
    ) {
        self._selection = selection
        self.options = options
        self.placeholder = placeholder
        self.leadingSymbol = leadingSymbol
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.popoverMinWidth = popoverMinWidth
        self.accessibilityLabel = accessibilityLabel
    }

    init(
        selection: Binding<Selection>,
        simpleOptions: [(value: Selection, label: String)],
        placeholder: String = "Select",
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat? = 240,
        popoverMinWidth: CGFloat = 200,
        accessibilityLabel: String = ""
    ) {
        self._selection = selection
        self.options = simpleOptions.map { ScreenLookDropdownOption(value: $0.value, label: $0.label) }
        self.placeholder = placeholder
        self.leadingSymbol = nil
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.popoverMinWidth = popoverMinWidth
        self.accessibilityLabel = accessibilityLabel
    }

    private var selectedOption: ScreenLookDropdownOption<Selection>? {
        options.first(where: { $0.value == selection })
    }

    var body: some View {
        let displayLabel = selectedOption?.label ?? placeholder
        let activeSymbol = selectedOption?.symbol ?? leadingSymbol
        let shape = RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)

        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                if let activeSymbol {
                    Image(systemName: activeSymbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(P.ink2)
                }
                Text(displayLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selectedOption == nil ? P.ink3 : P.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(P.ink3)
                    .rotationEffect(.degrees(isPresented ? 180 : 0))
                    .animation(Theme.Motion.snappy, value: isPresented)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: minWidth ?? 112, maxWidth: maxWidth)
            .frame(height: ScreenLookMetrics.controlHeight)
            .background {
                TactileButtonFace(primary: false, pressed: isPresented, cornerRadius: ScreenLookMetrics.nestedCornerRadius)
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: maxWidth == nil, vertical: false)
        .opacity(isEnabled ? 1.0 : 0.48)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            dropdownPopoverContent
        }
        .accessibilityLabel(accessibilityLabel.isEmpty ? displayLabel : "\(accessibilityLabel): \(displayLabel)")
    }

    private var dropdownPopoverContent: some View {
        let needsScroll = options.count > 9
        return Group {
            if needsScroll {
                ScrollView(.vertical, showsIndicators: true) {
                    optionListBody
                }
                .frame(maxHeight: 280)
            } else {
                optionListBody
            }
        }
        .padding(8)
        .frame(minWidth: popoverMinWidth, maxWidth: 320)
    }

    private var optionListBody: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                if option.isDividerBefore {
                    Rectangle()
                        .fill(P.hairline)
                        .frame(height: 0.5)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                }
                let isSelected = option.value == selection
                let isHovered = hoveredValue == option.value
                Button {
                    selection = option.value
                    isPresented = false
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        if let sym = option.symbol {
                            Image(systemName: sym)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(isSelected ? P.canopy : P.ink2)
                                .frame(width: 15)
                        }
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(option.label)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                            if let subtitle = option.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 10)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(P.canopy)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(isHovered ? P.glassHover : (isSelected ? P.glassWell : Color.clear))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { over in
                    hoveredValue = over ? option.value : (hoveredValue == option.value ? nil : hoveredValue)
                }
            }
        }
    }
}

// MARK: - 5. Non-Wrapping Slider Row (`ScreenLookSliderRow`)

/// Reusable Settings slider row where min/max labels (`Slow`, `Fast`) are locked with
/// `.fixedSize(horizontal: true, vertical: false)` + `.lineLimit(1)` so they NEVER wrap mid-word.
struct ScreenLookSliderRow: View {
    let title: String
    var subtitle: String? = nil
    var help: SettingHelpContent? = nil
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var minLabel: String
    var maxLabel: String
    var valueText: String? = nil
    var sliderWidth: CGFloat = 140
    var accessibilityLabel: String = ""

    var body: some View {
        ScreenLookSettingsRow(title: title, subtitle: subtitle, help: help) {
            HStack(spacing: 8) {
                Text(minLabel)
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Slider(value: $value, in: range)
                    .frame(width: sliderWidth)
                    .accessibilityLabel(accessibilityLabel.isEmpty ? title : accessibilityLabel)

                Text(maxLabel)
                    .font(T.caption)
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let valueText, !valueText.isEmpty {
                    Text(valueText)
                        .font(T.mono.monospacedDigit())
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - 6. Unified 10pt Search, Text & Numeric Fields

/// Shared `10pt` continuous corner radius search field matching sidebar rows and History cards.
struct ScreenLookSearchField: View {
    let prompt: String
    @Binding var text: String
    var isStatic: Bool = false
    var height: CGFloat = ScreenLookMetrics.fieldHeight
    var onSubmit: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)

        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(P.ink3)

            if isStatic {
                Text(text.isEmpty ? prompt : text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(text.isEmpty ? P.ink3 : P.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(1)
            } else {
                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(P.ink)
                    .onSubmit { onSubmit?() }
            }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(P.ink3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: height)
        .background(
            shape.fill(isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.05))
        )
        .overlay(
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07),
                lineWidth: 0.5
            )
        )
    }
}

/// Shared `10pt` continuous corner radius text field replacing raw `.roundedBorder` inline fields.
struct ScreenLookTextField: View {
    let placeholder: String
    @Binding var text: String
    var monospaced: Bool = false
    var isSecure: Bool = false
    var height: CGFloat = ScreenLookMetrics.fieldHeight
    var onSubmit: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)

        Group {
            if isSecure {
                SecureField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(monospaced ? T.mono : .system(size: 12.5))
                    .onSubmit { onSubmit?() }
            } else {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(monospaced ? T.mono : .system(size: 12.5))
                    .onSubmit { onSubmit?() }
            }
        }
        .foregroundStyle(P.ink)
        .padding(.horizontal, 10)
        .frame(height: height)
        .background(
            shape.fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
        )
        .overlay(
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                lineWidth: 0.5
            )
        )
    }
}

/// Shared `10pt` continuous corner radius numeric field (e.g., Spend Caps USD inputs)
/// with clean integrated leading/trailing adornments (`$` / `USD`).
struct ScreenLookNumericField: View {
    let title: String
    @Binding var value: Double
    var prefix: String? = nil
    var suffix: String? = nil
    var fieldWidth: CGFloat = 68
    var accessibilityLabel: String = ""

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)

        HStack(spacing: 6) {
            if let prefix, !prefix.isEmpty {
                Text(prefix)
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(P.ink3)
                    .fixedSize()
            }
            TextField(
                title,
                value: $value,
                format: .number.precision(.fractionLength(0...2))
            )
            .textFieldStyle(.plain)
            .font(T.mono.monospacedDigit())
            .foregroundStyle(P.ink)
            .multilineTextAlignment(.trailing)
            .frame(width: fieldWidth)
            .accessibilityLabel(accessibilityLabel.isEmpty ? title : accessibilityLabel)

            if let suffix, !suffix.isEmpty {
                Rectangle()
                    .fill(P.hairline)
                    .frame(width: 0.5, height: 14)
                Text(suffix)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink3)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: ScreenLookMetrics.fieldHeight)
        .background(
            shape.fill(isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.04))
        )
        .overlay(
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.085),
                lineWidth: 0.5
            )
        )
        .opacity(isEnabled ? 1.0 : 0.48)
    }
}

// MARK: - 6b. Plain-English Label Normalizer (`ScreenLookLabels`) — Zero Raw Machine Slugs in UI

/// Converts internal machine identifiers (`show_everyone`, `party_set_mode:lock`, `dnd`,
/// `tink_clear`, `files_read`, `Clive (Ming)`) into clean human-readable Settings copy.
enum ScreenLookLabels {
    static func triggerModality(_ raw: String) -> String {
        switch raw.lowercased() {
        case "voice_phrase": return "Voice phrase"
        case "silent_speech": return "Silent speech"
        case "hand_gesture": return "Hand gesture"
        case "hotkey": return "Hotkey"
        case "sound": return "Sound"
        default: return humanizeSlug(raw)
        }
    }

    static func triggerOperation(_ raw: String) -> String {
        switch raw.lowercased() {
        case "undock": return "Float popover"
        case "dock": return "Dock to menu bar"
        case "show_everyone": return "Open all actor surfaces"
        case "party_set_mode:lock": return "Lock screen access"
        case "party_set_mode:knock": return "Ask before joining"
        case "party_set_mode:open": return "Open screen access"
        default: return humanizeSlug(raw)
        }
    }

    static func chimeEvent(_ raw: String) -> String {
        switch raw.lowercased() {
        case "task_finished": return "Task finished"
        case "needs_approval": return "Needs approval"
        case "party_knock": return "Someone knocks"
        case "locket_drop": return "Incoming drop"
        default: return humanizeSlug(raw)
        }
    }

    static func schedulePosture(_ raw: String) -> String {
        switch raw.lowercased() {
        case "dnd": return "Do Not Disturb"
        case "lock": return "Locked"
        case "out_of_office": return "Out of office"
        case "focus": return "Focus"
        default: return humanizeSlug(raw)
        }
    }

    static func scheduleDays(_ days: [String]) -> String {
        let normalized = Set(days.map { $0.lowercased() })
        let allDays: Set<String> = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        let weekdays: Set<String> = ["mon", "tue", "wed", "thu", "fri"]
        let weekends: Set<String> = ["sat", "sun"]
        if normalized == allDays { return "Every day" }
        if normalized == weekdays { return "Weekdays" }
        if normalized == weekends { return "Weekends" }
        return days.map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined(separator: ", ")
    }

    static func toolCategory(_ raw: String) -> String {
        switch raw.lowercased() {
        case "files_read": return "Files"
        case "shell_exec": return "Terminal"
        case "message_send": return "Messages & email"
        case "payments": return "Payments"
        case "screen_drop": return "Screen notes"
        default: return humanizeSlug(raw)
        }
    }

    /// Strips internal parenthetical model/engine suffixes like `"Clive (Ming)"` → `"Clive"`.
    static func cleanVoiceLabel(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"\s*\([^)]*\)\s*"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? raw : stripped
    }

    private static func humanizeSlug(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ":", with: " · ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = cleaned.first else { return raw }
        return String(first).uppercased() + cleaned.dropFirst()
    }
}

// MARK: - 7. Shared Status & Confirmation Pill (`ScreenLookBadgePill`)

struct ScreenLookBadgePill: View {
    let text: String
    var symbol: String? = nil
    var tone: Color = P.ink2
    var background: Color? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let fill = background ?? tone.opacity(isDark ? 0.16 : 0.11)

        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(
            RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                .fill(fill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                .strokeBorder(tone.opacity(isDark ? 0.28 : 0.18), lineWidth: 0.5)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - 8. DATA-Driven Chime Catalog, Sound Library & Real Audio Preview Player

struct ChimeNoteSpec: Decodable, Sendable {
    let freq_hz: Double
    let freq_end_hz: Double?
    let start_ms: Double
    let duration_ms: Double
    let gain: Double
    let attack_ms: Double?
    let decay_ms: Double?
    let harmonics: [Harmonic]?

    struct Harmonic: Decodable, Sendable {
        let ratio: Double
        let gain: Double
    }
}

struct ChimePresetDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let description: String
    let kind: String
    let notes: [ChimeNoteSpec]

    static func == (lhs: ChimePresetDescriptor, rhs: ChimePresetDescriptor) -> Bool {
        lhs.id == rhs.id && lhs.label == rhs.label && lhs.kind == rhs.kind
    }
}

struct SoundGeneratorDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let fallbackSound: String
}

struct DiscoveredSoundFile: Identifiable, Equatable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let source: String
}

enum ChimeAudioCatalog {
    /// Maps legacy starter IDs (`glass_soft`, `tink_clear`, `wood_knock`, `drop_ping`) to canonical `chimes.json` presets.
    static let legacyAliasMap: [String: String] = [
        "glass_soft": "chime:soft-marimba",
        "marimba_done": "chime:soft-marimba",
        "tink_clear": "chime:gentle-bell",
        "wood_knock": "chime:wood-knock",
        "drop_ping": "chime:water-drop",
    ]

    static func canonicalPresetID(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return legacyAliasMap[trimmed] ?? trimmed
    }

    static func loadPresets() -> [ChimePresetDescriptor] {
        guard let data = OpenToolDataLocator.discoverJSON(relativePath: "tools/capture-and-play-live-audio/read-data/chimes.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let presetsObj = root["presets"] as? [String: [String: Any]] else {
            return fallbackPresets
        }
        var result: [ChimePresetDescriptor] = []
        for (id, row) in presetsObj {
            let kind = (row["kind"] as? String) ?? "procedural"
            guard kind != "silent" else { continue }
            let label = (row["label"] as? String) ?? id
            let description = (row["description"] as? String) ?? ""
            var notes: [ChimeNoteSpec] = []
            if let rawNotes = row["notes"],
               let noteData = try? JSONSerialization.data(withJSONObject: rawNotes),
               let decoded = try? JSONDecoder().decode([ChimeNoteSpec].self, from: noteData) {
                notes = decoded
            }
            result.append(ChimePresetDescriptor(id: id, label: label, description: description, kind: kind, notes: notes))
        }
        let sorted = result.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        return sorted.isEmpty ? fallbackPresets : sorted
    }

    static func loadGenerators() -> [SoundGeneratorDescriptor] {
        guard let data = OpenToolDataLocator.discoverJSON(relativePath: "tools/capture-and-play-live-audio/read-data/chimes.json"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let gens = root["generator_protocols"] as? [String: [String: Any]] else {
            return [
                SoundGeneratorDescriptor(id: "diffusers-audio", label: "Local Diffusers.js Audio Generator", fallbackSound: "chime:soft-marimba"),
                SoundGeneratorDescriptor(id: "ace-step", label: "ACE-Step Local Audio Synthesizer", fallbackSound: "chime:gentle-bell"),
            ]
        }
        return gens.map { id, row in
            SoundGeneratorDescriptor(
                id: id,
                label: (row["label"] as? String) ?? id,
                fallbackSound: (row["fallback_sound"] as? String) ?? "chime:soft-marimba"
            )
        }
        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Discovers real local audio files from `~/.xdive/sounds` and repository sound directories.
    static func discoverLocalSoundFiles() -> [DiscoveredSoundFile] {
        let fm = FileManager.default
        let exts: Set<String> = ["wav", "aiff", "aif", "caf", "mp3", "m4a"]
        var found: [DiscoveredSoundFile] = []
        var seen = Set<String>()

        let homeSounds = fm.homeDirectoryForCurrentUser.appendingPathComponent(".xdive/sounds")
        var dirs: [(url: URL, label: String)] = [(homeSounds, "~/.xdive/sounds")]

        if let toolsData = OpenToolDataLocator.discoverJSON(relativePath: "tools/capture-and-play-live-audio/read-data/chimes.json"),
           !toolsData.isEmpty {
            let candidates = [
                URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("tools"),
                URL(fileURLWithPath: "/Users/brianakhtar/dev/xdive/tools"),
            ]
            for dir in candidates where fm.fileExists(atPath: dir.path) {
                dirs.append((dir, "tools"))
                break
            }
        }

        for (dir, sourceLabel) in dirs {
            guard fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }
            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard exts.contains(ext), seen.insert(fileURL.path).inserted else { continue }
                found.append(DiscoveredSoundFile(
                    name: fileURL.deletingPathExtension().lastPathComponent,
                    path: fileURL.path,
                    source: sourceLabel
                ))
                if found.count >= 40 { break }
            }
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static let fallbackPresets: [ChimePresetDescriptor] = [
        ChimePresetDescriptor(
            id: "chime:soft-marimba",
            label: "Soft Marimba",
            description: "Warm two-note major third micro-chime for completed tasks.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 523.25, freq_end_hz: nil, start_ms: 0, duration_ms: 110, gain: 0.72, attack_ms: 4, decay_ms: 75, harmonics: [.init(ratio: 2, gain: 0.18)]),
                ChimeNoteSpec(freq_hz: 659.25, freq_end_hz: nil, start_ms: 58, duration_ms: 140, gain: 0.80, attack_ms: 4, decay_ms: 95, harmonics: [.init(ratio: 2, gain: 0.16)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:gentle-bell",
            label: "Gentle Bell",
            description: "Clear crystalline bell ping for confirmation requests.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 783.99, freq_end_hz: nil, start_ms: 0, duration_ms: 185, gain: 0.78, attack_ms: 3, decay_ms: 135, harmonics: [.init(ratio: 2, gain: 0.22)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:wood-knock",
            label: "Wood Knock",
            description: "Subtle double percussive tap for incoming party knocks.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 440, freq_end_hz: nil, start_ms: 0, duration_ms: 48, gain: 0.85, attack_ms: 1.5, decay_ms: 28, harmonics: [.init(ratio: 1.58, gain: 0.25)]),
                ChimeNoteSpec(freq_hz: 493.88, freq_end_hz: nil, start_ms: 78, duration_ms: 52, gain: 0.82, attack_ms: 1.5, decay_ms: 30, harmonics: [.init(ratio: 1.58, gain: 0.22)]),
            ]
        ),
        ChimePresetDescriptor(
            id: "chime:water-drop",
            label: "Water Drop",
            description: "Quick rising droplet tone for incoming drops or pins.",
            kind: "procedural",
            notes: [
                ChimeNoteSpec(freq_hz: 587.33, freq_end_hz: 880, start_ms: 0, duration_ms: 85, gain: 0.78, attack_ms: 3, decay_ms: 55, harmonics: [.init(ratio: 2, gain: 0.12)]),
            ]
        ),
    ]
}

/// Real local chime & custom audio file preview player for Settings > Profiles > Chimes.
@MainActor
final class ChimeAudioPreviewPlayer {
    static let shared = ChimeAudioPreviewPlayer()

    private var activePlayer: AVAudioPlayer?
    private var activeSound: NSSound?

    private init() {}

    /// Plays the chime rule immediately: local file if `custom_file`, or synthesized PCM WAV from `chimes.json`.
    @discardableResult
    func preview(rule: ChimeRuleItem, presets: [ChimePresetDescriptor] = ChimeAudioCatalog.loadPresets()) -> Bool {
        guard rule.sound_mode != "silent" else { return false }

        if rule.sound_mode == "custom_file" || rule.sound_asset.hasPrefix("/") || rule.sound_asset.hasPrefix("file://") {
            let cleanPath = rule.sound_asset.hasPrefix("file://")
                ? (URL(string: rule.sound_asset)?.path ?? rule.sound_asset)
                : rule.sound_asset
            if FileManager.default.fileExists(atPath: cleanPath) {
                return playFile(atPath: cleanPath)
            }
        }

        let canonical = ChimeAudioCatalog.canonicalPresetID(for: rule.sound_asset)
        let preset = presets.first(where: { $0.id == canonical }) ?? presets.first ?? ChimeAudioCatalog.fallbackPresets[0]
        return playProceduralPreset(preset)
    }

    @discardableResult
    func playFile(atPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        if let player = try? AVAudioPlayer(contentsOf: url) {
            player.volume = 0.65
            player.prepareToPlay()
            activePlayer = player
            return player.play()
        }
        if let sound = NSSound(contentsOf: url, byReference: true) {
            sound.volume = 0.65
            activeSound = sound
            return sound.play()
        }
        return false
    }

    @discardableResult
    func playProceduralPreset(_ preset: ChimePresetDescriptor) -> Bool {
        let wav = Self.synthesizeWAV(notes: preset.notes, sampleRate: 24_000, volume: 0.55)
        if !wav.isEmpty, let player = try? AVAudioPlayer(data: wav) {
            player.volume = 0.75
            player.prepareToPlay()
            activePlayer = player
            return player.play()
        }
        if let fallback = NSSound(named: NSSound.Name("Glass")) {
            fallback.volume = 0.45
            activeSound = fallback
            return fallback.play()
        }
        return false
    }

    /// Pure deterministic PCM16 WAV synthesis from `chimes.json` note specs (usable & testable headless).
    nonisolated static func synthesizeWAV(notes: [ChimeNoteSpec], sampleRate: Int = 24_000, volume: Double = 0.55) -> Data {
        guard !notes.isEmpty, sampleRate > 0 else { return Data() }
        let totalMs = notes.map { $0.start_ms + $0.duration_ms }.max() ?? 160
        let totalSamples = max(1, Int((totalMs / 1000.0) * Double(sampleRate)) + 120)
        var mix = [Double](repeating: 0, count: totalSamples)
        let tau = Double.pi * 2.0

        for note in notes {
            let startIdx = max(0, Int((note.start_ms / 1000.0) * Double(sampleRate)))
            let len = max(1, Int((note.duration_ms / 1000.0) * Double(sampleRate)))
            let attackSamples = max(1.0, ((note.attack_ms ?? 3.0) / 1000.0) * Double(sampleRate))
            let decaySamples = max(1.0, ((note.decay_ms ?? (note.duration_ms * 0.7)) / 1000.0) * Double(sampleRate))
            let f0 = note.freq_hz
            let f1 = note.freq_end_hz ?? f0
            let harmonics = note.harmonics ?? []

            var phase = 0.0
            for i in 0..<len {
                let idx = startIdx + i
                guard idx < totalSamples else { break }
                let progress = Double(i) / Double(len)
                let freq = f0 + (f1 - f0) * progress
                phase += tau * freq / Double(sampleRate)

                let env: Double
                if Double(i) < attackSamples {
                    env = Double(i) / attackSamples
                } else {
                    env = exp(-Double(i - Int(attackSamples)) / decaySamples)
                }

                var sample = sin(phase)
                for h in harmonics {
                    sample += sin(phase * h.ratio) * h.gain
                }
                mix[idx] += sample * note.gain * env * volume
            }
        }

        var pcm = Data(capacity: totalSamples * 2)
        for s in mix {
            let clamped = max(-0.98, min(0.98, s))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { pcm.append(contentsOf: $0) }
        }
        return VoiceSignatureAudio.wavData(fromPCM16: pcm, sampleRate: sampleRate)
    }
}
