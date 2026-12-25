import AppKit
import ScreenLookMacChrome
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
    /// Standard spring confirmation animation (Emil Kowalski / Apple snappy curve).
    static func confirmationSpring(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.82)
    }
}

// MARK: - 1. Settings Row (shared `MacSettingsRow`, with xDive's call shapes)

typealias SettingsRow = MacSettingsRow

extension MacSettingsRow {
    /// A row with a help button behind its question mark.
    init(title: String, subtitle: String? = nil, help: SettingHelpContent, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(title: title, subtitle: subtitle, help: AnyView(SettingHelpButton(help)), trailing: trailing)
    }

    /// A row whose subtitle has its own colour, with an optional help button.
    init(title: String, subtitle: String? = nil, subtitleColor: Color, help: SettingHelpContent? = nil, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(title: title, subtitle: subtitle, subtitleColour: subtitleColor, help: help.map { AnyView(SettingHelpButton($0)) }, trailing: trailing)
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
                    ScreenLookTactileButton(
                        title: "Skip current reply",
                        symbol: "forward.end.fill",
                        variant: .subtle,
                        tooltip: "Stop the current spoken reply without muting",
                        accessibilityLabelText: "Skip current reply",
                        action: onSkipCurrentReply
                    )
                }
            }

            // AI Voice channel
            HStack(spacing: 8) {
                ScreenLookTactileButton(
                    symbol: voiceEffectivelyMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    variant: .subtle,
                    isActive: voiceEffectivelyMuted,
                    tint: voiceEffectivelyMuted ? P.cutaway : nil,
                    tooltip: voiceEffectivelyMuted ? "Unmute AI voice" : "Mute AI voice",
                    accessibilityLabelText: voiceEffectivelyMuted ? "Unmute AI voice" : "Mute AI voice"
                ) {
                    let nextMuted = !voiceEffectivelyMuted
                    voiceMuted = nextMuted
                    if !nextMuted && voiceVolume <= 0.01 {
                        voiceVolume = 1.0
                    }
                }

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
                ScreenLookTactileButton(
                    symbol: sfxEffectivelyMuted ? "bell.slash.fill" : "bell.fill",
                    variant: .subtle,
                    isActive: sfxEffectivelyMuted,
                    tint: sfxEffectivelyMuted ? P.cutaway : nil,
                    tooltip: sfxEffectivelyMuted ? "Unmute sound effects" : "Mute sound effects",
                    accessibilityLabelText: sfxEffectivelyMuted ? "Unmute sound effects" : "Mute sound effects"
                ) {
                    let nextMuted = !sfxEffectivelyMuted
                    sfxMuted = nextMuted
                    if !nextMuted && sfxVolume <= 0.01 {
                        sfxVolume = 0.72
                    }
                }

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

                            ScreenLookTactileButton(
                                symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                variant: .subtle,
                                isActive: muted,
                                tint: muted ? P.cutaway : nil,
                                accessibilityLabelText: muted ? "Unmute \(displayName)" : "Mute \(displayName)"
                            ) {
                                onTogglePeerMute(peer.id)
                            }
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
        case "message_send": return "Messages & email"
        case "payments": return "Payments"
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

// Chime & Sound Effects catalog + audio playback live in the single canonical owner
// `SoundFeedbackEngine.swift` (L101 zero duplication, zero HOME path leaks).
