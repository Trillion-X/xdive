import ScreenLookMacChrome
import SwiftUI

/// The size every xdive control shares, from the button's own rows, so one control can never outgrow its neighbours.
public enum ScreenLookControlMetrics {
    private static let button = MacLook.current.rows(IconButtonLook.self).sizes.regular
    public static let height = CGFloat(button.height)
    public static let cornerRadius = CGFloat(button.cornerRadius)
    public static let horizontalPadding = CGFloat(button.horizontalPadding)
    public static let fontSize = CGFloat(button.fontSize)
    /// Between one control and the next.
    public static let gap: CGFloat = 6
}

/// xdive's one button is the shared one: the menu bar, Settings, hover cards and viewer windows all draw it.
public typealias ScreenLookTactileButton = IconButton

public extension IconButton {
    /// Retain the action's size and name while its colour is unavailable.
    func disabledWhen(_ unavailable: Bool) -> some View {
        appearance(disabled: unavailable).disabled(unavailable)
    }

    func appearance(disabled: Bool) -> Self {
        var button = self
        if disabled {
            button.variant = .secondary
            button.tint = nil
            button.hoverTint = nil
        }
        return button
    }

    /// A button without a spoken name of its own is called by its words, or else by its tooltip.
    init(
        title: String? = nil, symbol: String? = nil, shortcut: String? = nil, variant: Variant = .secondary,
        isActive: Bool = false, isOpen: Bool = false, opensMenu: Bool = false, isBusy: Bool = false, tint: Color? = nil,
        fillsWidth: Bool = false, truncates: Bool = false, minWidth: CGFloat? = nil, tooltip: String? = nil,
        tooltipShortcut: String? = nil, accessibilityLabelText: String? = nil, action: @escaping () -> Void
    ) {
        let words = title.flatMap { $0.isEmpty ? nil : $0 }
        // A lone symbol keeps its hit area. Only controls with words need the raised face.
        let alone = words == nil && symbol != nil && variant == .subtle
        let selected = alone && (isActive || isOpen)
        let name = accessibilityLabelText ?? words ?? tooltip ?? "Button"
        self.init(name: selected ? name + ", selected" : name, symbol: symbol, title: words, shortcut: shortcut,
                  variant: variant, isActive: !alone && isActive, isOpen: !alone && isOpen, opensMenu: opensMenu, isBusy: isBusy,
                  tint: tint ?? (selected ? Theme.Palette.canopy : nil),
                  fillsWidth: fillsWidth, truncates: truncates, tooltip: tooltip, tooltipShortcut: tooltipShortcut,
                  minWidth: minWidth.map { Double($0) }, action: action)
    }
}

public extension View {
    /// Tooltip and spoken name in one, for a control whose icon has no words beside it.
    func iconTooltip(_ text: String, shortcut: String? = nil) -> some View {
        xdiveTooltip(text, shortcut: shortcut, name: text).accessibilityLabel(text)
    }
}
