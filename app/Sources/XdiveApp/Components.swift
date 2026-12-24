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

/// How the AI may act. Taking over your mouse is off until you allowed it.
struct ModeSegments: View {
    @Binding var mode: InputMode
    var driveAllowed: Bool

    var body: some View {
        ScreenLookSegmentedControl(selection: $mode, options: [InputMode.background, .guide, .drive].map { one in
            let isAllowed = one != .drive || driveAllowed
            return SegmentOption(value: one, label: one.plainLabel, symbol: one.symbol,
                                 tooltip: isAllowed ? one.note : "Enable Take over in Settings first", isEnabled: isAllowed)
        })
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

/// Uniform continuous rounded-square secondary action button for `UnifiedActionRow`.
struct UnifiedRowSecondaryAction: View {
    let title: String
    var minWidth: CGFloat = 72
    var accessibilityLabelText: String? = nil
    let action: () -> Void

    var body: some View {
        // minWidth counts the button's padding, so add it back to keep the old 72pt text floor.
        ScreenLookTactileButton(
            title: title,
            variant: .secondary,
            minWidth: minWidth + 2 * ScreenLookControlMetrics.horizontalPadding,
            accessibilityLabelText: accessibilityLabelText ?? title,
            action: action
        )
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
