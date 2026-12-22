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
    /// Concentric nested corner radius (`concentricInner(outer: 10, inset: 2) == 8`) for inner chips, thumbs, and micro-pills.
    static let nestedCornerRadius: CGFloat = Theme.Radius.concentricInner(outer: cornerRadius, inset: 2)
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
    var statusDotColor: Color? = nil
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
                if let dot = selectedOption?.statusDotColor {
                    Circle()
                        .fill(dot)
                        .frame(width: 6.5, height: 6.5)
                        .accessibilityHidden(true)
                } else if let activeSymbol {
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
        .padding(6)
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
                        if let dot = option.statusDotColor {
                            Circle()
                                .fill(dot)
                                .frame(width: 7, height: 7)
                                .frame(width: 15)
                                .accessibilityHidden(true)
                        } else if let sym = option.symbol {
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

                ScreenLookTactileSlider(
                    value: $value,
                    in: range,
                    accessibilityLabel: accessibilityLabel.isEmpty ? title : accessibilityLabel
                )
                .frame(width: sliderWidth)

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

// MARK: - 5b. Canonical Screen Look Audio Controls Mixer (`ScreenLookAudioMixerPanel`)

/// Compact inline/popover Screen Look Audio Controls panel separating AI Voice playback
/// from Sound Effects (both with tactile mute buttons and `ScreenLookTactileSlider` 0–100%),
/// optional per-peer mute toggles, plus an optional subtle `"Skip reply"` pill when an agent is speaking.
struct ScreenLookAudioMixerPanel: View {
    @Binding var voiceMuted: Bool
    @Binding var voiceVolume: Double
    @Binding var sfxMuted: Bool
    @Binding var sfxVolume: Double
    var isSpeakingNow: Bool = false
    var onSkipCurrentReply: (() -> Void)? = nil
    var peers: [ActorSeen] = []
    var mutedActorIDs: Set<String> = []
    var onTogglePeerMute: ((String) -> Void)? = nil
    var onInteractingChanged: ((Bool) -> Void)? = nil

    private var voiceEffectivelyMuted: Bool { voiceMuted || voiceVolume <= 0.001 }
    private var sfxEffectivelyMuted: Bool { sfxMuted || sfxVolume <= 0.001 }

    private func isPeerMuted(_ peer: ActorSeen) -> Bool {
        mutedActorIDs.contains(peer.id) || mutedActorIDs.contains(peer.name.lowercased())
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let voiceSliderBinding = Binding<Double>(
            get: { voiceEffectivelyMuted ? 0 : voiceVolume },
            set: { next in
                voiceVolume = max(0, min(1, next))
                voiceMuted = next <= 0.001
            }
        )
        let sfxSliderBinding = Binding<Double>(
            get: { sfxEffectivelyMuted ? 0 : sfxVolume },
            set: { next in
                sfxVolume = max(0, min(1, next))
                sfxMuted = next <= 0.001
            }
        )

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Audio Controls")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(P.ink2)
                Spacer(minLength: 4)
                if isSpeakingNow, let onSkipCurrentReply {
                    Button(action: onSkipCurrentReply) {
                        HStack(spacing: 4) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Skip current reply")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(P.ink2)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .buttonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())
                    .xdiveTooltip("Stop the current spoken reply without muting")
                    .accessibilityLabel("Skip current reply")
                }
            }

            // AI Voice channel
            HStack(spacing: 8) {
                Button {
                    let nextMuted = !voiceEffectivelyMuted
                    voiceMuted = nextMuted
                    if !nextMuted && voiceVolume <= 0.01 {
                        voiceVolume = 1.0
                    }
                } label: {
                    Image(systemName: voiceEffectivelyMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(voiceEffectivelyMuted ? P.cutaway : P.ink2)
                        .frame(width: 24, height: 24)
                        .buttonFace(primary: false, pressed: voiceEffectivelyMuted, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .xdiveTooltip(voiceEffectivelyMuted ? "Unmute AI voice" : "Mute AI voice")
                .accessibilityLabel(voiceEffectivelyMuted ? "Unmute AI voice" : "Mute AI voice")

                Text("AI Voice")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(P.ink)
                    .frame(width: 78, alignment: .leading)
                    .lineLimit(1)

                ScreenLookTactileSlider(
                    value: voiceSliderBinding,
                    in: 0...1,
                    compact: true,
                    muted: voiceEffectivelyMuted,
                    accessibilityLabel: "AI Voice volume"
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in onInteractingChanged?(true) }
                        .onEnded { _ in onInteractingChanged?(false) }
                )

                Text(voiceEffectivelyMuted ? "Off" : "\(Int((voiceVolume * 100).rounded()))%")
                    .font(T.mono.monospacedDigit())
                    .foregroundStyle(voiceEffectivelyMuted ? P.ink3 : P.ink2)
                    .frame(width: 34, alignment: .trailing)
                    .lineLimit(1)
            }

            // Sound Effects channel
            HStack(spacing: 8) {
                Button {
                    let nextMuted = !sfxEffectivelyMuted
                    sfxMuted = nextMuted
                    if !nextMuted && sfxVolume <= 0.01 {
                        sfxVolume = 0.72
                    }
                } label: {
                    Image(systemName: sfxEffectivelyMuted ? "bell.slash.fill" : "bell.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(sfxEffectivelyMuted ? P.cutaway : P.ink2)
                        .frame(width: 24, height: 24)
                        .buttonFace(primary: false, pressed: sfxEffectivelyMuted, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .xdiveTooltip(sfxEffectivelyMuted ? "Unmute sound effects" : "Mute sound effects")
                .accessibilityLabel(sfxEffectivelyMuted ? "Unmute sound effects" : "Mute sound effects")

                Text("Sound Effects")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(P.ink)
                    .frame(width: 78, alignment: .leading)
                    .lineLimit(1)

                ScreenLookTactileSlider(
                    value: sfxSliderBinding,
                    in: 0...1,
                    compact: true,
                    muted: sfxEffectivelyMuted,
                    accessibilityLabel: "Sound Effects volume"
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in onInteractingChanged?(true) }
                        .onEnded { _ in onInteractingChanged?(false) }
                )

                Text(sfxEffectivelyMuted ? "Off" : "\(Int((sfxVolume * 100).rounded()))%")
                    .font(T.mono.monospacedDigit())
                    .foregroundStyle(sfxEffectivelyMuted ? P.ink3 : P.ink2)
                    .frame(width: 34, alignment: .trailing)
                    .lineLimit(1)
            }

            if !peers.isEmpty, let onTogglePeerMute {
                Rectangle()
                    .fill(P.hairline)
                    .frame(height: 0.5)
                    .padding(.vertical, 2)

                Text("Peers")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(P.ink3)

                let peerRows = VStack(alignment: .leading, spacing: 4) {
                    ForEach(peers, id: \.id) { peer in
                        let muted = isPeerMuted(peer)
                        let short = ActiveActors.shortName(for: peer.name)
                        let displayName = short.isEmpty ? peer.name : short
                        HStack(spacing: 8) {
                            Text(displayName)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(muted ? P.ink3 : P.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Button {
                                onTogglePeerMute(peer.id)
                            } label: {
                                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(muted ? P.cutaway : P.ink2)
                                    .frame(width: 24, height: 22)
                                    .buttonFace(primary: false, pressed: muted, cornerRadius: Theme.Radius.chip)
                            }
                            .buttonStyle(TactilePressStyle(isIcon: true))
                            .accessibilityLabel(muted ? "Unmute \(displayName)" : "Mute \(displayName)")
                        }
                    }
                }

                if peers.count > 4 {
                    ScrollView(.vertical, showsIndicators: true) {
                        peerRows
                    }
                    .frame(maxHeight: 112)
                } else {
                    peerRows
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.card)
        .overlay(shape.strokeBorder(P.glassBorder, lineWidth: 0.5))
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

// Chime & Sound Effects catalog + audio playback live in the single canonical owner
// `SoundFeedbackEngine.swift` (L101 zero duplication, zero HOME path leaks).
