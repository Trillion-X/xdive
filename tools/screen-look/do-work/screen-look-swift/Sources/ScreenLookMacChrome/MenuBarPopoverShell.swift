import AppKit
import SwiftUI

public enum ScreenLookResizeEdge: Equatable, Sendable {
    case left, right, bottom, bottomLeft, bottomRight
    public var affectsWidth: Bool { self == .left || self == .right || self == .bottomLeft || self == .bottomRight }
    public var affectsHeight: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }
}

/// Pure, unit-tested geometry math for menu-bar popover docking, tear-off undock (`22pt`),
/// snap-to-redock (`42pt` radius / top band), and screen clamping.
public enum ScreenLookDockMath {
    public static let tearOffThreshold: CGFloat = 22
    public static let redockSnapRadius: CGFloat = 42
    public static let redockTopBandHeight: CGFloat = 22
    public static let redockHorizontalTolerance: CGFloat = 120

    public static func shouldTearOff(dragDistance: CGFloat, threshold: CGFloat = tearOffThreshold) -> Bool {
        dragDistance >= threshold
    }

    public static func shouldSnapToRedock(
        panelFrame: CGRect,
        buttonFrame: CGRect?,
        visibleFrame: CGRect,
        radius: CGFloat = redockSnapRadius
    ) -> Bool {
        guard let btn = buttonFrame else { return false }
        let dist = hypot(panelFrame.midX - btn.midX, panelFrame.maxY - btn.minY)
        if dist <= radius { return true }
        let nearTop = abs(panelFrame.maxY - min(btn.minY, visibleFrame.maxY)) <= redockTopBandHeight
        let nearX = abs(panelFrame.midX - btn.midX) <= redockHorizontalTolerance
        return nearTop && nearX
    }

    public static func clampedFrame(_ rect: CGRect, to visible: CGRect, margin: CGFloat = 8) -> CGRect {
        let w = min(rect.width, visible.width - margin * 2)
        let h = min(rect.height, visible.height - margin * 2)
        let minX = visible.minX + margin
        let maxX = max(minX, visible.maxX - margin - w)
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - h)
        return CGRect(
            x: min(max(rect.origin.x, minX), maxX).rounded(),
            y: min(max(rect.origin.y, minY), maxY).rounded(),
            width: w.rounded(),
            height: h.rounded()
        )
    }

    public static func computeDockedFrame(
        size: CGSize,
        buttonFrame: CGRect,
        visibleFrame: CGRect,
        minSize: CGSize = CGSize(width: 316, height: 260),
        maxWidth: CGFloat = 640
    ) -> (frame: CGRect, arrowOffsetX: CGFloat) {
        let w = min(max(minSize.width, size.width), min(maxWidth, visibleFrame.width - 16))
        let h = min(max(minSize.height, size.height), visibleFrame.height - 16)
        let desiredX = buttonFrame.midX - w / 2
        let minX = visibleFrame.minX + 8
        let maxX = max(minX, visibleFrame.maxX - 8 - w)
        let clampedX = min(max(desiredX, minX), maxX).rounded()
        let topY = min(buttonFrame.minY, visibleFrame.maxY)
        let clampedY = max(visibleFrame.minY + 8, topY - h).rounded()
        let frame = CGRect(x: clampedX, y: clampedY, width: w.rounded(), height: h.rounded())
        let arrowX = buttonFrame.midX - frame.minX
        return (frame, arrowX)
    }
}

/// Shared observable state bridging a macOS Menu-Bar `NSPanel` and SwiftUI popover content.
@MainActor
public final class ScreenLookPopoverAnchorState: ObservableObject {
    @Published public var isFloating: Bool
    @Published public var arrowOffsetX: CGFloat?
    @Published public var isNearRedockZone: Bool

    public var onToggleDock: (() -> Void)?
    public var onHeaderDragChanged: ((CGPoint) -> Void)?
    public var onHeaderDragEnded: (() -> Void)?
    public var onResizeChanged: ((ScreenLookResizeEdge, CGPoint) -> Void)?
    public var onResizeEnded: (() -> Void)?

    public init(isFloating: Bool = false, arrowOffsetX: CGFloat? = nil, isNearRedockZone: Bool = false) {
        self.isFloating = isFloating
        self.arrowOffsetX = arrowOffsetX
        self.isNearRedockZone = isNearRedockZone
    }
}

/// First-mouse AppKit drag handle placed over non-interactive header / top-strip regions:
/// - When floating: initiates native WindowServer `performDrag(with:)` on first click.
/// - When docked: runs an AppKit `trackEvents` loop so tearing off past the 22pt threshold
///   never cancels when SwiftUI collapses the top triangle caret.
public final class ScreenLookPopoverDragHandleNSView: NSView {
    public var isFloating: Bool = false
    public var onDragChanged: ((CGPoint) -> Void)?
    public var onDragEnded: (() -> Void)?

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if isFloating && window.isMovable {
            window.performDrag(with: event)
            onDragEnded?()
            return
        }
        guard let onDragChanged else {
            super.mouseDown(with: event)
            return
        }
        let startScreenPoint = NSEvent.mouseLocation
        var started = false
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            switch nextEvent.type {
            case .leftMouseDragged:
                let current = NSEvent.mouseLocation
                if !started {
                    let dist = hypot(current.x - startScreenPoint.x, current.y - startScreenPoint.y)
                    if dist >= 3 {
                        started = true
                        onDragChanged(startScreenPoint)
                    }
                }
                if started {
                    onDragChanged(current)
                }
            case .leftMouseUp:
                if started {
                    self.onDragEnded?()
                }
                stop.pointee = true
            default:
                break
            }
        }
    }
}

public struct ScreenLookPopoverDragHandle: NSViewRepresentable {
    public let isFloating: Bool
    public let onDragChanged: ((CGPoint) -> Void)?
    public let onDragEnded: (() -> Void)?

    public init(isFloating: Bool, onDragChanged: ((CGPoint) -> Void)?, onDragEnded: (() -> Void)?) {
        self.isFloating = isFloating
        self.onDragChanged = onDragChanged
        self.onDragEnded = onDragEnded
    }

    public func makeNSView(context: Context) -> ScreenLookPopoverDragHandleNSView {
        let v = ScreenLookPopoverDragHandleNSView(frame: .zero)
        v.isFloating = isFloating
        v.onDragChanged = onDragChanged
        v.onDragEnded = onDragEnded
        return v
    }

    public func updateNSView(_ nsView: ScreenLookPopoverDragHandleNSView, context: Context) {
        nsView.isFloating = isFloating
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
    }
}

public final class ScreenLookPopoverResizeHandleNSView: NSView {
    public var edge: ScreenLookResizeEdge = .bottomRight
    public var onResizeChanged: ((ScreenLookResizeEdge, CGPoint) -> Void)?
    public var onResizeEnded: (() -> Void)?

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func resetCursorRects() {
        super.resetCursorRects()
        let cursor: NSCursor
        switch edge {
        case .left, .right: cursor = .resizeLeftRight
        case .bottom: cursor = .resizeUpDown
        case .bottomLeft, .bottomRight: cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    public override func mouseDown(with event: NSEvent) {
        guard let window, let onResizeChanged else {
            super.mouseDown(with: event)
            return
        }
        onResizeChanged(edge, NSEvent.mouseLocation)
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: NSEvent.foreverDuration,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            switch nextEvent.type {
            case .leftMouseDragged:
                onResizeChanged(self.edge, NSEvent.mouseLocation)
            case .leftMouseUp:
                self.onResizeEnded?()
                stop.pointee = true
            default:
                break
            }
        }
    }
}

public struct ScreenLookPopoverResizeHandle: NSViewRepresentable {
    public let edge: ScreenLookResizeEdge
    public let onResizeChanged: ((ScreenLookResizeEdge, CGPoint) -> Void)?
    public let onResizeEnded: (() -> Void)?

    public init(
        edge: ScreenLookResizeEdge,
        onResizeChanged: ((ScreenLookResizeEdge, CGPoint) -> Void)?,
        onResizeEnded: (() -> Void)?
    ) {
        self.edge = edge
        self.onResizeChanged = onResizeChanged
        self.onResizeEnded = onResizeEnded
    }

    public func makeNSView(context: Context) -> ScreenLookPopoverResizeHandleNSView {
        let v = ScreenLookPopoverResizeHandleNSView(frame: .zero)
        v.edge = edge
        v.onResizeChanged = onResizeChanged
        v.onResizeEnded = onResizeEnded
        return v
    }

    public func updateNSView(_ nsView: ScreenLookPopoverResizeHandleNSView, context: Context) {
        nsView.edge = edge
        nsView.onResizeChanged = onResizeChanged
        nsView.onResizeEnded = onResizeEnded
    }
}

/// Restores BOTH macOS `⌘X/C/V/A/Z/⇧Z` AND Windows-muscle-memory `⌃X/C/V/A/Z` clipboard & undo/redo
/// inside any non-activating accessory `NSPanel`.
public enum ScreenLookAccessoryEditKeys {
    @MainActor
    public static func handleKeyEquivalent(_ event: NSEvent, sender: Any?) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isCmdOnly = mods == .command
        let isCmdShift = mods == [.command, .shift]
        let isCtrlOnly = mods == .control
        guard let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else {
            return false
        }
        if isCmdOnly || isCtrlOnly {
            switch chars {
            case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: sender)
            case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
            case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
            case "a": return NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: sender)
            case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: sender)
            default: return false
            }
        }
        if isCmdShift && chars == "z" {
            return NSApp.sendAction(Selector(("redo:")), to: nil, from: sender)
        }
        return false
    }
}
