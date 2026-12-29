import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

/// The person's hands and keys while they are in an AI's desktop. Everything they do on the picture goes to the app at that spot,
/// through the same router as every other picture, so their own pointer and the app they had in front stay as they are.
final class StepInNSView: NSView {
    /// What was done, and where on the picture (0 to 1, from its top-left corner). Keys have no spot.
    var send: ((_ kind: SurfaceInputEventKind, _ at: CGPoint?, _ more: More) -> Void)?
    /// Fired when the person presses Escape twice quickly (`<= 450ms`) to exit remote/desktop control immediately.
    var onEscapeTwice: (() -> Void)?

    struct More: Equatable {
        var button = MouseButton.left
        var clicks = 1
        var dx = 0
        var dy = 0
        var key: String?
        var text: String?
        var modifiers: [String] = []
    }

    private var lastMove: TimeInterval = 0
    private var lastEscapeAt: TimeInterval = 0
    /// Part of a line that is not scrolled yet: a trackpad sends many small steps.
    private var rest = CGPoint.zero

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Stepping in is asking to type here.
        window?.makeKey()
        window?.makeFirstResponder(self)
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    private func spot(_ event: NSEvent) -> CGPoint {
        let at = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(1, max(0, at.x / max(1, bounds.width))), y: min(1, max(0, 1 - at.y / max(1, bounds.height))))
    }

    private func mouse(_ kind: SurfaceInputEventKind, _ event: NSEvent, _ button: MouseButton = .left) {
        send?(kind, spot(event), More(button: button, clicks: max(1, event.type == .mouseMoved ? 1 : event.clickCount), modifiers: Self.modifiers(event)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouse(.mouseDown, event)
    }
    override func mouseUp(with event: NSEvent) { mouse(.mouseUp, event) }
    override func mouseDragged(with event: NSEvent) { if isTime(event) { mouse(.mouseDrag, event) } }
    override func mouseMoved(with event: NSEvent) { if isTime(event) { mouse(.mouseMove, event) } }
    override func rightMouseDown(with event: NSEvent) { mouse(.mouseDown, event, .right) }
    override func rightMouseUp(with event: NSEvent) { mouse(.mouseUp, event, .right) }

    /// Thirty moves a second are plenty, and each one asks macOS which window is there.
    private func isTime(_ event: NSEvent) -> Bool {
        guard event.timestamp - lastMove >= 1.0 / 30 else { return false }
        lastMove = event.timestamp
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 10 : 1
        rest.x += event.scrollingDeltaX / step
        rest.y += event.scrollingDeltaY / step
        let dx = Int(rest.x), dy = Int(rest.y)
        guard dx != 0 || dy != 0 else { return }
        rest.x -= CGFloat(dx)
        rest.y -= CGFloat(dy)
        send?(.scroll, spot(event), More(dx: dx, dy: dy, modifiers: Self.modifiers(event)))
    }

    override func keyDown(with event: NSEvent) { type(event) }

    /// Cmd+C and its kind belong to the app on the desktop, not to this window.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else { return false }
        type(event)
        return true
    }

    private func type(_ event: NSEvent) {
        if event.keyCode == 53 { // Escape
            let now = event.timestamp
            if now - lastEscapeAt <= 0.45, let onEscapeTwice {
                lastEscapeAt = 0
                onEscapeTwice()
                return
            }
            lastEscapeAt = now
        }
        guard let (kind, more) = Self.typed(
            code: event.keyCode, characters: event.characters ?? "", plain: event.charactersIgnoringModifiers ?? "", modifiers: Self.modifiers(event)
        ) else { return }
        send?(kind, nil, more)
    }

    /// A shortcut or a named key goes as that key. Anything else goes as the letters it makes, so every keyboard layout works.
    static func typed(code: UInt16, characters: String, plain: String, modifiers: [String]) -> (SurfaceInputEventKind, More)? {
        if let named = named[code] { return (.keyTap, More(key: named, modifiers: modifiers)) }
        if modifiers.contains("cmd") || modifiers.contains("control") {
            return plain.isEmpty ? nil : (.keyTap, More(key: plain.lowercased(), modifiers: modifiers))
        }
        return characters.isEmpty ? nil : (.text, More(text: characters))
    }

    private static let named: [UInt16: String] = {
        let names = ["return", "tab", "delete", "escape", "forwarddelete", "home", "end", "pageup", "pagedown", "left", "right", "up", "down"] + (1...12).map { "f\($0)" }
        return Dictionary(uniqueKeysWithValues: names.compactMap { name in Keys.codes[name].map { ($0, name) } })
    }()

    static func modifiers(_ event: NSEvent) -> [String] {
        let on: [(NSEvent.ModifierFlags, String)] = [(.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "control")]
        return on.filter { event.modifierFlags.contains($0.0) }.map(\.1)
    }
}

struct StepInOverlay: NSViewRepresentable {
    let send: (SurfaceInputEventKind, CGPoint?, StepInNSView.More) -> Void
    var onEscapeTwice: (() -> Void)? = nil

    func makeNSView(context: Context) -> StepInNSView {
        let view = StepInNSView(frame: .zero)
        view.send = send
        view.onEscapeTwice = onEscapeTwice
        return view
    }

    func updateNSView(_ view: StepInNSView, context: Context) {
        view.send = send
        view.onEscapeTwice = onEscapeTwice
    }
}
