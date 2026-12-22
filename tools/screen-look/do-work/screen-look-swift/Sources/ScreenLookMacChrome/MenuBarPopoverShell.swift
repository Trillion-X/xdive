import AppKit
import SwiftUI

public enum ScreenLookResizeEdge: Equatable, Sendable {
    case left, right, bottom, bottomLeft, bottomRight
    public var affectsWidth: Bool { self == .left || self == .right || self == .bottomLeft || self == .bottomRight }
    public var affectsHeight: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }
}

/// Pure result returned by `ScreenLookDockMath.topPinnedFrame(...)`.
/// Guarantees `frame.maxY <= visibleFrame.maxY` and `frame.minY >= visibleFrame.minY + edgeMargin`.
public struct TopPinnedFrameResult: Equatable, Sendable {
    public let frame: CGRect
    public let arrowOffsetX: CGFloat?
    public let clampedHeight: CGFloat

    public init(frame: CGRect, arrowOffsetX: CGFloat?, clampedHeight: CGFloat) {
        self.frame = frame
        self.arrowOffsetX = arrowOffsetX
        self.clampedHeight = clampedHeight
    }
}

/// Pure, unit-tested geometry math for menu-bar popover docking, tear-off undock (`22pt`),
/// snap-to-redock (`42pt` radius / top band), top-pinned resizing, and screen clamping.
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

    /// Single mathematical source of truth for BOTH docked and floating popover frames.
    /// Invariants:
    /// - `frame.maxY <= visibleFrame.maxY` ALWAYS
    /// - When docked (`!isFloating`, `buttonFrame != nil`), `frame.maxY == min(buttonFrame.minY, visibleFrame.maxY).rounded(.down)`
    /// - `frame.minY >= visibleFrame.minY + edgeMargin` ALWAYS (assuming `visibleFrame.height >= edgeMargin + 1`)
    public static func topPinnedFrame(
        currentFrame: CGRect,
        targetBubbleSize: CGSize,
        buttonFrame: CGRect?,
        visibleFrame: CGRect,
        isFloating: Bool,
        minSize: CGSize = CGSize(width: 316, height: 260),
        maxWidth: CGFloat = 640,
        edgeMargin: CGFloat = 8
    ) -> TopPinnedFrameResult {
        let maxW = min(maxWidth, max(minSize.width, (visibleFrame.width - edgeMargin * 2).rounded(.down)))
        let w = min(max(minSize.width, ceil(targetBubbleSize.width)), maxW).rounded(.down)

        let minAllowedY = (visibleFrame.minY + edgeMargin).rounded(.up)
        let maxAllowedTopY = visibleFrame.maxY.rounded(.down)

        var anchorTopY: CGFloat = {
            if !isFloating, let btn = buttonFrame {
                return min(btn.minY, visibleFrame.maxY).rounded(.down)
            }
            return min(currentFrame.maxY, visibleFrame.maxY).rounded(.down)
        }()

        let effectiveMinH = ceil(minSize.height)
        if isFloating && (anchorTopY - effectiveMinH) < minAllowedY {
            anchorTopY = min(maxAllowedTopY, minAllowedY + effectiveMinH)
        }

        let availableHeight = max(1, (anchorTopY - minAllowedY).rounded(.down))
        let clampedMinH = min(effectiveMinH, availableHeight)
        let h = min(max(clampedMinH, ceil(targetBubbleSize.height)), availableHeight).rounded(.down)
        let originY = anchorTopY - h

        let minX = (visibleFrame.minX + edgeMargin).rounded(.up)
        let maxX = max(minX, (visibleFrame.maxX - edgeMargin - w).rounded(.down))
        let desiredX: CGFloat = (!isFloating && buttonFrame != nil)
            ? (buttonFrame!.midX - w / 2).rounded()
            : currentFrame.minX.rounded()
        let originX = min(max(desiredX, minX), maxX).rounded()

        let frame = CGRect(x: originX, y: originY, width: w, height: h)
        let arrowX = (!isFloating && buttonFrame != nil) ? (buttonFrame!.midX - frame.minX) : nil
        return TopPinnedFrameResult(frame: frame, arrowOffsetX: arrowX, clampedHeight: h)
    }

    public static func computeDockedFrame(
        size: CGSize,
        buttonFrame: CGRect,
        visibleFrame: CGRect,
        minSize: CGSize = CGSize(width: 316, height: 260),
        maxWidth: CGFloat = 640
    ) -> (frame: CGRect, arrowOffsetX: CGFloat) {
        let result = topPinnedFrame(
            currentFrame: .zero,
            targetBubbleSize: size,
            buttonFrame: buttonFrame,
            visibleFrame: visibleFrame,
            isFloating: false,
            minSize: minSize,
            maxWidth: maxWidth,
            edgeMargin: 8
        )
        return (result.frame, result.arrowOffsetX ?? (buttonFrame.midX - result.frame.minX))
    }
}

/// Top-pinned `KeyablePanel` subclass that overrides ALL FIVE AppKit frame entry points so macOS
/// Auto Layout, Space switches, screen wakes, and SwiftUI layout passes can NEVER drift `maxY`
/// upward or grow/shrink from the bottom-left origin.
open class ScreenLookTopPinnedPanel: KeyablePanel {
    /// Optional single-writer frame adjuster (e.g. delegating to `ScreenLookDockMath.topPinnedFrame`)
    /// invoked on every AppKit frame mutation when `!isUserDraggingWindow`.
    public var topPinnedFrameAdjuster: ((NSRect) -> NSRect)?

    /// Set to `true` while the user is actively dragging the floating window so drag origin changes
    /// are not snapped back by `topPinnedFrameAdjuster`.
    public var isUserDraggingWindow: Bool = false

    private var isApplyingTopPinnedAdjustment: Bool = false

    open override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if !isApplyingTopPinnedAdjustment, !isUserDraggingWindow,
           let adjuster = topPinnedFrameAdjuster {
            return adjuster(frameRect)
        }
        var constrained = super.constrainFrameRect(frameRect, to: screen)
        if !isUserDraggingWindow,
           let visible = (screen ?? self.screen ?? NSScreen.main)?.visibleFrame,
           constrained.maxY > visible.maxY {
            constrained.origin.y = (visible.maxY - constrained.height).rounded(.down)
        }
        return constrained
    }

    open override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        if !isApplyingTopPinnedAdjustment, !isUserDraggingWindow,
           let adjuster = topPinnedFrameAdjuster {
            let adjusted = adjuster(frameRect)
            isApplyingTopPinnedAdjustment = true
            defer { isApplyingTopPinnedAdjustment = false }
            super.setFrame(adjusted, display: flag)
            return
        }
        super.setFrame(frameRect, display: flag)
    }

    open override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        if !isApplyingTopPinnedAdjustment, !isUserDraggingWindow,
           let adjuster = topPinnedFrameAdjuster {
            let adjusted = adjuster(frameRect)
            isApplyingTopPinnedAdjustment = true
            defer { isApplyingTopPinnedAdjustment = false }
            super.setFrame(adjusted, display: displayFlag, animate: animateFlag)
            return
        }
        super.setFrame(frameRect, display: displayFlag, animate: animateFlag)
    }

    open override func setContentSize(_ size: NSSize) {
        if !isApplyingTopPinnedAdjustment, !isUserDraggingWindow {
            let newOriginY = frame.maxY - size.height
            let proposed = NSRect(x: frame.minX, y: newOriginY, width: size.width, height: size.height)
            let adjusted = topPinnedFrameAdjuster?(proposed) ?? proposed
            isApplyingTopPinnedAdjustment = true
            defer { isApplyingTopPinnedAdjustment = false }
            super.setFrame(adjusted, display: true)
            return
        }
        super.setContentSize(size)
    }

    open override func setFrameOrigin(_ point: NSPoint) {
        if !isApplyingTopPinnedAdjustment, !isUserDraggingWindow,
           let adjuster = topPinnedFrameAdjuster {
            let proposed = NSRect(origin: point, size: frame.size)
            let adjusted = adjuster(proposed)
            isApplyingTopPinnedAdjustment = true
            defer { isApplyingTopPinnedAdjustment = false }
            super.setFrame(adjusted, display: true)
            return
        }
        super.setFrameOrigin(point)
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
