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
        let trackShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let segmentRadius: CGFloat = Theme.Radius.button - 2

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
        .padding(2)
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

/// Canonical divider-free Liquid Glass card container for stacked `UnifiedActionRow` lists
/// (shared by Settings > Profiles and Onboarding > Pick your agent).
struct UnifiedActionCard<Content: View>: View {
    var spacing: CGFloat = 4
    var showBorder: Bool = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(spacing: spacing) {
            content()
        }
        .padding(6)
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
        let tileShape = RoundedRectangle(cornerRadius: round(tileSize * 0.27), style: .continuous)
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
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                .fill(hoverHighlight && hovered ? P.glassHover : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous))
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
    static let thumbCornerRadius: CGFloat = 5
    static let trackInset: CGFloat = 2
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

/// Unified popover silhouette: continuous rounded rectangle (`cornerRadius: 18`)
/// seamlessly joined to a smooth Apple-curve rounded top arrow caret (`arrowHeight: 10`,
/// `arrowWidth: 24`, rounded `3pt` apex, concave fillets at the base).
///
/// Using one `InsettableShape` for the glass fill, prism refraction, specular border,
/// and drop shadow guarantees gradients flow unbroken all the way into the triangle tip.
struct PopoverBubbleShape: InsettableShape {
    static let defaultCornerRadius: CGFloat = 18
    static let defaultArrowWidth: CGFloat = 24
    static let defaultArrowHeight: CGFloat = 10
    static let defaultApexRadius: CGFloat = 3
    static let defaultBaseFilletRadius: CGFloat = 5

    var cornerRadius: CGFloat = defaultCornerRadius
    var arrowWidth: CGFloat = defaultArrowWidth
    var arrowHeight: CGFloat = defaultArrowHeight
    /// Horizontal center of the top arrow caret in local coordinates (`0...rect.width`).
    /// `nil` centers the arrow at `rect.midX`. Clamped safely inside the corner radii.
    var arrowOffsetX: CGFloat? = nil
    var apexRadius: CGFloat = defaultApexRadius
    var baseFilletRadius: CGFloat = defaultBaseFilletRadius
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> PopoverBubbleShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    /// Clamps a requested arrow X center so the arrow base and concave fillets
    /// always sit cleanly on the flat top edge between the left and right corners.
    static func clampedArrowOffsetX(
        _ proposed: CGFloat?,
        in width: CGFloat,
        cornerRadius: CGFloat = defaultCornerRadius,
        arrowWidth: CGFloat = defaultArrowWidth,
        baseFilletRadius: CGFloat = defaultBaseFilletRadius
    ) -> CGFloat {
        let halfFootprint = arrowWidth / 2 + baseFilletRadius
        let minX = cornerRadius + halfFootprint
        let maxX = width - cornerRadius - halfFootprint
        guard minX <= maxX else { return width / 2 }
        let target = proposed ?? (width / 2)
        return min(max(target, minX), maxX)
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let inset = max(0, insetAmount)
        let r = rect.insetBy(dx: inset, dy: inset)
        guard r.width > 0, r.height > 0 else { return Path() }

        let effCR = max(0, cornerRadius - inset)
        guard arrowHeight > 0, arrowWidth > 0 else {
            return RoundedRectangle(cornerRadius: min(effCR, min(r.width, r.height) / 2), style: .continuous)
                .path(in: r)
        }

        let ah = min(arrowHeight, r.height * 0.45)
        let bodyTop = r.minY + ah
        let bodyHeight = max(0, r.maxY - bodyTop)
        let cr = max(0, min(effCR, min(r.width / 2, bodyHeight / 2)))
        let halfW = min(arrowWidth / 2, max(1, (r.width - cr * 2) / 2))
        let baseFillet = min(baseFilletRadius, max(0, (r.width - cr * 2 - halfW * 2) / 2))

        let localArrowX = Self.clampedArrowOffsetX(
            arrowOffsetX,
            in: rect.width,
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            baseFilletRadius: baseFilletRadius
        )
        let minAllowedX = r.minX + cr + halfW + baseFillet
        let maxAllowedX = r.maxX - cr - halfW - baseFillet
        let ax = minAllowedX <= maxAllowedX
            ? min(max(rect.minX + localArrowX, minAllowedX), maxAllowedX)
            : r.midX

        // Solve exact tangent flanks from (ax ± halfW, bodyTop) to the apex circle
        // centered at (ax, r.minY + apexR) so the rounded apex peaks at EXACTLY y = r.minY.
        let apexR = min(max(0.5, apexRadius), ah * 0.45, halfW * 0.45)
        let dyCenter = ah - apexR
        let distCenter = hypot(halfW, dyCenter)
        let yVirtual: CGFloat
        if distCenter > apexR + 0.01 {
            let phi = atan2(dyCenter, halfW)
            let beta = asin(min(1, apexR / distCenter))
            let theta = phi + beta
            yVirtual = bodyTop - halfW * tan(theta)
        } else {
            yVirtual = r.minY
        }

        var path = Path()
        path.move(to: CGPoint(x: r.minX + cr, y: bodyTop))

        // Left concave base fillet -> left flank -> rounded 3pt apex -> right flank -> right concave base fillet
        path.addArc(
            tangent1End: CGPoint(x: ax - halfW, y: bodyTop),
            tangent2End: CGPoint(x: ax, y: yVirtual),
            radius: baseFillet
        )
        path.addArc(
            tangent1End: CGPoint(x: ax, y: yVirtual),
            tangent2End: CGPoint(x: ax + halfW, y: bodyTop),
            radius: apexR
        )
        path.addArc(
            tangent1End: CGPoint(x: ax + halfW, y: bodyTop),
            tangent2End: CGPoint(x: r.maxX - cr, y: bodyTop),
            radius: baseFillet
        )

        // Four rounded body corners
        path.addArc(
            tangent1End: CGPoint(x: r.maxX, y: bodyTop),
            tangent2End: CGPoint(x: r.maxX, y: r.maxY - cr),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.maxX, y: r.maxY),
            tangent2End: CGPoint(x: r.minX + cr, y: r.maxY),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.minX, y: r.maxY),
            tangent2End: CGPoint(x: r.minX, y: bodyTop + cr),
            radius: cr
        )
        path.addArc(
            tangent1End: CGPoint(x: r.minX, y: bodyTop),
            tangent2End: CGPoint(x: r.minX + cr, y: bodyTop),
            radius: cr
        )
        path.closeSubpath()
        return path
    }
}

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
}
