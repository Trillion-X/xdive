import AppKit
import ScreenLookMacChrome
import XdiveClient
import SwiftUI

/// Liquid Glass onboarding look mapped to Trillion X `screen-look` tokens
/// (`trillion` light alabaster + `trillion-black` dark obsidian).
/// Every text pair meets WCAG 2.1 AA (>= 4.5:1) in both light and dark.
/// The hex pairs stay exposed so `OnboardingAccessibilityTests` verifies exact contrast.
enum OB {
    struct Pair: Equatable { let light: UInt32, dark: UInt32 }

    // Text and Liquid Glass surfaces (alabaster light / museum obsidian dark)
    static let inkHex = Pair(light: 0x191919, dark: 0xFFFFFF)
    static let ink2Hex = Pair(light: 0x525257, dark: 0xB8BCC8)
    static let surfaceHex = Pair(light: 0xFFFDF8, dark: 0x0E0F13)
    static let cardHex = Pair(light: 0xF4F0E8, dark: 0x171920)
    static let cardOnHex = Pair(light: 0xFFF2F1, dark: 0x261518)
    /// Trillion thread-red strong action (white text passes AA >= 5.3:1 in both modes).
    static let actionHex = Pair(light: 0xD41919, dark: 0xD41919)
    static let actionTextHex = Pair(light: 0xFFFFFF, dark: 0xFFFFFF)
    /// Accent text (links, "Selected"): passes AA on surface, card, and selected card.
    static let accentTextHex = Pair(light: 0xB81414, dark: 0xFF8282)
    /// Granted / connected / selected semantic vibrant green (passes AA >= 4.5:1 on surface & card in both modes).
    static let okHex = Pair(light: 0x137A38, dark: 0x30D158)
    static let lineHex = Pair(light: 0xDDD8CE, dark: 0x2A2D36)
    /// Hero text on the atmospheric glass band.
    static let heroInkHex = Pair(light: 0x191919, dark: 0xFFFFFF)

    static func color(_ p: Pair) -> Color {
        Color(nsColor: NSColor(name: nil) { app in
            let dark = Theme.isDark(app)
            return NSColor(hex: dark ? p.dark : p.light)
        })
    }

    static let ink = color(inkHex)
    static let ink2 = color(ink2Hex)
    static let surface = color(surfaceHex)
    static let card = color(cardHex)
    static let cardOn = color(cardOnHex)
    static let action = color(actionHex)
    static let actionText = color(actionTextHex)
    static let accentText = color(accentTextHex)
    static let ok = color(okHex)
    static let line = color(lineHex)
    static let heroInk = color(heroInkHex)

    /// Text drawn on a background; the contrast test walks this list.
    static let textPairs: [(name: String, text: Pair, on: Pair)] = [
        ("ink on surface", inkHex, surfaceHex), ("ink2 on surface", ink2Hex, surfaceHex),
        ("ink on card", inkHex, cardHex), ("ink2 on card", ink2Hex, cardHex),
        ("ink on selected card", inkHex, cardOnHex), ("ink2 on selected card", ink2Hex, cardOnHex),
        ("accent on surface", accentTextHex, surfaceHex), ("accent on card", accentTextHex, cardHex),
        ("accent on selected card", accentTextHex, cardOnHex),
        ("ok on card", okHex, cardHex), ("ok on surface", okHex, surfaceHex),
        ("button text", actionTextHex, actionHex),
    ]

    /// Atmospheric Liquid Glass prism horizon band: soft daylight alabaster-prism in light,
    /// deep obsidian-prism in dark. Every stop meets AA against `heroInkHex`.
    static let skyLight: [UInt32] = [0xE3EBF9, 0xECE9F6, 0xF9EAE2, 0xF6E1D7]
    static let skyDark: [UInt32] = [0x0C0F19, 0x121626, 0x1A1628, 0x1F141D]

    static func sky(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: (scheme == .dark ? skyDark : skyLight).map { Color(nsColor: NSColor(hex: $0)) },
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    // MARK: - WCAG

    static func luminance(_ hex: UInt32) -> Double {
        func ch(_ v: UInt32) -> Double {
            let c = Double(v) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * ch((hex >> 16) & 0xFF) + 0.7152 * ch((hex >> 8) & 0xFF) + 0.0722 * ch(hex & 0xFF)
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - VoiceOver

/// What the onboarding views gave VoiceOver while rendering. Tests turn it on,
/// render each screen and check that every control has a label and a hint.
@MainActor
enum OBAccessibilityLog {
    struct Entry: Equatable { let label: String; let hint: String?; let control: Bool }
    static var recording = false
    static var entries: [Entry] = []
}

extension View {
    /// A control: label and hint for VoiceOver (and the onboarding accessibility test).
    @MainActor
    func obControl(_ label: String, hint: String, value: String? = nil) -> some View {
        if OBAccessibilityLog.recording { OBAccessibilityLog.entries.append(.init(label: label, hint: hint, control: true)) }
        return accessibilityLabel(label).accessibilityHint(hint).accessibilityValue(value ?? "")
    }

    /// Something VoiceOver reads that is not a control (a heading, a status).
    @MainActor
    func obLabel(_ label: String) -> some View {
        if OBAccessibilityLog.recording { OBAccessibilityLog.entries.append(.init(label: label, hint: nil, control: false)) }
        return accessibilityLabel(label)
    }

    /// Canonical Liquid Glass card surface for onboarding panels: tonal depth + whisper top rim.
    func obGlassCard(selected: Bool = false, cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background {
                ZStack {
                    shape.fill(selected ? OB.cardOn : P.glassWell)
                    if selected {
                        shape.strokeBorder(P.canopy.opacity(0.65), lineWidth: 1.25)
                    } else {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [P.glassRim.opacity(0.55), P.glassBorder, P.glassBorder.opacity(0.45)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    }
                }
            }
            .clipShape(shape)
    }
}

// MARK: - Liquid Glass Buttons

struct OBPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(OB.actionText)
            .padding(.horizontal, 20)
            .frame(minHeight: 36)
            .buttonFace(primary: true, pressed: configuration.isPressed, cornerRadius: Theme.Radius.button)
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct OBSecondaryButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(P.ink)
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .buttonFace(primary: false, pressed: configuration.isPressed, cornerRadius: Theme.Radius.button)
            .opacity(enabled ? (configuration.isPressed ? 0.84 : 1) : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Quiet text button (Back, Skip, subtle inline actions).
struct OBTextButton: ButtonStyle {
    var accent = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(accent ? OB.accentText : P.ink2)
            .padding(.vertical, 6).padding(.horizontal, 6)
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}

/// A selectable Liquid Glass card: icon, title, one line, and who gets the data.
struct OBChoiceCard: View {
    let icon: String
    let title: String
    let line: String
    var footnote: String?
    let selected: Bool
    var enabled = true
    let action: () -> Void

    var body: some View {
        let cardInset: CGFloat = 10
        let iconRadius = Theme.Radius.chip
        let cardRadius = Theme.Radius.concentricOuter(inner: iconRadius, inset: cardInset)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? OB.actionText : P.ink)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: iconRadius, style: .continuous)
                                .fill(selected ? P.canopy : P.glassElevated)
                        )
                        .accessibilityHidden(true)
                    Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(P.ink)
                    Spacer(minLength: 4)
                    if selected {
                        Label("Selected", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(OB.ok)
                            .labelStyle(.titleAndIcon)
                    }
                }
                Text(line).font(.system(size: 12.5)).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                if let footnote {
                    Text(footnote).font(.system(size: 12, weight: .semibold)).foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(cardInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .obGlassCard(selected: selected, cornerRadius: cardRadius)
            .contentShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            .opacity(enabled ? 1 : 0.6)
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityElement(children: .ignore)
        .obControl(title, hint: [line, footnote].compactMap { $0 }.joined(separator: ". "),
                   value: selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Liquid Glass segmented choice control (concentric continuous corners, never old orange capsules).
struct OBSegments<V: Hashable>: View {
    let label: String
    let options: [(value: V, title: String)]
    @Binding var selection: V
    var enabled = true

    var body: some View {
        let trackInset: CGFloat = 3
        let segmentRadius = Theme.Radius.concentricInner(outer: Theme.Radius.field, inset: trackInset)
        HStack(spacing: 3) {
            ForEach(options.indices, id: \.self) { i in
                let o = options[i]
                let on = o.value == selection
                Button { selection = o.value } label: {
                    HStack(spacing: 5) {
                        if on {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(P.canopy)
                                .accessibilityHidden(true)
                        }
                        Text(o.title).font(.system(size: 12, weight: on ? .semibold : .medium))
                    }
                    .foregroundStyle(on ? P.ink : P.ink2)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 28)
                    .background {
                        if on {
                            GlassSurfaceBackground(elevated: true, cornerRadius: segmentRadius)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: segmentRadius, style: .continuous))
                }
                .buttonStyle(TactilePressStyle())
                .obControl("\(label): \(o.title)", hint: "Choose \(o.title) for \(label.lowercased())",
                           value: on ? "Selected" : "Not selected")
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(trackInset)
        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.field)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}

/// On/off switch with the word next to it, never colour alone.
struct OBSwitch: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    var hint: String

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(P.ink)
                    if let detail {
                        Text(detail).font(.system(size: 12)).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Text(isOn ? "On" : "Off").font(.system(size: 12, weight: .semibold)).foregroundStyle(P.ink2)
                CanopySwitchTrack(isOn: isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .obControl(title, hint: hint, value: isOn ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }
}

/// Liquid Glass status tag ("Allowed" / "In use" / "Next").
struct OBStatusTag: View {
    let on: Bool
    var onText = "On"
    var offText = "Off"
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11.5, weight: .semibold))
            Text(on ? onText : offText)
                .font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(on ? P.landed : P.ink2)
        .padding(.horizontal, 9)
        .frame(minHeight: 24)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(on ? P.landedSoft : P.glassWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .stroke(on ? P.landed.opacity(0.45) : P.glassBorder, lineWidth: 0.75)
        )
    }
}

struct OBKeycap: View {
    let text: String
    var small = false
    var body: some View {
        Text(text)
            .font(.system(size: small ? 11.5 : 13.5, weight: .semibold, design: .rounded))
            .foregroundStyle(P.ink)
            .padding(.horizontal, small ? 7 : 11)
            .frame(minWidth: small ? 30 : 40, minHeight: small ? 24 : 32)
            .glassControlFace(elevated: true, cornerRadius: Theme.Radius.keycap)
    }
}
