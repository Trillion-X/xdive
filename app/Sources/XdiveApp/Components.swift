import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

typealias P = Theme.Palette
typealias T = Theme.Typography

/// Sculptural geometric `xdive` brand emblem: precision twin-chevron Dive-X
/// set inside an obsidian optical jewel with a subtle prismatic specular rim.
struct XdiveMark: View {
    var size: CGFloat = 22
    var body: some View {
        let corner = max(5, round(size * 0.28))
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let prismRim = AngularGradient(
            colors: [
                P.emblemInk.opacity(0.42),
                P.hold.opacity(0.65),
                P.canopy.opacity(0.75),
                P.sky.opacity(0.70),
                P.emblemInk.opacity(0.28),
                P.emblemInk.opacity(0.42),
            ],
            center: .center,
            angle: .degrees(-35)
        )
        ZStack {
            shape.fill(P.emblemFill)
            // Soft internal optical refraction sheen in the top-right corner
            shape.fill(
                RadialGradient(
                    colors: [P.prismWarm.opacity(0.55), P.prismCobalt.opacity(0.25), Color.clear],
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: size * 0.95
                )
            )
            shape.fill(LinearGradient(colors: [P.buttonSheenTop, P.buttonSheenBottom], startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(prismRim, lineWidth: 0.75)
            XdiveLogoShape()
                .fill(
                    LinearGradient(
                        colors: [P.emblemInk, P.emblemInk.opacity(0.86)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .padding(size * 0.21)
        }
        .frame(width: size, height: size)
        .shadow(color: P.buttonContact, radius: 1.5, y: 1)
        .accessibilityHidden(true)
    }
}

/// Backward-compatible alias for `XdiveMark` so every legacy call site wears the real `xdive` logo.
struct DropMark: View {
    var size: CGFloat = 16
    var body: some View {
        XdiveMark(size: size)
    }
}

struct Keycap: View {
    let text: String
    var lit = false
    var body: some View {
        Text(text)
            .font(T.mono)
            .foregroundStyle(P.ink2)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.keycap, style: .continuous).fill(P.glassWell))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.keycap, style: .continuous).stroke(lit ? P.canopy : P.glassBorder, lineWidth: lit ? 1.25 : 0.5))
    }
}

/// Single-row balanced mode selector on a recessed neutral track with lifted tactile thumb.
/// Zero dead whitespace, zero internal jargon ("Keep mouse", "Guide", "Take over").
/// Concentric geometry: 8pt track − 2pt padding = 6pt segments, total height 28pt (parity with `PrimaryButton` / `SecondaryButton`).
struct ModeSegments: View {
    @Binding var mode: InputMode
    var driveAllowed: Bool
    @ViewState private var hovered: InputMode?
    @Environment(\.colorScheme) private var colorScheme

    private let modes: [InputMode] = [.background, .guide, .drive]

    var body: some View {
        let isDark = colorScheme == .dark
        let trackInset: CGFloat = 2
        let trackShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let segmentRadius = Theme.Radius.concentricInner(outer: Theme.Radius.button, inset: trackInset)

        HStack(spacing: 2) {
            ForEach(modes, id: \.self) { m in
                let selected = mode == m
                let disabled = m == .drive && !driveAllowed
                Button { if !disabled { mode = m } } label: {
                    HStack(spacing: 5) {
                        Image(systemName: m.symbol)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                        Text(m.plainLabel)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(disabled ? P.ink3.opacity(0.6) : (selected ? P.ink : P.ink2))
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background {
                        if selected {
                            TactileButtonFace(primary: false, pressed: false, cornerRadius: segmentRadius)
                        } else if hovered == m && !disabled {
                            RoundedRectangle(cornerRadius: segmentRadius, style: .continuous)
                                .fill(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: segmentRadius, style: .continuous))
                }
                .buttonStyle(TactilePressStyle())
                .disabled(disabled)
                .onHover { isOver in hovered = isOver ? m : (hovered == m ? nil : hovered) }
                .xdiveTooltip(disabled ? "Enable Take over in Settings first" : m.note, visibleTriggerLabel: m.plainLabel)
                .accessibilityLabel(m.plainLabel)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(trackInset)
        .frame(height: TactileButtonStyle.height)
        .background(
            trackShape.fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
        )
        .overlay(
            trackShape.strokeBorder(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06), lineWidth: 0.5)
        )
        .animation(Theme.Motion.snappy, value: mode)
    }
}

extension InputMode {
    var symbol: String {
        switch self {
        case .dryRun: return "eye"
        case .background: return "square.stack"
        case .drive: return "cursorarrow"
        case .guide: return "hand.point.up.left"
        }
    }
    /// Internal/legacy mode title preserved for onboarding compatibility tests.
    var title: String {
        switch self {
        case .dryRun: return "Dry-run"
        case .background: return "Background"
        case .drive: return "Drive"
        case .guide: return "Guide"
        }
    }
    /// Plain human wording shown in the popover drawer (zero internal jargon).
    var plainLabel: String {
        switch self {
        case .background: return "Keep mouse"
        case .guide: return "Guide"
        case .drive: return "Take over"
        case .dryRun: return "Preview"
        }
    }
    var note: String {
        switch self {
        case .dryRun: return "Shows what it would do. Nothing is clicked."
        case .background: return "Acts in your apps while you keep working. Your pointer stays put."
        case .drive: return "Uses your real mouse and keyboard. Move to take over."
        case .guide: return "Explains, points and draws. You do the clicking; it never acts."
        }
    }
}

/// Compact glass icon-or-pill button with hover highlight, press scale, tooltip and a11y label.
struct GlassActionButton: View {
    let icon: String
    var label: String? = nil
    let tooltip: String
    var shortcut: String? = nil
    var destructive = false
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                if let label {
                    Text(label)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(destructive && hovered ? P.cutaway : (hovered ? P.ink : P.ink2))
            .padding(.horizontal, label == nil ? 0 : 6)
            .frame(minWidth: 28, minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .fill(hovered ? (destructive ? P.cutaway.opacity(0.12) : P.glassHover) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .xdiveTooltip(tooltip, shortcut: shortcut, visibleTriggerLabel: label)
        .accessibilityLabel(label ?? tooltip)
    }
}

/// 16 pt disciplined monochrome status glyph for a step or task:
/// done = quiet monochrome check, active = single accent pulse dot,
/// waiting = crisp monochrome ring + dot, todo = hairline outline, failed = error cross.
struct StepGlyph: View {
    let status: Step.Status
    var time: Double = 0
    var body: some View {
        ZStack {
            switch status {
            case .done:
                Circle().fill(P.glassElevated)
                Circle().stroke(P.glassBorder, lineWidth: 0.75)
                Image(systemName: "checkmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(P.ink2)
            case .active:
                Circle().fill(P.glassElevated)
                Circle().stroke(P.hairlineStrong, lineWidth: 1.25).padding(0.75)
                Circle().fill(P.canopy).frame(width: 5.5, height: 5.5)
                    .opacity(Theme.Motion.reduce ? 1 : 0.5 + 0.5 * cos(time * 4))
            case .waiting:
                Circle().fill(P.glassElevated)
                Circle().stroke(P.ink, lineWidth: 1.5).padding(1)
                Circle().fill(P.ink).frame(width: 4.5, height: 4.5)
            case .todo:
                Circle().stroke(P.hairlineStrong, lineWidth: 1.1).padding(1.25)
            case .failed:
                Circle().fill(P.glassElevated)
                Circle().stroke(P.cutaway.opacity(0.65), lineWidth: 1.0).padding(0.75)
                Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(P.cutaway)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

struct SectionHeader: View {
    let text: String
    var trailing: AnyView? = nil
    var body: some View {
        HStack {
            Text(text).font(T.caption).foregroundStyle(P.ink3)
            Spacer()
            trailing
        }
    }
}

/// Shared structural metrics for `PrimaryButton` and `SecondaryButton` so it is
/// structurally impossible for Primary and Secondary buttons to ever diverge in height,
/// horizontal padding, or tactile anatomy — only color tokens change.
struct TactileButtonStyle: ButtonStyle {
    static let height: CGFloat = 28
    static let horizontalPadding: CGFloat = 12
    static let fontSize: CGFloat = 12

    let primary: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Self.fontSize, weight: .semibold))
            .foregroundStyle(primary ? P.buttonPrimaryText : P.ink)
            .padding(.horizontal, Self.horizontalPadding)
            .frame(height: Self.height)
            .buttonFace(primary: primary, pressed: configuration.isPressed)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct PrimaryButton: ButtonStyle {
    static var height: CGFloat { TactileButtonStyle.height }
    static var horizontalPadding: CGFloat { TactileButtonStyle.horizontalPadding }
    func makeBody(configuration: Configuration) -> some View {
        TactileButtonStyle(primary: true).makeBody(configuration: configuration)
    }
}

struct SecondaryButton: ButtonStyle {
    static var height: CGFloat { TactileButtonStyle.height }
    static var horizontalPadding: CGFloat { TactileButtonStyle.horizontalPadding }
    func makeBody(configuration: Configuration) -> some View {
        TactileButtonStyle(primary: false).makeBody(configuration: configuration)
    }
}

/// 3D tactile destructive-red Liquid Glass button face using the exact same 5-layer
/// `one-button-face` anatomy as `TactileButtonFace` (base fill, top-to-bottom specular sheen,
/// 1pt inset top highlight bevel, crisp 1pt outer edge, and contact + drop shadows).
struct TactileDestructiveButtonFace: View {
    var hovered: Bool = false
    var pressed: Bool = false
    var cornerRadius: CGFloat = Theme.Radius.button

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark

        let fillColor: Color = {
            if pressed {
                return Color(.sRGB, red: 0.76, green: 0.14, blue: 0.13)
            }
            if hovered {
                return isDark
                    ? Color(.sRGB, red: 0.96, green: 0.25, blue: 0.22)
                    : Color(.sRGB, red: 0.93, green: 0.20, blue: 0.17)
            }
            return isDark
                ? Color(.sRGB, red: 0.89, green: 0.20, blue: 0.18)
                : Color(.sRGB, red: 0.86, green: 0.17, blue: 0.15)
        }()

        let sheenTop = Color.white.opacity(pressed ? 0.08 : 0.20)
        let sheenBottom = Color.black.opacity(0.14)
        let insetHighlight = Color.white.opacity(pressed ? 0.12 : 0.36)
        let outerEdge = Color.black.opacity(isDark ? 0.48 : 0.20)
        let contactShadow = isDark ? Color.black.opacity(0.45) : P.buttonContact
        let dropShadow = isDark ? Color.black.opacity(0.32) : P.buttonShadow

        ZStack {
            shape.fill(fillColor)
                .shadow(color: contactShadow, radius: 0.5, y: 1)
                .shadow(color: dropShadow, radius: 4, y: 3)
            shape.fill(LinearGradient(colors: [sheenTop, sheenBottom], startPoint: .top, endPoint: .bottom))
            shape.inset(by: 0.5).stroke(insetHighlight, lineWidth: 1)
                .offset(y: 1)
                .mask(shape)
            shape.strokeBorder(outerEdge, lineWidth: 1)
        }
    }
}

/// Borderless tonal Liquid Glass recessed well for inline composers, chat bubbles, and working rows.
/// Zero flat `strokeBorder` outlines — conveys depth strictly through calibrated tonal contrast
/// and a whisper-soft inner optical catchlight.
struct BorderlessTonalGlassWell: View {
    var cornerRadius: CGFloat = Theme.Radius.card
    var focused: Bool = false
    var lifted: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark
        let baseFill: Color = {
            if lifted {
                return isDark ? Color.white.opacity(0.115) : Color.black.opacity(0.072)
            }
            if isDark {
                return Color.black.opacity(focused ? 0.30 : 0.23)
            }
            return Color.black.opacity(focused ? 0.058 : 0.042)
        }()
        let catchlightTop: Color = isDark
            ? Color.white.opacity(lifted ? 0.06 : 0.025)
            : Color.white.opacity(lifted ? 0.30 : 0.0)
        let catchlightBottom: Color = isDark
            ? Color.white.opacity(lifted ? 0.0 : 0.035)
            : Color.black.opacity(lifted ? 0.015 : 0.01)

        ZStack {
            shape.fill(baseFill)
            shape.fill(
                LinearGradient(
                    colors: [catchlightTop, Color.clear, catchlightBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

extension View {
    func destructiveButtonFace(
        hovered: Bool = false,
        pressed: Bool = false,
        cornerRadius: CGFloat = Theme.Radius.button
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(TactileDestructiveButtonFace(hovered: hovered, pressed: pressed, cornerRadius: cornerRadius))
            .contentShape(shape)
    }
}

/// Canonical divider-free Liquid Glass card container for stacked `UnifiedActionRow` lists
/// (shared by Settings > Profiles and Onboarding > Pick your agent).
struct UnifiedActionCard<Content: View>: View {
    static var contentInset: CGFloat { 4 }
    var spacing: CGFloat = 4
    var showBorder: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(spacing: spacing) {
            content()
        }
        .padding(Self.contentInset)
        .background {
            if showBorder {
                ZStack {
                    shape.fill(P.glassWell)
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [P.glassRim.opacity(0.55), P.glassBorder, P.glassBorder.opacity(0.45)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                }
            } else {
                GlassSurfaceBackground(elevated: false, cornerRadius: Theme.Radius.card)
            }
        }
        .clipShape(shape)
    }
}

/// Monochrome SF Symbol glyph styled for `UnifiedActionRow`'s 32×32 icon tile.
struct UnifiedRowSymbolIcon: View {
    let symbol: String
    var selected: Bool = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(selected ? P.buttonPrimaryText : P.ink)
    }
}

/// Uniform continuous rounded-square secondary action button for `UnifiedActionRow`.
struct UnifiedRowSecondaryAction: View {
    let title: String
    var minWidth: CGFloat = 72
    var accessibilityLabelText: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(minWidth: minWidth)
        }
        .buttonStyle(SecondaryButton())
        .accessibilityLabel(accessibilityLabelText ?? title)
    }
}

/// Canonical divider-free action row shared across Settings > Profiles and Onboarding:
/// uniform 34×34 continuous rounded-square icon tile (`SettingsSidebarIconTile` visual system),
/// crisp left title + optional plain status (`Ready` / `Not set up`), subtle rounded hover well
/// (`Theme.Radius.button`), and uniform right-aligned control slot.
struct UnifiedActionRow<Icon: View, Trailing: View>: View {
    let title: String
    var status: String? = nil
    var statusActive: Bool = false
    var selected: Bool = false
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 6
    var hoverHighlight: Bool = false
    private let wrapIconInTile: Bool
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing

    @ViewState private var hovered = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        title: String,
        status: String? = nil,
        statusActive: Bool = false,
        selected: Bool = false,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 6,
        hoverHighlight: Bool = false,
        wrapIconInTile: Bool = true,
        @ViewBuilder icon: @escaping () -> Icon,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.status = status
        self.statusActive = statusActive
        self.selected = selected
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.hoverHighlight = hoverHighlight
        self.wrapIconInTile = wrapIconInTile
        self.icon = icon
        self.trailing = trailing
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let tileSize: CGFloat = 34
        let rowRadius = Theme.Radius.concentricInner(outer: Theme.Radius.card, inset: UnifiedActionCard<EmptyView>.contentInset)
        let cornerInset = min(horizontalPadding, verticalPadding)
        let tileCorner = hoverHighlight
            ? Theme.Radius.concentricInner(outer: rowRadius, inset: cornerInset, minimum: 4)
            : SettingsSidebarIconTile.cornerRadius(for: tileSize)
        let tileShape = RoundedRectangle(cornerRadius: tileCorner, style: .continuous)
        let tileFill: Color = isDark
            ? Color.white.opacity(selected ? 0.16 : 0.09)
            : Color.white
        let tileBorder: Color = isDark
            ? Color.white.opacity(selected ? 0.18 : 0.11)
            : Color.black.opacity(selected ? 0.14 : 0.09)
        let tileShadowOpacity: Double = isDark
            ? (selected ? 0.24 : 0.14)
            : (selected ? 0.08 : 0.04)

        HStack(spacing: Theme.Space.s12) {
            if wrapIconInTile {
                icon()
                    .frame(width: tileSize, height: tileSize)
                    .background(
                        tileShape
                            .fill(tileFill)
                            .shadow(
                                color: Color.black.opacity(tileShadowOpacity),
                                radius: 1,
                                y: 0.5
                            )
                    )
                    .overlay(
                        tileShape
                            .strokeBorder(tileBorder, lineWidth: 0.5)
                    )
                    .accessibilityHidden(true)
            } else {
                icon()
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)

                if let status {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusActive ? P.landed : P.ink3.opacity(0.45))
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(status)
                            .font(T.callout)
                            .foregroundStyle(P.ink2)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: Theme.Space.s8)

            trailing()
        }
        .padding(.leading, hoverHighlight ? cornerInset : horizontalPadding)
        .padding(.trailing, horizontalPadding)
        .padding(.vertical, hoverHighlight ? cornerInset : verticalPadding)
        .background(
            RoundedRectangle(cornerRadius: rowRadius, style: .continuous)
                .fill(hoverHighlight && hovered ? P.glassHover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: rowRadius, style: .continuous))
        .onHover { if hoverHighlight { hovered = $0 } }
    }
}

extension UnifiedActionRow where Icon == SettingsSidebarIconTile, Trailing == UnifiedRowSecondaryAction {
    init(
        symbol: String,
        title: String,
        status: String? = nil,
        statusActive: Bool = false,
        horizontalPadding: CGFloat = 10,
        actionTitle: String,
        actionMinWidth: CGFloat = 72,
        actionAccessibilityLabel: String? = nil,
        action: @escaping () -> Void
    ) {
        self.init(
            title: title,
            status: status,
            statusActive: statusActive,
            selected: false,
            horizontalPadding: horizontalPadding,
            verticalPadding: 8,
            hoverHighlight: false,
            wrapIconInTile: false,
            icon: { SettingsSidebarIconTile(symbol: symbol, selected: false, size: 34) },
            trailing: {
                UnifiedRowSecondaryAction(
                    title: actionTitle,
                    minWidth: actionMinWidth,
                    accessibilityLabelText: actionAccessibilityLabel,
                    action: action
                )
            }
        )
    }
}

/// Canonical concentric rounded-square Trillion switch track matching `Theme.Radius.button`:
/// 44×22pt `RoundedRectangle(cornerRadius: 7, style: .continuous)` track with 2pt inset,
/// concentric 22×18pt `RoundedRectangle(cornerRadius: 5, style: .continuous)` thumb
/// (`outerRadius 7 - inset 2 = innerRadius 5`) translating 0 ↔ 18pt, 2.8× sliding two-stop
/// gradient track, crisp outlined off-track + dimmed flat off-thumb, layered on-thumb
/// elevation shadows, and cubic-bezier(0.26, 0.75, 0.38, 0.45) motion (250ms on / 125ms off).
struct CanopySwitchTrack: View {
    let isOn: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private var switchMuted: Color {
        colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)
    }

    private var offBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    private var thumbFill: Color {
        Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 1)
    }

    private var gradientOffsetX: CGFloat {
        isOn ? 0 : -(CanopySwitch.trackWidth * (CanopySwitch.gradientScale - 1))
    }

    private var thumbOffsetX: CGFloat {
        isOn ? CanopySwitch.thumbTravel : 0
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: CanopySwitch.trackCornerRadius, style: .continuous)
        let thumbShape = RoundedRectangle(cornerRadius: CanopySwitch.thumbCornerRadius, style: .continuous)
        let motion = CanopySwitch.motion(isOn: isOn, reduceMotion: reduceMotion)

        ZStack(alignment: .leading) {
            // Sliding 2.8× two-stop gradient track (switchColor 35% -> switchMuted 65%)
            LinearGradient(
                stops: [
                    .init(color: P.canopy, location: 0.35),
                    .init(color: switchMuted, location: 0.65),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: CanopySwitch.trackWidth * CanopySwitch.gradientScale, height: CanopySwitch.trackHeight)
            .offset(x: gradientOffsetX)
            .frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight, alignment: .leading)
            .clipShape(trackShape)

            // Track inset bevel/shadow (on) vs ultra-subtle 0.5pt hairline (off)
            if isOn {
                trackShape
                    .strokeBorder(Color.black.opacity(0.05), lineWidth: 1)
                    .frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight)
                trackShape
                    .stroke(Color.black.opacity(0.10), lineWidth: 1.5)
                    .blur(radius: 1.0)
                    .offset(y: 1.5)
                    .frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight)
                    .mask(trackShape.frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight))
            } else {
                trackShape
                    .strokeBorder(offBorder, lineWidth: CanopySwitch.offBorderWidth)
                    .frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight)
            }

            // Concentric 22×18pt rounded-square crisp white thumb (r = 5pt inside r = 7pt track with 2pt inset)
            thumbShape
                .fill(thumbFill)
                .frame(width: CanopySwitch.thumbWidth, height: CanopySwitch.thumbHeight)
                .shadow(color: .black.opacity(isOn ? 0.08 : 0.06), radius: 0.5, x: 0, y: 0)
                .shadow(color: .black.opacity(isOn ? 0.12 : 0.10), radius: 1, x: 0, y: 1)
                .shadow(color: .black.opacity(isOn ? 0.18 : 0.12), radius: 2.0, x: 0, y: 1.2)
                .padding(.leading, CanopySwitch.trackInset)
                .offset(x: thumbOffsetX)
        }
        .frame(width: CanopySwitch.trackWidth, height: CanopySwitch.trackHeight, alignment: .leading)
        .contentShape(trackShape)
        .opacity(isEnabled ? 1.0 : 0.5)
        .animation(motion, value: isOn)
    }
}

/// Canonical concentric rounded-square Trillion switch tinted Canopy in every window state.
struct CanopySwitch: ToggleStyle {
    static let trackWidth: CGFloat = 44
    static let trackHeight: CGFloat = 22
    static let trackCornerRadius: CGFloat = 7
    static let thumbWidth: CGFloat = 22
    static let thumbHeight: CGFloat = 18
    static let trackInset: CGFloat = 2
    static let thumbCornerRadius: CGFloat = Theme.Radius.concentricInner(outer: trackCornerRadius, inset: trackInset)
    static let gradientScale: CGFloat = 2.8
    static let offBorderWidth: CGFloat = 0.5
    static let onDuration: Double = 0.25
    static let offDuration: Double = 0.125

    static var thumbTravel: CGFloat {
        trackWidth - thumbWidth - (trackInset * 2)
    }

    static func motion(isOn: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return .timingCurve(0.26, 0.75, 0.38, 0.45, duration: isOn ? onDuration : offDuration)
    }

    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer()
            Button { configuration.isOn.toggle() } label: {
                CanopySwitchTrack(isOn: configuration.isOn)
            }
            .buttonStyle(.plain)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

struct FormHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(T.caption).foregroundStyle(P.ink3) }
}

func formatDuration(_ s: Double) -> String {
    if s < 10 { return String(format: "%.1f s", s) }
    if s < 60 { return String(format: "%.0f s", s) }
    if s < 3600 { return String(format: "%.0f min", s / 60) }
    return String(format: "%.0f h", s / 3600)
}

/// `PopoverBubbleShape` lives in `XdiveClient` so both the menu-bar popover and
/// `AgentOpenInPopover` share one seamless rounded-tip triangle silhouette.

/// Pure AppKit screen-space placement calculator for the borderless transparent
/// menu-bar `PopoverPanel` so the visual bubble stays clamped inside `visibleFrame`
/// and the top arrow caret always points straight at the `X` menu-bar icon.
struct PopoverPlacement: Equatable {
    static let shadowHorizontal: CGFloat = 0
    static let shadowTop: CGFloat = 0
    static let shadowBottom: CGFloat = 0
    static let screenEdgeMargin: CGFloat = 8

    /// Visual bubble frame in AppKit screen coordinates (origin bottom-left).
    let bubbleFrame: CGRect
    /// Transparent `NSPanel` frame including shadow-bleed padding around `bubbleFrame`.
    let panelFrame: CGRect
    /// Exact clamped horizontal arrow offset in `PopoverView`'s local coordinates (`0...bubbleFrame.width`).
    let arrowOffsetX: CGFloat

    static func compute(
        bubbleSize: CGSize,
        buttonFrame: CGRect,
        visibleFrame: CGRect,
        edgeMargin: CGFloat = screenEdgeMargin
    ) -> PopoverPlacement {
        let insetX: CGFloat = visibleFrame.width >= bubbleSize.width + edgeMargin * 2 ? edgeMargin : 0
        let rawBubbleMinX = (buttonFrame.midX - bubbleSize.width / 2).rounded()
        let minAllowedX = visibleFrame.minX + insetX
        let maxAllowedX = visibleFrame.maxX - insetX - bubbleSize.width
        let bubbleMinX: CGFloat = minAllowedX <= maxAllowedX
            ? min(max(rawBubbleMinX, minAllowedX), maxAllowedX)
            : visibleFrame.minX

        // Anchor the arrow apex right beneath the menu bar status item.
        let bubbleTopY = min(buttonFrame.minY, visibleFrame.maxY).rounded()
        let bubbleMinY = bubbleTopY - bubbleSize.height
        let bubbleFrame = CGRect(x: bubbleMinX, y: bubbleMinY, width: bubbleSize.width, height: bubbleSize.height)

        let rawArrowX = buttonFrame.midX - bubbleFrame.minX
        let arrowOffsetX = PopoverBubbleShape.clampedArrowOffsetX(rawArrowX, in: bubbleSize.width)

        let panelFrame = CGRect(
            x: bubbleFrame.minX - shadowHorizontal,
            y: bubbleFrame.minY - shadowBottom,
            width: bubbleFrame.width + shadowHorizontal * 2,
            height: bubbleFrame.height + shadowTop + shadowBottom
        )
        return PopoverPlacement(bubbleFrame: bubbleFrame, panelFrame: panelFrame, arrowOffsetX: arrowOffsetX)
    }

    /// Visual bubble bounds inside the panel's own window coordinates (origin bottom-left).
    static func bubbleFrameInPanel(panelSize: CGSize) -> CGRect {
        CGRect(
            x: shadowHorizontal,
            y: shadowBottom,
            width: max(0, panelSize.width - shadowHorizontal * 2),
            height: max(0, panelSize.height - shadowTop - shadowBottom)
        )
    }

    /// Recomputes a window frame for `proposedSize` while pinning the TOP edge (`maxY`)
    /// to `anchorTopY` (clamped inside `visibleFrame`), preventing AppKit bottom-left
    /// origin resizing from dropping the menu-bar popover downward on collapse/shrink.
    static func framePreservingTopEdge(
        currentMinX: CGFloat,
        proposedSize: CGSize,
        anchorTopY: CGFloat,
        visibleFrame: CGRect,
        edgeMargin: CGFloat = screenEdgeMargin
    ) -> CGRect {
        let clampedTopY = min(anchorTopY, visibleFrame.maxY).rounded()
        let maxHeight = max(0, clampedTopY - visibleFrame.minY)
        let height = min(max(0, proposedSize.height), maxHeight)
        let width = min(max(0, proposedSize.width), visibleFrame.width)
        let insetX: CGFloat = visibleFrame.width >= width + edgeMargin * 2 ? edgeMargin : 0
        let minAllowedX = visibleFrame.minX + insetX
        let maxAllowedX = visibleFrame.maxX - insetX - width
        let minX: CGFloat = minAllowedX <= maxAllowedX
            ? min(max(currentMinX.rounded(), minAllowedX), maxAllowedX)
            : visibleFrame.minX
        return CGRect(x: minX, y: clampedTopY - height, width: width, height: height)
    }
}
