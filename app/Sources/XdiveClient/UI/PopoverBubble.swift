import AppKit
import ScreenLookMacChrome
import SwiftUI

public extension View {
    /// A panel and its triangle as one thing: one fill and one edge run around both, and the window's own shadow follows
    /// the same outline. Every xdive popover that draws a triangle is drawn here, so they cannot drift apart.
    /// `light` lies on the fill and `beneath` under it. `blurs` is off where there is no window to blur through.
    func popoverBubble<Light: View, Beneath: View>(
        _ shape: PopoverBubbleShape,
        edge: Color? = nil,
        blurs: Bool = true,
        @ViewBuilder light: () -> Light = { EmptyView() },
        @ViewBuilder beneath: () -> Beneath = { EmptyView() }
    ) -> some View {
        modifier(PopoverBubble(shape: shape, edge: edge, blurs: blurs, light: light(), beneath: beneath()))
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
    let blurs: Bool
    let light: Light
    let beneath: Beneath

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background {
                ZStack(alignment: .top) {
                    backing
                    light
                }
            }
            .background(alignment: .top) { beneath }
            .clipShape(shape)
            .overlay(
                shape
                    .inset(by: 0.75)
                    .strokeBorder(rim, lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .overlay(
                shape
                    .strokeBorder(edge ?? Theme.Palette.glassBorder, lineWidth: edge == nil ? 0.75 : 1.5)
                    .allowsHitTesting(false)
            )
    }

    /// One fill from the tip of the triangle to the bottom edge, with a soft top-to-bottom depth and no inner seam.
    @ViewBuilder
    private var backing: some View {
        if Theme.Accessibility.reduceTransparency || Theme.Accessibility.increaseContrast {
            Theme.Palette.surface
        } else {
            ZStack {
                if blurs {
                    PopoverBackdrop()
                }
                Theme.Palette.popoverGlassBacking
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.05), Color.white.opacity(0.015), Color.clear]
                        : [Color.white.opacity(0.45), Color.white.opacity(0.12), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    /// A catchlight along the top edge that follows the outline into the tip of the triangle and fades out.
    private var rim: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Theme.Palette.glassRim.opacity(colorScheme == .dark ? 0.55 : 0.85), location: 0.0),
                .init(color: Theme.Palette.glassRim.opacity(colorScheme == .dark ? 0.18 : 0.35), location: 0.18),
                .init(color: Color.clear, location: 0.42),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// `NSVisualEffectView` subclass that guarantees first-mouse delivery inside borderless
/// non-activating panels and cooperates with `isMovableByWindowBackground` so
/// grabbing any non-interactive margin or card background moves the floating panel.
public final class DraggablePopoverVisualEffectView: NSVisualEffectView {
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

private struct PopoverBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> DraggablePopoverVisualEffectView {
        let v = DraggablePopoverVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: DraggablePopoverVisualEffectView, context: Context) {
        nsView.material = .popover
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}
