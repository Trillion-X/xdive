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

// MARK: - 5b. The sound card

/// How loud the AIs and xdive's own sounds are, a way past the answer that is being spoken, and who is quiet.
struct ScreenLookAudioMixerPanel: View {
    @Binding var voiceMuted: Bool
    @Binding var voiceVolume: Double
    @Binding var sfxMuted: Bool
    @Binding var sfxVolume: Double
    /// Who speaks now.
    var speaker: String? = nil
    var onSkipCurrentReply: () -> Void = {}
    var peers: [ActorSeen] = []
    var mutedActorIDs: Set<String> = []
    var onTogglePeerMute: (String) -> Void = { _ in }
    var onInteractingChanged: (Bool) -> Void = { _ in }

    /// As wide as the buttons above, so every word in the card starts at one edge.
    private static let face: CGFloat = 28

    var body: some View {
        MenuCard {
            Grid(alignment: .leading, horizontalSpacing: Theme.Space.s8, verticalSpacing: Theme.Space.s4) {
                channel("Voice", symbol: "speaker.wave.2.fill", off: "speaker.slash.fill", isMuted: $voiceMuted, volume: $voiceVolume, usual: 1)
                channel("Effects", symbol: "bell.fill", off: "bell.slash.fill", isMuted: $sfxMuted, volume: $sfxVolume, usual: 0.72)
            }
            if speaker != nil || !peers.isEmpty {
                MenuCardLines(high: 204) {
                    if let speaker {
                        ScreenLookMenuRow(label: "Skip \(speaker)", mark: AnyView(Image(systemName: "forward.end.fill").foregroundStyle(P.ink2).frame(width: Self.face)), action: onSkipCurrentReply)
                    }
                    ForEach(peers, id: \.id) { line($0) }
                }
            }
        }
    }

    private func channel(_ name: String, symbol: String, off: String, isMuted: Binding<Bool>, volume: Binding<Double>, usual: Double) -> some View {
        let isOff = isMuted.wrappedValue || volume.wrappedValue <= 0.001
        return GridRow {
            ScreenLookTactileButton(symbol: isOff ? off : symbol, variant: .subtle, isActive: isOff, tint: isOff ? P.cutaway : nil,
                                    tooltip: isOff ? "Turn on" : "Mute", accessibilityLabelText: isOff ? "Turn \(name) on" : "Mute \(name)") {
                isMuted.wrappedValue = !isOff
                if isOff, volume.wrappedValue <= 0.01 { volume.wrappedValue = usual }
            }
            Text(name).font(T.body).foregroundStyle(P.ink)
            ScreenLookTactileSlider(value: Binding { isOff ? 0 : volume.wrappedValue } set: { next in
                volume.wrappedValue = max(0, min(1, next))
                isMuted.wrappedValue = next <= 0.001
            }, in: 0...1, compact: true, muted: isOff, accessibilityLabel: "\(name) volume")
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in onInteractingChanged(true) }.onEnded { _ in onInteractingChanged(false) })
        }
    }

    private func line(_ peer: ActorSeen) -> some View {
        let isQuiet = mutedActorIDs.contains(peer.id) || mutedActorIDs.contains(peer.name.lowercased())
        let short = ActiveActors.shortName(for: peer.name), name = short.isEmpty ? peer.name : short
        return ScreenLookMenuRow(label: name, mark: AnyView(LivingActorAvatar(actorId: peer.id, size: Self.face, showCornerBadge: false)),
                                 trailingSymbol: isQuiet ? "speaker.slash.fill" : "speaker.wave.2.fill") { onTogglePeerMute(peer.id) }
            .accessibilityLabel(isQuiet ? "Let \(name) speak" : "Mute \(name)")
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
