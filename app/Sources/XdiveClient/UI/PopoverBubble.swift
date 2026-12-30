import AppKit
import ScreenLookMacChrome
import SwiftUI

public extension View {
    /// A panel and its triangle as one thing: one fill and one edge run around both, and the window's own shadow follows
    /// the same outline. Every xdive popover that draws a triangle is drawn here, so they cannot drift apart.
    /// `light` lies on the fill and `beneath` under it. Static renders omit the AppKit drag view.
    func popoverBubble<Light: View, Beneath: View>(
        _ shape: PopoverBubbleShape,
        edge: Color? = nil,
        blurs: Bool = true,
        @ViewBuilder light: () -> Light = { EmptyView() },
        @ViewBuilder beneath: () -> Beneath = { EmptyView() }
    ) -> some View {
        modifier(PopoverBubble(shape: shape, edge: edge, isDraggable: blurs, light: light(), beneath: beneath()))
    }
}

public extension ScreenLookHoverPopoverGroup {
    /// The shared hover behaviour, with its panels drawn as the menu is.
    static func xdive() -> ScreenLookHoverPopoverGroup {
        let group = ScreenLookHoverPopoverGroup()
        group.surface = { content, shape in AnyView(content.popoverBubble(shape)) }
        // What an AI clicks through xdive never works xdive's own popovers.
        group.ignoresEvent = { OverlayPanel.dropsInjected($0.type, $0.cgEvent) }
        return group
    }
}

private struct PopoverBubble<Light: View, Beneath: View>: ViewModifier {
    let shape: PopoverBubbleShape
    /// A heavier edge in this colour, to say something about the whole panel.
    let edge: Color?
    let isDraggable: Bool
    let light: Light
    let beneath: Beneath

    func body(content: Content) -> some View {
        content
            .background {
                ZStack(alignment: .top) {
                    Theme.Palette.surface.allowsHitTesting(false)
                    if isDraggable { PopoverBackdrop() }
                    light
                }
            }
            .background(alignment: .top) { beneath }
            .clipShape(shape)
            .overlay {
                if let edge {
                    shape
                        .strokeBorder(edge, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }

}

/// Delivers first mouse and lets the empty background move a detached panel.
public final class DraggablePopoverBackgroundView: NSView {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override var mouseDownCanMoveWindow: Bool {
        window?.isMovableByWindowBackground ?? false
    }

    public override func mouseDown(with event: NSEvent) {
        if let window, window.isMovable, window.isMovableByWindowBackground {
            window.performDrag(with: event)
            return
        }
        super.mouseDown(with: event)
    }
}

public typealias DraggablePopoverVisualEffectView = DraggablePopoverBackgroundView

private struct PopoverBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> DraggablePopoverBackgroundView {
        DraggablePopoverBackgroundView()
    }

    func updateNSView(_ nsView: DraggablePopoverBackgroundView, context: Context) {}
}
