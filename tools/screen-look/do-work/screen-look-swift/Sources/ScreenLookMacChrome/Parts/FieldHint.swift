import AppKit
import SwiftUI

extension View {
    /// A field's hint as text of our own. The one macOS draws mixes with what stands behind the field, so in a sidebar or a popover
    /// nobody can read it (contrast 1.1). The field itself gets an empty prompt.
    func fieldHint(_ words: String, isEmpty: Bool, font: Font, colour: Color) -> some View {
        modifier(FieldHint(words: words, isEmpty: isEmpty, font: font, colour: colour))
    }
}

private struct FieldHint: ViewModifier {
    let words: String
    let isEmpty: Bool
    let font: Font
    let colour: Color

    @FocusState private var focused: Bool
    /// Japanese, Chinese and Korean: letters stand in the field before the text has them.
    @State private var halfTyped = false

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .accessibilityLabel(words)
            .background(alignment: .leading) {
                if isEmpty, !halfTyped {
                    Text(words).font(font).foregroundStyle(colour).lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            // One moment later: at once, macOS still names the state before.
            .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification).receive(on: DispatchQueue.main)) { told in
                halfTyped = focused && (told.object as? NSTextView)?.hasMarkedText() == true
            }
    }
}
