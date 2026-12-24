import AppKit
import SwiftUI

/// The panel that holds a message stack. Rows: `read-data/mac-look/panel.json`.
public struct PanelLook: LookRows {
    public static var key: String { "panel" }

    /// Clear space around the card inside the panel. Presses there pass through to the app underneath.
    public var shadowPad: Double

    public init(shadowPad: Double) {
        self.shadowPad = shadowPad
    }
}

/// Shows a message stack in a floating panel. It uses `ScreenLookToastPanel` (a passive panel that never takes focus
/// unless a reply box opens) and `ScreenLookToastHostingView` (presses in the clear margin pass through). It adds the
/// two things the apps need on top: the panel is sized to its card plus the rows' margin, and the reply box can take and
/// give back the keyboard through `setInteractive(_:)`. The caller places the card; this only puts the panel around it.
@MainActor
public final class PanelToastHost {
    public let panel: ScreenLookToastPanel
    private let hosting: ScreenLookToastHostingView<AnyView>
    private let look: MacLook

    /// Escape pressed while the panel is up.
    public var onEscape: (() -> Void)? {
        get { panel.onEscapePressed }
        set { panel.onEscapePressed = newValue }
    }

    /// Command-Z while the panel is up. Return true when the app took it.
    public var onUndoShortcut: (() -> Bool)? {
        get { panel.onUndoShortcut }
        set { panel.onUndoShortcut = newValue }
    }

    public init(look: MacLook = .current) {
        self.look = look
        panel = ScreenLookToastPanel(contentRect: .zero)
        hosting = ScreenLookToastHostingView(rootView: AnyView(EmptyView()))
        panel.contentView = hosting
    }

    /// Shows `root` with its card at `cardFrame`, in screen coordinates. The panel grows the frame by the shadow pad on every side.
    public func show<Root: View>(_ root: Root, cardFrame: CGRect) {
        let pad = CGFloat(look.rows(PanelLook.self).shadowPad)
        hosting.rootView = AnyView(root.environment(\.macLook, look))
        panel.setFrame(cardFrame.insetBy(dx: -pad, dy: -pad).integral, display: true)
        hosting.activeContentRectInSwiftUI = CGRect(x: pad, y: pad, width: cardFrame.width, height: cardFrame.height)
        panel.orderFrontRegardless()
    }

    public func hide() {
        panel.orderOut(nil)
    }

    /// True: the panel takes the keyboard, so a reply box can be typed in. False: it gives the keyboard back to the app it came from.
    public func setInteractive(_ open: Bool) {
        if open {
            panel.elevateKeyForInteractiveInput()
        } else {
            panel.releaseKeyAndRestorePreviousApp()
        }
    }
}
