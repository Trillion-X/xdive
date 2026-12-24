#if os(macOS)
import AppKit
import SwiftUI

/// First-mouse `NSHostingView` subclass adapted from MIT `notchy` (`TerminalPanel.swift`),
/// ensuring clicks on unfocused floating Mac mini-apps immediately reach SwiftUI buttons & fields
/// without requiring a throwaway activation click.
open class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    public var prefersTransparentBackground: Bool {
        didSet { applyBackingPreference() }
    }

    public init(rootView: Content, prefersTransparentBackground: Bool = true) {
        self.prefersTransparentBackground = prefersTransparentBackground
        super.init(rootView: rootView)
        applyBackingPreference()
    }

    @available(*, unavailable)
    @MainActor
    public required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @MainActor
    public required init(rootView: Content) {
        self.prefersTransparentBackground = true
        super.init(rootView: rootView)
        applyBackingPreference()
    }

    open override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    private func applyBackingPreference() {
        wantsLayer = true
        if prefersTransparentBackground {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

/// Non-activating floating `NSPanel` subclass adapted from MIT `clicky-main` (`MenuBarPanelManager.swift`)
/// and `notchy` (`TerminalPanel.swift`).
/// Accepts keyboard focus (for `TextField` / `Input` typing and `⌘X/C/V/A/Z`) and first-click
/// control activation without stealing application activation from the user's current app.
open class KeyablePanel: NSPanel {
    /// When false, the panel stays passive (never steals keyboard focus) until explicitly flipped true
    /// (e.g., when the user clicks "Reply" on a floating notification toast).
    public var allowsBecomingKey: Bool = true

    /// When false (default), the panel receives keyboard/text focus without becoming the main window
    /// or stealing activation from the foreground app.
    public var allowsBecomingMain: Bool = false

    /// When true, a click on an unfocused floating panel both makes it key AND delivers the click
    /// to SwiftUI controls on the very first press.
    public var reDispatchesFirstClickWhenInactive: Bool = true

    open override var canBecomeKey: Bool { allowsBecomingKey }
    open override var canBecomeMain: Bool { allowsBecomingMain }

    public convenience init(
        contentRect: NSRect,
        floatingLevel: NSWindow.Level = .floating,
        resizable: Bool = true,
        allowsBecomingMain: Bool = false
    ) {
        var mask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .fullSizeContentView]
        if resizable {
            mask.insert(.resizable)
        }
        self.init(
            contentRect: contentRect,
            styleMask: mask,
            backing: .buffered,
            defer: false
        )
        self.allowsBecomingMain = allowsBecomingMain
        self.isFloatingPanel = true
        self.level = floatingLevel
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.hidesOnDeactivate = false
        self.isExcludedFromWindowsMenu = true
        self.isMovableByWindowBackground = false
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    /// Mounts a SwiftUI root view inside a `ClickThroughHostingView`.
    @MainActor
    public func setClickThroughContent<Content: View>(
        _ rootView: Content,
        prefersTransparentBackground: Bool = true
    ) {
        let hosting = ClickThroughHostingView(
            rootView: rootView,
            prefersTransparentBackground: prefersTransparentBackground
        )
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        contentView = hosting
    }

    open override func sendEvent(_ event: NSEvent) {
        let wasKey = isKeyWindow
        super.sendEvent(event)
        if reDispatchesFirstClickWhenInactive && !wasKey && event.type == .leftMouseDown {
            super.sendEvent(event)
        }
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ScreenLookAccessoryEditKeys.handleKeyEquivalent(event, sender: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
#endif
