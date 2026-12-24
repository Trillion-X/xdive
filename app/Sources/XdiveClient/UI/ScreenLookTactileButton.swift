import SwiftUI
import ScreenLookMacChrome

/// Geometry every xdive button shares, so one control can never outgrow its neighbours.
public enum ScreenLookControlMetrics {
    public static let height: CGFloat = 28
    public static let cornerRadius: CGFloat = Theme.Radius.button
    public static let horizontalPadding: CGFloat = 10
    public static let gap: CGFloat = 6
    public static let fontSize: CGFloat = 12
}

/// The one xdive button: menu bar, Settings, hover cards, onboarding and viewer windows all draw this.
/// Icon-only, text, or both. Callers choose a variant and a state, never a size, corner, font or fill.
public struct ScreenLookTactileButton: View {
    public enum Variant: Sendable {
        /// The one main action of a surface (red).
        case primary
        /// A standalone action in Settings, a sheet or a form (raised).
        case secondary
        /// Toolbars, cards, composers, rows and every close or dismiss X (flat, raised only while on or open).
        case subtle
        /// Removes or deletes something (raised, turns red on hover).
        case destructive
    }

    var title: String?
    var symbol: String?
    var shortcut: String?
    var variant: Variant
    var isActive: Bool
    var isOpen: Bool
    var opensMenu: Bool
    var isBusy: Bool
    var tint: Color?
    var fillsWidth: Bool
    var truncates: Bool
    var minWidth: CGFloat?
    var tooltip: String?
    var tooltipShortcut: String?
    var accessibilityLabelText: String?
    let action: () -> Void

    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    /// - Parameters:
    ///   - isActive: The thing it controls is on or chosen.
    ///   - isOpen: The panel or menu it opens is showing.
    ///   - opensMenu: Draws the trailing chevron.
    ///   - isBusy: Its work is running: a spinner takes the icon's place and presses are ignored.
    ///   - tint: Overrides the icon colour for live status only.
    ///   - truncates: Lets a long title shorten instead of holding its full width.
    ///   - tooltip: Shown on hover, and read aloud when there is no title.
    public init(
        title: String? = nil,
        symbol: String? = nil,
        shortcut: String? = nil,
        variant: Variant = .secondary,
        isActive: Bool = false,
        isOpen: Bool = false,
        opensMenu: Bool = false,
        isBusy: Bool = false,
        tint: Color? = nil,
        fillsWidth: Bool = false,
        truncates: Bool = false,
        minWidth: CGFloat? = nil,
        tooltip: String? = nil,
        tooltipShortcut: String? = nil,
        accessibilityLabelText: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title.flatMap { $0.isEmpty ? nil : $0 }
        self.symbol = symbol
        self.shortcut = shortcut.flatMap { $0.isEmpty ? nil : $0 }
        self.variant = variant
        self.isActive = isActive
        self.isOpen = isOpen
        self.opensMenu = opensMenu
        self.isBusy = isBusy
        self.tint = tint
        self.fillsWidth = fillsWidth
        self.truncates = truncates
        self.minWidth = minWidth
        self.tooltip = tooltip
        self.tooltipShortcut = tooltipShortcut
        self.accessibilityLabelText = accessibilityLabelText
        self.action = action
    }

    private var raised: Bool { isActive || isOpen }

    private var ink: Color {
        if variant == .primary { return Theme.Palette.buttonPrimaryText }
        if variant == .destructive && hovered { return Theme.Palette.cutaway }
        return variant != .subtle || hovered || raised ? Theme.Palette.ink : Theme.Palette.ink2
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else if let symbol {
                    Image(systemName: symbol)
                        .foregroundStyle(tint ?? (isActive && variant != .primary ? Theme.Palette.canopy : ink))
                }
                if let title {
                    Text(title)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: !truncates && !fillsWidth, vertical: false)
                }
                if let shortcut {
                    Text(shortcut)
                        .font(Theme.Typography.mono)
                        .foregroundStyle(Theme.Palette.ink3)
                        .lineLimit(1)
                        .fixedSize()
                }
                if opensMenu {
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Theme.Palette.ink3)
                }
            }
            .font(.system(size: ScreenLookControlMetrics.fontSize, weight: .medium))
            .foregroundStyle(ink)
            .padding(.horizontal, title == nil ? 0 : ScreenLookControlMetrics.horizontalPadding)
            .frame(minWidth: minWidth ?? ScreenLookControlMetrics.height)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .frame(height: ScreenLookControlMetrics.height)
            .background { face }
            .contentShape(RoundedRectangle(cornerRadius: ScreenLookControlMetrics.cornerRadius, style: .continuous))
        }
        .buttonStyle(TactilePressStyle(isIcon: title == nil))
        .fixedSize(horizontal: !truncates && !fillsWidth, vertical: false)
        .disabled(isBusy)
        .opacity(isEnabled ? 1 : 0.48)
        .onHover { hovered = $0 }
        .modifier(OptionalTooltip(text: tooltip, shortcut: tooltipShortcut, visibleLabel: title))
        .accessibilityLabel(accessibilityLabelText ?? title ?? tooltip ?? "Button")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    @ViewBuilder
    private var face: some View {
        let radius = ScreenLookControlMetrics.cornerRadius
        switch variant {
        case .primary:
            TactileButtonFace(primary: true, cornerRadius: radius)
        case .secondary, .destructive:
            TactileButtonFace(cornerRadius: radius)
        case .subtle:
            GlassSurfaceBackground(elevated: raised, hovered: hovered && isEnabled, cornerRadius: radius)
        }
    }

    private struct OptionalTooltip: ViewModifier {
        let text: String?
        let shortcut: String?
        let visibleLabel: String?

        func body(content: Content) -> some View {
            if let text, !text.isEmpty {
                content.xdiveTooltip(text, shortcut: shortcut, visibleTriggerLabel: visibleLabel)
            } else {
                content
            }
        }
    }
}

public extension View {
    /// Tooltip and spoken name in one, for a control whose icon has no words beside it.
    func iconTooltip(_ text: String, shortcut: String? = nil) -> some View {
        xdiveTooltip(text, shortcut: shortcut).accessibilityLabel(text)
    }
}
