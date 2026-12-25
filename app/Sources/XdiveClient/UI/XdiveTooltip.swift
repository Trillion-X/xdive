import ScreenLookMacChrome
import SwiftUI

public extension View {
    /// Words shown over a control while the pointer rests on it, on the shared tooltip (its numbers: mac-look/tooltip.json).
    /// `visibleTriggerLabel` is what the control already shows: words that only repeat it are not shown.
    /// `name` is what VoiceOver calls a control without words, so it is not said twice.
    func xdiveTooltip(_ label: String?, shortcut: String? = nil, visibleTriggerLabel: String? = nil, name: String? = nil) -> some View {
        tooltip(label, shortcut: shortcut, visibleLabel: visibleTriggerLabel, name: name)
    }
}
