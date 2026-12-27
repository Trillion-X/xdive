// The see-through window over one display, and the web view inside it.
import AppKit
import WebKit

final class MomentPanel: NSPanel {
    /// Only while a game was clicked into.
    var mayBeKey = false
    var onKey: ((NSEvent) -> Void)?

    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above the menu bar and below every menu.
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        acceptsMouseMovedEvents = true
        sharingType = .readOnly
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { mayBeKey }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// The keys of a game are taken here, so the page gets each one once and the Mac does not beep.
    override func sendEvent(_ event: NSEvent) {
        // Release focus on the modifier, before macOS routes the first shortcut.
        if mayBeKey, event.type == .flagsChanged, !event.modifierFlags.isDisjoint(with: [.command, .control]) {
            onKey?(event)
        } else if mayBeKey, event.type == .keyDown || event.type == .keyUp {
            onKey?(event)
        } else {
            super.sendEvent(event)
        }
    }
}

final class StageWebView: WKWebView {
    // The panel is never the active window, and the first press on a thing must count.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
}
