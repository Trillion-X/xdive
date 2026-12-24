#if os(macOS)
import AppKit
import SwiftUI

/// A blurred backdrop behind a panel: an `NSVisualEffectView`. Material, blending and state are arguments. The defaults
/// are the popover's (`.popover`, `.behindWindow`, `.active`). They are not rows: they are not numbers or colours.
/// `dragsWindow`: a click on the backdrop drags its panel, for a panel that is movable by its background.
public struct VisualEffectBackdrop: NSViewRepresentable {
    public var material: NSVisualEffectView.Material
    public var blendingMode: NSVisualEffectView.BlendingMode
    public var state: NSVisualEffectView.State
    public var dragsWindow: Bool

    public init(
        material: NSVisualEffectView.Material = .popover,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        state: NSVisualEffectView.State = .active,
        dragsWindow: Bool = false
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.state = state
        self.dragsWindow = dragsWindow
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        makeBackdropView()
    }

    public func updateNSView(_ view: NSVisualEffectView, context: Context) {
        apply(to: view)
    }

    /// The view with these settings. `makeNSView` returns it; the tests read its settings.
    public func makeBackdropView() -> NSVisualEffectView {
        let view: NSVisualEffectView = dragsWindow ? WindowDraggingVisualEffectView() : NSVisualEffectView()
        apply(to: view)
        return view
    }

    private func apply(to view: NSVisualEffectView) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
    }
}

/// Takes the first click while its panel is inactive, and drags the panel from its background when the panel allows it.
final class WindowDraggingVisualEffectView: NSVisualEffectView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool {
        window?.isMovableByWindowBackground ?? false
    }

    override func mouseDown(with event: NSEvent) {
        if let window, window.isMovable, window.isMovableByWindowBackground {
            window.performDrag(with: event)
            return
        }
        super.mouseDown(with: event)
    }
}
#endif
