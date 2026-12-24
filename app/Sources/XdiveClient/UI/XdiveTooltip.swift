import ScreenLookMacChrome
import SwiftUI

public extension View {
    /// Words shown over a control while the pointer rests on it, on the shared tooltip (its numbers: mac-look/tooltip.json).
    /// `visibleTriggerLabel` is what the control already shows: words that only repeat it are not shown.
    /// `name` is what VoiceOver calls a control without words, so it is not said twice.
    func xdiveTooltip(_ label: String?, shortcut: String? = nil, visibleTriggerLabel: String? = nil, name: String? = nil) -> some View {
        modifier(XdiveTooltip(label: label, shortcut: shortcut, visibleLabel: visibleTriggerLabel, name: name))
    }
}

/// The shared tooltip, and none in a still picture.
private struct XdiveTooltip: ViewModifier {
    let label: String?
    let shortcut: String?
    let visibleLabel: String?
    let name: String?
    @Environment(\.livingAvatarStatic) private var still

    func body(content: Content) -> some View {
        content.tooltip(still ? nil : label, shortcut: shortcut, visibleLabel: visibleLabel, name: name)
    }
}
