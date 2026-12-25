// ScreenLookMacChrome/ScreenLookToastPanel.swift
//
// Reusable macOS floating toast-stack HUD primitives:
//   - `ScreenLookToastScreenMath`: multi-display UUID resolution, visibleFrame clamping,
//     16pt magnetic edge-snap, shadow-margin frame math, and normalized placement persistence.
//   - `ScreenLookToastPanel`: capture-hidden (`sharingType = .none`), passive non-key
//     `NSPanel` subclass with dynamic key elevation and clean previous-app focus restoration.
//   - `ScreenLookToastHostingView`: `ClickThroughHostingView` subclass whose transparent
//     shadow margin passes mouse clicks directly through to underlying apps.

#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Display UUID, Clamping & 16pt Magnetic Edge-Snap Math

@MainActor
public enum ScreenLookToastScreenMath {
    public static let cardWidth: CGFloat = 356
    public static let shadowPad: CGFloat = 24
    public static let panelWidth: CGFloat = cardWidth + shadowPad * 2 // 404pt
    public static let screenMargin: CGFloat = 14
    public static let magneticSnapThreshold: CGFloat = 16

    public static func displayUUID(for screen: NSScreen) -> String {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return ""
        }
        let displayID = CGDirectDisplayID(num.uint32Value)
        guard let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return ""
        }
        return (CFUUIDCreateString(nil, uuidRef) as String?) ?? ""
    }

    public static func resolveScreen(for placement: AlertHudPlacement) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if !placement.preferredDisplayUUID.isEmpty,
           let preferred = screens.first(where: { displayUUID(for: $0) == placement.preferredDisplayUUID }) {
            return preferred
        }
        if !placement.displayUUID.isEmpty,
           let current = screens.first(where: { displayUUID(for: $0) == placement.displayUUID }) {
            return current
        }
        return NSScreen.main ?? screens.first
    }

    public static func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    /// Pure geometry version of `cardFrame(for:cardSize:on:)` for deterministic unit testing and layout.
    public static func cardFrame(
        for placement: AlertHudPlacement,
        cardSize: CGSize,
        visibleFrame: CGRect,
        screenMargin: CGFloat = screenMargin
    ) -> CGRect {
        let w = min(cardSize.width, max(240, visibleFrame.width - screenMargin * 2))
        let h = min(cardSize.height, max(80, visibleFrame.height - screenMargin * 2))

        let minX = visibleFrame.minX + screenMargin
        let maxX = max(minX, visibleFrame.maxX - screenMargin - w)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - screenMargin - h)

        let rawX: CGFloat
        let rawY: CGFloat

        if placement.mode == "cornerPreset" {
            switch placement.anchorEdge {
            case "topLeft":
                rawX = minX
                rawY = maxY
            case "bottomRight":
                rawX = maxX
                rawY = minY
            case "bottomLeft":
                rawX = minX
                rawY = minY
            default: // "topRight"
                rawX = maxX
                rawY = maxY
            }
        } else {
            let nx = min(1.0, max(0.0, placement.normalizedX))
            let ny = min(1.0, max(0.0, placement.normalizedY))
            rawX = minX + CGFloat(nx) * (maxX - minX)
            // normalizedY = 0.0 is top of visibleFrame; 1.0 is bottom of visibleFrame.
            // Lock top edge when growing downward, bottom edge when growing upward.
            let travelY = max(0, visibleFrame.height - screenMargin * 2 - h)
            if placement.growsDownward {
                rawY = (visibleFrame.maxY - screenMargin - h) - CGFloat(ny) * travelY
            } else {
                rawY = (visibleFrame.minY + screenMargin) + CGFloat(1.0 - ny) * travelY
            }
        }

        let proposed = CGRect(x: rawX, y: rawY, width: w, height: h)
        return ScreenLookDockMath.clampedFrame(proposed, to: visibleFrame, margin: screenMargin)
    }

    public static func cardFrame(
        for placement: AlertHudPlacement,
        cardSize: CGSize,
        on screen: NSScreen
    ) -> CGRect {
        cardFrame(for: placement, cardSize: cardSize, visibleFrame: screen.visibleFrame)
    }

    public static func panelFrame(forCardFrame cardFrame: CGRect, shadowPad: CGFloat = shadowPad) -> CGRect {
        cardFrame.insetBy(dx: -shadowPad, dy: -shadowPad).integral
    }

    /// Pure geometry version of 16pt magnetic edge-snap + clamping inside `visibleFrame`.
    public static func magneticallySnappedCardFrame(
        proposed: CGRect,
        visibleFrame: CGRect,
        screenMargin: CGFloat = screenMargin,
        snapThreshold: CGFloat = magneticSnapThreshold
    ) -> CGRect {
        var rect = proposed
        let minX = visibleFrame.minX + screenMargin
        let maxX = max(minX, visibleFrame.maxX - screenMargin - rect.width)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - screenMargin - rect.height)

        if abs(rect.origin.x - minX) <= snapThreshold {
            rect.origin.x = minX
        } else if abs(rect.origin.x - maxX) <= snapThreshold {
            rect.origin.x = maxX
        }

        if abs(rect.origin.y - minY) <= snapThreshold {
            rect.origin.y = minY
        } else if abs(rect.origin.y - maxY) <= snapThreshold {
            rect.origin.y = maxY
        }

        return ScreenLookDockMath.clampedFrame(rect, to: visibleFrame, margin: screenMargin)
    }

    public static func magneticallySnappedCardFrame(
        proposed: CGRect,
        on screen: NSScreen
    ) -> CGRect {
        magneticallySnappedCardFrame(proposed: proposed, visibleFrame: screen.visibleFrame)
    }

    /// Pure geometry version of converting a dragged card frame into a normalized `AlertHudPlacement`.
    public static func placement(
        fromCardFrame cardFrame: CGRect,
        visibleFrame: CGRect,
        displayUUID: String,
        screenMargin: CGFloat = screenMargin
    ) -> AlertHudPlacement {
        let minX = visibleFrame.minX + screenMargin
        let maxX = max(minX, visibleFrame.maxX - screenMargin - cardFrame.width)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - screenMargin - cardFrame.height)

        let spanX = max(1, maxX - minX)
        let spanY = max(1, maxY - minY)

        let nx = Double(min(1, max(0, (cardFrame.origin.x - minX) / spanX)))
        // Convert AppKit bottom-up Y to top-down normalizedY (0.0 top ... 1.0 bottom)
        let ny = Double(min(1, max(0, (maxY - cardFrame.origin.y) / spanY)))

        let isRight = nx >= 0.5
        let isTop = ny < 0.55
        let anchorEdge: String
        switch (isTop, isRight) {
        case (true, true): anchorEdge = "topRight"
        case (true, false): anchorEdge = "topLeft"
        case (false, true): anchorEdge = "bottomRight"
        case (false, false): anchorEdge = "bottomLeft"
        }

        return AlertHudPlacement(
            mode: "freeDrag",
            anchorEdge: anchorEdge,
            displayUUID: displayUUID,
            preferredDisplayUUID: displayUUID,
            normalizedX: nx,
            normalizedY: ny
        )
    }

    public static func placement(fromCardFrame cardFrame: CGRect, on screen: NSScreen) -> AlertHudPlacement {
        placement(fromCardFrame: cardFrame, visibleFrame: screen.visibleFrame, displayUUID: displayUUID(for: screen))
    }

    public static func anchorLabel(for edge: String) -> String {
        switch edge {
        case "topLeft": return "Top Left"
        case "bottomRight": return "Bottom Right"
        case "bottomLeft": return "Bottom Left"
        default: return "Top Right"
        }
    }
}

// MARK: - ScreenLookToastPanel (Passive Non-Key, Capture-Hidden, Dynamic Key Elevation)

open class ScreenLookToastPanel: KeyablePanel {
    public var onEscapePressed: (() -> Void)?
    public var onUndoShortcut: (() -> Bool)?

    public var excludeFromScreenCapture: Bool {
        didSet {
            sharingType = excludeFromScreenCapture ? .none : .readOnly
        }
    }

    private var previousFrontApp: NSRunningApplication?
    private var previousKeyWindow: NSWindow?

    public init(contentRect: NSRect, excludeFromScreenCapture: Bool = true) {
        self.excludeFromScreenCapture = excludeFromScreenCapture
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        allowsBecomingKey = false
        allowsBecomingMain = false
        // ScreenLookToastHostingView inherits ClickThroughHostingView (acceptsFirstMouse == true),
        // so leaving this false guarantees single-click firing even when allowsBecomingKey == false.
        reDispatchesFirstClickWhenInactive = false
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        isMovableByWindowBackground = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        sharingType = excludeFromScreenCapture ? .none : .readOnly
    }

    /// Captures the currently active external app / key window before temporarily elevating this panel to key.
    @MainActor
    public func capturePreviousFocusIfNeeded() {
        if previousFrontApp == nil,
           let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier
        {
            previousFrontApp = front
        }
        if previousKeyWindow == nil,
           let key = NSApp.keyWindow,
           key !== self
        {
            previousKeyWindow = key
        }
    }

    /// Temporarily flips `allowsBecomingKey = true` so the user can type into an inline reply field,
    /// preserving the previously focused app/window for clean restoration.
    @MainActor
    public func elevateKeyForInteractiveInput() {
        capturePreviousFocusIfNeeded()
        allowsBecomingKey = true
        makeKey()
        orderFrontRegardless()
    }

    /// Returns the panel to passive non-key mode and restores focus to the previously active app or window.
    @MainActor
    public func releaseKeyAndRestorePreviousApp() {
        let wasKey = isKeyWindow
        allowsBecomingKey = false
        if wasKey {
            resignKey()
        }

        let appToRestore = previousFrontApp
        let windowToRestore = previousKeyWindow
        previousFrontApp = nil
        previousKeyWindow = nil

        if let appToRestore, !appToRestore.isTerminated {
            appToRestore.activate()
        } else if let windowToRestore, windowToRestore.isVisible {
            windowToRestore.makeKey()
        }
    }

    open override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { // Escape
            onEscapePressed?()
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "z" {
            if firstResponder is NSTextView {
                return super.performKeyEquivalent(with: event)
            }
            if onUndoShortcut?() == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Transparent-Margin Click-Through Hosting View

open class ScreenLookToastHostingView<Content: View>: ClickThroughHostingView<Content> {
    /// Active card stack bounding rect in SwiftUI top-left coordinates within this view.
    /// Clicks outside this rect (the transparent shadow margin) pass straight through to apps behind.
    public var activeContentRectInSwiftUI: CGRect = .zero

    open override func hitTest(_ point: NSPoint) -> NSView? {
        guard !activeContentRectInSwiftUI.isEmpty else { return nil }
        let localPoint = convert(point, from: superview)
        // Convert SwiftUI top-left rect to AppKit bottom-left coordinates
        let appKitRect = CGRect(
            x: activeContentRectInSwiftUI.minX,
            y: bounds.height - activeContentRectInSwiftUI.maxY,
            width: activeContentRectInSwiftUI.width,
            height: activeContentRectInSwiftUI.height
        )
        guard appKitRect.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }
}
#endif
