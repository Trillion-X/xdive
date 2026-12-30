#if os(macOS)
import AppKit
import SwiftUI

/// Preferred caret edge for a floating `ScreenLookHoverPopoverPanel`.
/// - `.top`: caret sits on the popover's top edge (popover opens below trigger).
/// - `.bottom`: caret sits on the popover's bottom edge (popover opens above trigger).
/// - `.leading`: caret sits on the popover's left edge (popover opens right of trigger).
/// - `.trailing`: caret sits on the popover's right edge (popover opens left of trigger).
public enum PopoverArrowEdge: Equatable, Sendable {
    case top
    case bottom
    case leading
    case trailing

    public var swiftUIEdge: Edge {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }
}

// MARK: - Safe Corridor (Floating-UI `safePolygon` 2D geometry)

/// Exact 2D Floating-UI `safePolygon` corridor geometry between a trigger exit point and a
/// floating popover frame. Moving diagonally across the gap from trigger to any corner or interior
/// point of the popover stays inside the convex corridor so the popover never flickers shut.
public enum ScreenLookSafeCorridor {
    /// Returns the counter-clockwise convex corridor polygon spanning the buffered trigger exit
    /// point and the buffered popover target rectangle.
    public static func polygon(
        from exitPoint: CGPoint,
        to targetRect: CGRect,
        buffer: CGFloat = 8
    ) -> [CGPoint] {
        guard !targetRect.isNull, targetRect.width > 0, targetRect.height > 0 else {
            return []
        }
        let b = max(0, buffer)
        let r = targetRect.insetBy(dx: -b, dy: -b)

        var pts: [CGPoint] = [
            CGPoint(x: r.minX, y: r.minY),
            CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.maxX, y: r.maxY),
            CGPoint(x: r.minX, y: r.maxY),
        ]
        if b > 0 {
            pts.append(CGPoint(x: exitPoint.x - b, y: exitPoint.y - b))
            pts.append(CGPoint(x: exitPoint.x + b, y: exitPoint.y - b))
            pts.append(CGPoint(x: exitPoint.x + b, y: exitPoint.y + b))
            pts.append(CGPoint(x: exitPoint.x - b, y: exitPoint.y + b))
        } else {
            pts.append(exitPoint)
        }
        return convexHullCCW(pts)
    }

    /// Returns `true` when `point` lies inside the popover target rect (with `buffer`) or inside
    /// the 2D safe triangle/quad corridor from `exitPoint` to the nearest facing corners of `to`.
    public static func contains(
        point: CGPoint,
        from exitPoint: CGPoint,
        to targetRect: CGRect,
        buffer: CGFloat = 8
    ) -> Bool {
        guard !targetRect.isNull, targetRect.width > 0, targetRect.height > 0 else {
            return false
        }
        let b = max(0, buffer)
        let expanded = targetRect.insetBy(dx: -b, dy: -b)
        if expanded.contains(point) {
            return true
        }
        if b > 0 {
            let exitBox = CGRect(x: exitPoint.x - b, y: exitPoint.y - b, width: b * 2, height: b * 2)
            if exitBox.contains(point) {
                return true
            }
        }
        let hull = polygon(from: exitPoint, to: targetRect, buffer: b)
        guard hull.count >= 3 else { return false }
        return pointInConvexPolygonCCW(point, polygon: hull)
    }

    /// Returns `true` when `point` has moved away from `targetRect` past `threshold` relative to
    /// `exitPoint` along the axis opposite `arrowEdge` (in AppKit screen coordinates where Y grows
    /// upward). Enables `0ms` away-from-panel dismiss matching xStage while preserving diagonal
    /// travel into the panel.
    public static func isMovingAway(
        point: CGPoint,
        from exitPoint: CGPoint,
        target targetRect: CGRect,
        arrowEdge: PopoverArrowEdge,
        threshold: CGFloat = 6
    ) -> Bool {
        guard !targetRect.isNull, targetRect.width > 0, targetRect.height > 0 else {
            return false
        }
        if targetRect.insetBy(dx: -4, dy: -4).contains(point) {
            return false
        }
        let t = max(0, threshold)
        switch arrowEdge {
        case .top:
            // Panel sits below trigger (AppKit Y grows upward); moving up moves away.
            return point.y > exitPoint.y + t
        case .bottom:
            // Panel sits above trigger; moving down moves away.
            return point.y < exitPoint.y - t
        case .leading:
            // Panel sits right of trigger; moving left moves away.
            return point.x < exitPoint.x - t
        case .trailing:
            // Panel sits left of trigger; moving right moves away.
            return point.x > exitPoint.x + t
        }
    }

    // Andrew's monotone chain — O(n log n) on <= 8 points, returns CCW convex hull.
    private static func convexHullCCW(_ input: [CGPoint]) -> [CGPoint] {
        let sorted = input.sorted { a, b in
            if a.x != b.x { return a.x < b.x }
            return a.y < b.y
        }
        var unique: [CGPoint] = []
        unique.reserveCapacity(sorted.count)
        for p in sorted {
            if let last = unique.last, abs(last.x - p.x) < 1e-6, abs(last.y - p.y) < 1e-6 {
                continue
            }
            unique.append(p)
        }
        guard unique.count >= 3 else { return unique }

        var lower: [CGPoint] = []
        lower.reserveCapacity(unique.count)
        for p in unique {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }

        var upper: [CGPoint] = []
        upper.reserveCapacity(unique.count)
        for p in unique.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }

        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    private static func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
    }

    private static func pointInConvexPolygonCCW(_ p: CGPoint, polygon: [CGPoint]) -> Bool {
        let count = polygon.count
        guard count >= 3 else { return false }
        let epsilon: CGFloat = -1e-5
        for i in 0..<count {
            let a = polygon[i]
            let b = polygon[(i + 1) % count]
            if cross(a, b, p) < epsilon {
                return false
            }
        }
        return true
    }
}

// MARK: - Placement Math

/// Pure screen-space placement calculator for `ScreenLookHoverPopoverPanel` with automatic
/// bottom/top (and leading/trailing) screen flip and clamped caret offset.
public struct ScreenLookHoverPopoverPlacement: Equatable, Sendable {
    public let frame: CGRect
    public let arrowEdge: PopoverArrowEdge
    public let arrowOffset: CGFloat
    public let caretAnchor: UnitPoint

    public init(frame: CGRect, arrowEdge: PopoverArrowEdge, arrowOffset: CGFloat, caretAnchor: UnitPoint) {
        self.frame = frame
        self.arrowEdge = arrowEdge
        self.arrowOffset = arrowOffset
        self.caretAnchor = caretAnchor
    }

    public static func compute(
        bubbleSize: CGSize,
        triggerRect: CGRect,
        visibleFrame: CGRect,
        preferredArrowEdge: PopoverArrowEdge = .top,
        gap: CGFloat = 4,
        edgeMargin: CGFloat = 8,
        cornerRadius: CGFloat = PopoverBubbleShape.defaultCornerRadius,
        arrowWidth: CGFloat = PopoverBubbleShape.defaultArrowWidth,
        baseFilletRadius: CGFloat = PopoverBubbleShape.defaultBaseFilletRadius
    ) -> ScreenLookHoverPopoverPlacement {
        let maxW = max(44, (visibleFrame.width - edgeMargin * 2).rounded(.down))
        let maxH = max(44, (visibleFrame.height - edgeMargin * 2).rounded(.down))
        let w = min(max(44, ceil(bubbleSize.width)), maxW)
        let h = min(max(44, ceil(bubbleSize.height)), maxH)

        let minX = (visibleFrame.minX + edgeMargin).rounded(.up)
        let maxX = max(minX, (visibleFrame.maxX - edgeMargin - w).rounded(.down))
        let minY = (visibleFrame.minY + edgeMargin).rounded(.up)
        let maxY = max(minY, (visibleFrame.maxY - edgeMargin - h).rounded(.down))

        let resolvedEdge: PopoverArrowEdge
        let originX: CGFloat
        let originY: CGFloat

        switch preferredArrowEdge {
        case .top, .bottom:
            let belowY = (triggerRect.minY - gap - h).rounded(.down)
            let aboveY = (triggerRect.maxY + gap).rounded(.up)
            let fitsBelow = belowY >= minY
            let fitsAbove = (aboveY + h) <= (visibleFrame.maxY - edgeMargin)

            if preferredArrowEdge == .top {
                if fitsBelow || !fitsAbove {
                    resolvedEdge = .top
                    originY = min(max(belowY, minY), maxY)
                } else {
                    resolvedEdge = .bottom
                    originY = min(max(aboveY, minY), maxY)
                }
            } else {
                if fitsAbove || !fitsBelow {
                    resolvedEdge = .bottom
                    originY = min(max(aboveY, minY), maxY)
                } else {
                    resolvedEdge = .top
                    originY = min(max(belowY, minY), maxY)
                }
            }

            let rawX = (triggerRect.midX - w * 0.5).rounded()
            originX = min(max(rawX, minX), maxX)

        case .leading, .trailing:
            let rightX = (triggerRect.maxX + gap).rounded(.up)
            let leftX = (triggerRect.minX - gap - w).rounded(.down)
            let fitsRight = (rightX + w) <= (visibleFrame.maxX - edgeMargin)
            let fitsLeft = leftX >= minX

            if preferredArrowEdge == .leading {
                if fitsRight || !fitsLeft {
                    resolvedEdge = .leading
                    originX = min(max(rightX, minX), maxX)
                } else {
                    resolvedEdge = .trailing
                    originX = min(max(leftX, minX), maxX)
                }
            } else {
                if fitsLeft || !fitsRight {
                    resolvedEdge = .trailing
                    originX = min(max(leftX, minX), maxX)
                } else {
                    resolvedEdge = .leading
                    originX = min(max(rightX, minX), maxX)
                }
            }

            let rawY = (triggerRect.midY - h * 0.5).rounded()
            originY = min(max(rawY, minY), maxY)
        }

        let frame = CGRect(x: originX, y: originY, width: w, height: h)
        let arrowOffset: CGFloat
        let caretAnchor: UnitPoint

        switch resolvedEdge {
        case .top:
            arrowOffset = PopoverBubbleShape.clampedArrowOffsetX(
                triggerRect.midX - frame.minX,
                in: w,
                cornerRadius: cornerRadius,
                arrowWidth: arrowWidth,
                baseFilletRadius: baseFilletRadius
            )
            caretAnchor = UnitPoint(x: max(0, min(1, arrowOffset / max(1, w))), y: 0)
        case .bottom:
            arrowOffset = PopoverBubbleShape.clampedArrowOffsetX(
                triggerRect.midX - frame.minX,
                in: w,
                cornerRadius: cornerRadius,
                arrowWidth: arrowWidth,
                baseFilletRadius: baseFilletRadius
            )
            caretAnchor = UnitPoint(x: max(0, min(1, arrowOffset / max(1, w))), y: 1)
        case .leading:
            // SwiftUI Y increases downward while AppKit screen Y increases upward.
            let swiftUIOffsetY = frame.maxY - triggerRect.midY
            arrowOffset = PopoverBubbleShape.clampedArrowOffsetX(
                swiftUIOffsetY,
                in: h,
                cornerRadius: cornerRadius,
                arrowWidth: arrowWidth,
                baseFilletRadius: baseFilletRadius
            )
            caretAnchor = UnitPoint(x: 0, y: max(0, min(1, arrowOffset / max(1, h))))
        case .trailing:
            let swiftUIOffsetY = frame.maxY - triggerRect.midY
            arrowOffset = PopoverBubbleShape.clampedArrowOffsetX(
                swiftUIOffsetY,
                in: h,
                cornerRadius: cornerRadius,
                arrowWidth: arrowWidth,
                baseFilletRadius: baseFilletRadius
            )
            caretAnchor = UnitPoint(x: 1, y: max(0, min(1, arrowOffset / max(1, h))))
        }

        return ScreenLookHoverPopoverPlacement(
            frame: frame,
            arrowEdge: resolvedEdge,
            arrowOffset: arrowOffset,
            caretAnchor: caretAnchor
        )
    }
}

// MARK: - Group Coordinator (65ms cold / 0ms warm sibling / 220ms grace / isInteracting)

/// Shared `@MainActor` coordinator for sibling hover-popover triggers:
/// - `65ms` cold dwell (skips accidental fly-throughs while feeling instant)
/// - `0ms` warm sibling handoff (when another popover in the group is open or closed `<300ms` ago)
/// - `220ms` leave grace
/// - `isInteracting` pauses dismissal while dragging sliders or reordering rows
@MainActor
public final class ScreenLookHoverPopoverGroup: ObservableObject {
    @Published public private(set) var activeID: String?
    @Published public private(set) var pinnedID: String?
    @Published public var isInteracting: Bool = false {
        didSet {
            guard oldValue != isInteracting else { return }
            if isInteracting {
                dismissTask?.cancel()
                dismissTask = nil
            } else if let current = activeID,
                      pinnedID != current,
                      pendingHoverID != current,
                      !isPointerInsideActivePanel {
                scheduleDismiss(for: current)
            }
        }
    }

    public var coldDwellMs: Int
    public var warmWindowMs: Int
    public var leaveGraceMs: Int
    public private(set) var lastClosedAt: Date?

    /// How the app draws a panel and its triangle around what is in it.
    public var surface: ScreenLookPopoverSurface = ScreenLookHoverPopoverGroup.plainSurface
    /// Off in tests, so their panels never reach the person's screen.
    public var ordersPanelFront = true
    /// Events the panels act as if they never got, such as input the app typed or clicked itself.
    public var ignoresEvent: @MainActor (NSEvent) -> Bool = { _ in false }

    /// The system's material and a hairline, for an app that gives no surface of its own.
    public static let plainSurface: ScreenLookPopoverSurface = { content, shape in
        AnyView(content
            .background(.regularMaterial)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)))
    }

    internal var nowProvider: () -> Date

    private struct Registration {
        var onPresent: () -> Void
        var onDismiss: () -> Void
        var isPointerProtected: () -> Bool
        var isPointerMovingAway: () -> Bool
        var containsClick: (CGPoint) -> Bool
        var isPanelVisible: () -> Bool
    }

    private var registrations: [String: Registration] = [:]
    // One sibling group per visible depth. Descendants keep the route to their
    // trigger alive, including the trip across a gap or a flipped edge.
    private var next: ScreenLookHoverPopoverGroup?
    public var submenu: ScreenLookHoverPopoverGroup {
        if let next { return next }
        let child = ScreenLookHoverPopoverGroup(coldDwellMs: coldDwellMs, warmWindowMs: warmWindowMs, leaveGraceMs: leaveGraceMs)
        child.surface = surface
        child.ordersPanelFront = ordersPanelFront
        child.ignoresEvent = ignoresEvent
        next = child
        return child
    }

    fileprivate func containsClick(_ point: CGPoint) -> Bool {
        guard let activeID else { return false }
        return registrations[activeID]?.containsClick(point) == true || next?.containsClick(point) == true
    }
    fileprivate var hasChild: Bool { next?.activeID != nil }
    public func dismissDeepest() -> Bool {
        if next?.dismissDeepest() == true { return true }
        guard activeID != nil else { return false }
        dismissAll()
        return true
    }

    private var pendingHoverID: String?
    private var isPointerInsideActivePanel: Bool = false
    private var dwellTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    public init(
        coldDwellMs: Int = 65,
        warmWindowMs: Int = 300,
        leaveGraceMs: Int = 220
    ) {
        self.coldDwellMs = coldDwellMs
        self.warmWindowMs = warmWindowMs
        self.leaveGraceMs = leaveGraceMs
        self.nowProvider = { Date() }
    }

    deinit {
        dwellTask?.cancel()
        dismissTask?.cancel()
    }

    /// True when a sibling popover is currently open or one closed less than `warmWindowMs` (`300ms`) ago.
    public var isWarm: Bool {
        if activeID != nil { return true }
        guard let closedAt = lastClosedAt else { return false }
        return nowProvider().timeIntervalSince(closedAt) * 1000.0 < Double(warmWindowMs)
    }

    /// Registers presentation/dismissal callbacks for a member ID in this group.
    public func register(
        id: String,
        onPresent: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        isPointerProtected: @escaping () -> Bool = { false },
        isPointerMovingAway: @escaping () -> Bool = { false },
        containsClick: @escaping (CGPoint) -> Bool = { _ in false },
        isPanelVisible: @escaping () -> Bool = { true }
    ) {
        registrations[id] = Registration(
            onPresent: onPresent,
            onDismiss: onDismiss,
            isPointerProtected: isPointerProtected,
            isPointerMovingAway: isPointerMovingAway,
            containsClick: containsClick,
            isPanelVisible: isPanelVisible
        )
    }

    /// Unregisters a member ID when its view disappears, dismissing it if currently active.
    public func unregister(id: String) {
        if activeID == id {
            dismiss(id: id, recordWarmTimestamp: false)
        }
        if pendingHoverID == id {
            pendingHoverID = nil
            dwellTask?.cancel()
            dwellTask = nil
        }
        registrations.removeValue(forKey: id)
    }

    /// Begins hover intent for `id`. Opens synchronously in `0ms` when warm (sibling open or
    /// closed `<300ms` ago), otherwise waits `coldDwellMs` (`65ms`).
    public func beginHover(id: String) {
        dismissTask?.cancel()
        dismissTask = nil
        dwellTask?.cancel()
        dwellTask = nil
        pendingHoverID = id

        if activeID == id {
            return
        }

        // When crossing another row toward the open child, give its safe
        // corridor priority. A deliberate stop still switches siblings.
        let crossing = activeID.flatMap { registrations[$0] }?.isPointerProtected() == true
        if coldDwellMs <= 0 || (isWarm && !crossing) {
            activateImmediately(id: id, pin: false)
            return
        }

        let delay = crossing ? max(120, coldDwellMs) : coldDwellMs
        dwellTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self, !Task.isCancelled, self.pendingHoverID == id else { return }
            self.activateImmediately(id: id, pin: false)
        }
    }

    /// Signals pointer exit from trigger `id`, cancelling pending cold dwell or arming the
    /// `leaveGraceMs` (`220ms`) dismissal timer.
    public func endHover(id: String) {
        if pendingHoverID == id {
            pendingHoverID = nil
            dwellTask?.cancel()
            dwellTask = nil
        }
        guard activeID == id else { return }
        if pinnedID == id || isInteracting || hasChild {
            return
        }
        if registrations[id]?.isPointerMovingAway() == true {
            dismissAll(recordWarmTimestamp: true)
            return
        }
        if registrations[id]?.isPointerProtected() == true {
            return
        }
        scheduleDismiss(for: id)
    }

    /// Click-to-toggle/pin support (keyboard & pointer accessibility).
    public func toggleClickPin(id: String) {
        dwellTask?.cancel()
        dwellTask = nil
        dismissTask?.cancel()
        dismissTask = nil

        if activeID == id && pinnedID == id {
            dismissAll(recordWarmTimestamp: true)
            return
        }
        activateImmediately(id: id, pin: true)
    }

    /// Sets click-pin state explicitly (used to sync an external `isClickPinned: Binding<Bool>?`).
    public func setClickPinned(_ pinned: Bool, id: String) {
        if pinned {
            if activeID != id || pinnedID != id {
                activateImmediately(id: id, pin: true)
            }
        } else {
            if pinnedID == id {
                pinnedID = nil
            }
            if activeID == id {
                dismiss(id: id, recordWarmTimestamp: true)
            }
        }
    }

    /// Reports whether the pointer is currently inside the floating popover panel for `id`.
    public func notifyPointerInsidePanel(_ inside: Bool, id: String) {
        guard activeID == id else { return }
        isPointerInsideActivePanel = inside
        if inside {
            dismissTask?.cancel()
            dismissTask = nil
        } else if pinnedID != id && !isInteracting && pendingHoverID != id {
            scheduleDismiss(for: id)
        }
    }

    /// Dismisses a specific popover ID if it is currently active.
    public func dismiss(id: String, recordWarmTimestamp: Bool = true) {
        guard activeID == id else { return }
        dismissAll(recordWarmTimestamp: recordWarmTimestamp)
    }

    /// Dismisses the active popover cleanly and cancels all pending timers.
    public func dismissAll(recordWarmTimestamp: Bool = true) {
        next?.dismissAll(recordWarmTimestamp: recordWarmTimestamp)
        dwellTask?.cancel()
        dwellTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        pendingHoverID = nil
        isPointerInsideActivePanel = false

        let previousID = activeID
        activeID = nil
        pinnedID = nil

        if let previousID {
            registrations[previousID]?.onDismiss()
            if recordWarmTimestamp {
                lastClosedAt = nowProvider()
            }
        }
    }

    private func activateImmediately(id: String, pin: Bool) {
        let previousID = activeID
        if let previousID, previousID != id {
            next?.dismissAll()
            activeID = nil
            if pinnedID == previousID {
                pinnedID = nil
            }
            isPointerInsideActivePanel = false
            registrations[previousID]?.onDismiss()
        }
        let alreadyActive = (previousID == id)
        activeID = id
        if pin {
            pinnedID = id
        } else if pinnedID != id {
            pinnedID = nil
        }
        let panelAlreadyVisible = alreadyActive && (registrations[id]?.isPanelVisible() ?? true)
        if !panelAlreadyVisible {
            registrations[id]?.onPresent()
        }
    }

    private func scheduleDismiss(for id: String) {
        dismissTask?.cancel()
        let grace = max(0, leaveGraceMs)
        dismissTask = Task { @MainActor [weak self] in
            if grace > 0 {
                try? await Task.sleep(for: .milliseconds(grace))
            }
            guard let self,
                  !Task.isCancelled,
                  self.activeID == id,
                  self.pinnedID != id,
                  !self.isInteracting,
                  self.pendingHoverID != id,
                  !self.hasChild, !self.isPointerInsideActivePanel else {
                return
            }
            if self.registrations[id]?.isPointerProtected() == true {
                return
            }
            self.dismissAll(recordWarmTimestamp: true)
        }
    }
}

// MARK: - Borderless Liquid Glass Hover Popover Panel

/// Draws one panel: its padded content, and the fill and edge of the shape that holds its triangle.
public typealias ScreenLookPopoverSurface = @MainActor (AnyView, PopoverBubbleShape) -> AnyView

@MainActor
private final class HoverPopoverRenderModel: ObservableObject {
    @Published var arrowEdge: PopoverArrowEdge = .top
    @Published var arrowOffset: CGFloat = 0
    @Published var caretAnchor: UnitPoint = .top
    @Published var isVisible: Bool = false
    @Published var bodyContent: AnyView = AnyView(EmptyView())
}

private struct HoverPopoverBubbleChrome: View {
    @ObservedObject var model: HoverPopoverRenderModel
    let surface: ScreenLookPopoverSurface
    let onHoverChanged: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var arrowHeight: CGFloat { PopoverBubbleShape.defaultArrowHeight }
    private var cornerRadius: CGFloat { PopoverBubbleShape.defaultCornerRadius }

    /// What every bubble keeps free, and the room for the triangle, which stands 2 into it.
    private var contentInsets: EdgeInsets {
        var insets = PopoverBubbleShape.insets
        let triangle = arrowHeight - 2
        switch model.arrowEdge {
        case .top: insets.top += triangle
        case .bottom: insets.bottom += triangle
        case .leading: insets.leading += triangle
        case .trailing: insets.trailing += triangle
        }
        return insets
    }

    var body: some View {
        let shape = PopoverBubbleShape(
            cornerRadius: cornerRadius,
            arrowWidth: PopoverBubbleShape.defaultArrowWidth,
            arrowHeight: arrowHeight,
            arrowOffsetX: model.arrowOffset,
            arrowEdge: model.arrowEdge.swiftUIEdge
        )
        let shouldReduceMotion = reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        surface(AnyView(model.bodyContent.environment(\.bubbleInsets, PopoverBubbleShape.insets).padding(contentInsets)), shape)
            .scaleEffect(
                shouldReduceMotion ? 1.0 : (model.isVisible ? 1.0 : 0.96),
                anchor: model.caretAnchor
            )
            .opacity(model.isVisible ? 1.0 : 0.0)
            .animation(shouldReduceMotion ? nil : .easeOut(duration: 0.12), value: model.isVisible)
            .onHover(perform: onHoverChanged)
    }
}

/// Borderless Liquid Glass `NSPanel` clipped to `PopoverBubbleShape` with caret pointing at the
/// trigger, `120ms` caret-tip scale-in micro-animation (respecting Reduce Motion), `100ms`
/// real-cursor `NSEvent.mouseLocation` watchdog, auto bottom/top screen flip, and non-focus-stealing
/// `orderFrontRegardless()` presentation.
public final class ScreenLookHoverPopoverPanel: KeyablePanel {
    public static let defaultPopoverLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)

    public var onDismiss: (() -> Void)?
    public var onPointerHoverChanged: ((Bool) -> Void)?
    fileprivate var childContains: (CGPoint) -> Bool = { _ in false }
    public var isDismissalPaused: (() -> Bool)?
    public var resolveTriggerScreenRect: (() -> CGRect?)?

    public var triggerScreenRect: CGRect = .zero
    public var safeCorridorExitPoint: CGPoint?
    public var safeCorridorBuffer: CGFloat = 8
    public var maxCorridorHoldMs: Int = 300
    public var watchdogIntervalMs: Int = 45
    public var leaveGraceMs: Int = 220
    public var surface: ScreenLookPopoverSurface = ScreenLookHoverPopoverGroup.plainSurface
    public var ordersFront = true
    public var ignoresEvent: @MainActor (NSEvent) -> Bool = { _ in false }

    private var isShowing = false
    private let renderModel = HoverPopoverRenderModel()
    private var watchdogTask: Task<Void, Never>?
    private var outsideSince: Date?
    private var corridorEnteredAt: Date?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var currentPreferredEdge: PopoverArrowEdge = .top
    private var currentGap: CGFloat = 4
    private var currentEdgeMargin: CGFloat = 8

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// Explicit zero-arg initializer so `ScreenLookHoverPopoverPanel()` never falls through
    /// to inherited `NSWindow.init()` (which leaves `level = .normal (0)` behind `.popUpMenu` panels).
    public convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 220, height: 120))
    }

    public convenience init(contentRect: NSRect) {
        self.init(
            contentRect: contentRect,
            floatingLevel: Self.defaultPopoverLevel,
            resizable: false,
            allowsBecomingMain: false
        )
        configurePopoverWindowProperties()
    }

    private func configurePopoverWindowProperties() {
        // `ClickThroughHostingView` already delivers first-mouse clicks; disabling double-dispatch
        // prevents duplicate button actions while `becomesKeyOnlyIfNeeded == true`.
        self.reDispatchesFirstClickWhenInactive = false
        self.isReleasedWhenClosed = false
        self.isFloatingPanel = true
        self.level = Self.defaultPopoverLevel
        self.becomesKeyOnlyIfNeeded = true
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        self.sharingType = .readOnly
    }

    deinit {
        watchdogTask?.cancel()
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }
    }

    public override func sendEvent(_ event: NSEvent) {
        if ignoresEvent(event) { return }
        super.sendEvent(event)
    }

    public override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }

    /// Returns `true` when the real cursor (`NSEvent.mouseLocation`) is inside the panel, inside
    /// the trigger rect, or inside the 2D `ScreenLookSafeCorridor` between the trigger exit point
    /// and the panel frame.
    @MainActor
    public func isPointerInSafeRegion(mouseLocation: CGPoint = NSEvent.mouseLocation) -> Bool {
        if frame.insetBy(dx: -4, dy: -4).contains(mouseLocation) {
            return true
        }
        let activeTriggerRect: CGRect = {
            if let live = resolveTriggerScreenRect?(), !live.isEmpty {
                triggerScreenRect = live
                return live
            }
            return triggerScreenRect
        }()
        if !activeTriggerRect.isEmpty,
           activeTriggerRect.insetBy(dx: -4, dy: -4).contains(mouseLocation) {
            return true
        }
        if let exitPoint = safeCorridorExitPoint,
           ScreenLookSafeCorridor.contains(
               point: mouseLocation,
               from: exitPoint,
               to: frame,
               buffer: safeCorridorBuffer
           ) {
            return true
        }
        return false
    }

    /// Returns `true` when the pointer left the trigger moving away from this floating panel
    /// (never inside the panel or trigger itself), enabling immediate `0ms` dismiss.
    @MainActor
    public func isPointerMovingAwayFromPanel(mouseLocation: CGPoint = NSEvent.mouseLocation) -> Bool {
        guard isShowing, (isVisible || !ordersFront) else { return false }
        if frame.insetBy(dx: -4, dy: -4).contains(mouseLocation) {
            return false
        }
        let activeTriggerRect: CGRect = {
            if let live = resolveTriggerScreenRect?(), !live.isEmpty {
                triggerScreenRect = live
                return live
            }
            return triggerScreenRect
        }()
        if !activeTriggerRect.isEmpty {
            if activeTriggerRect.insetBy(dx: -4, dy: -4).contains(mouseLocation) {
                return false
            }
            // Detect immediate exit across the opposite edge of the trigger from the panel even
            // at t=0ms when `mouseLocation == safeCorridorExitPoint` (zero post-exit displacement).
            switch renderModel.arrowEdge {
            case .top:
                if mouseLocation.y > activeTriggerRect.maxY { return true }
            case .bottom:
                if mouseLocation.y < activeTriggerRect.minY { return true }
            case .leading:
                if mouseLocation.x < activeTriggerRect.minX { return true }
            case .trailing:
                if mouseLocation.x > activeTriggerRect.maxX { return true }
            }
        }
        guard let exitPoint = safeCorridorExitPoint else { return false }
        return ScreenLookSafeCorridor.isMovingAway(
            point: mouseLocation,
            from: exitPoint,
            target: frame,
            arrowEdge: renderModel.arrowEdge
        )
    }

    /// Presents SwiftUI `content` inside this borderless Liquid Glass `PopoverBubbleShape` panel
    /// anchored to `triggerRect` (in AppKit screen coordinates), auto-flipping bottom/top to stay
    /// inside `screen.visibleFrame`, without stealing focus from the parent popover.
    @MainActor
    public func present<Content: View>(
        anchoredTo triggerRect: CGRect,
        preferredArrowEdge: PopoverArrowEdge = .top,
        gap: CGFloat = 4,
        edgeMargin: CGFloat = 8,
        @ViewBuilder content: @escaping () -> Content
    ) {
        triggerScreenRect = triggerRect
        currentPreferredEdge = preferredArrowEdge
        currentGap = gap
        currentEdgeMargin = edgeMargin
        outsideSince = nil
        corridorEnteredAt = nil
        renderModel.arrowEdge = preferredArrowEdge
        renderModel.bodyContent = AnyView(content())

        let chrome = makeChrome()
        let placement = measureAndComputePlacement(for: chrome)
        renderModel.arrowEdge = placement.arrowEdge
        renderModel.arrowOffset = placement.arrowOffset
        renderModel.caretAnchor = placement.caretAnchor

        let shouldReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        renderModel.isVisible = shouldReduceMotion

        let clickThrough = ClickThroughHostingView(rootView: chrome, prefersTransparentBackground: true)
        clickThrough.frame = NSRect(origin: .zero, size: placement.frame.size)
        clickThrough.autoresizingMask = [.width, .height]
        contentView = clickThrough

        configurePopoverWindowProperties()
        setFrame(placement.frame, display: true)
        isShowing = true
        if ordersFront { orderFrontRegardless() }

        if !shouldReduceMotion {
            DispatchQueue.main.async { [weak self] in
                self?.renderModel.isVisible = true
            }
        }
        // The window's shadow follows what is drawn, and little is drawn yet while the panel scales in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.invalidateShadow()
        }

        installOutsideClickMonitors()
        startPointerWatchdog()
    }

    /// Updates live SwiftUI content while the panel is already visible and refits its anchored frame.
    @MainActor
    public func updateContent<Content: View>(@ViewBuilder _ content: () -> Content) {
        guard isShowing else { return }
        renderModel.bodyContent = AnyView(content())
        let placement = measureAndComputePlacement(for: makeChrome())
        renderModel.arrowEdge = placement.arrowEdge
        renderModel.arrowOffset = placement.arrowOffset
        renderModel.caretAnchor = placement.caretAnchor
        if abs(placement.frame.width - frame.width) > 1
            || abs(placement.frame.height - frame.height) > 1
            || abs(placement.frame.minX - frame.minX) > 1
            || abs(placement.frame.minY - frame.minY) > 1 {
            setFrame(placement.frame, display: true)
            invalidateShadow()
        }
    }

    @MainActor
    private func makeChrome() -> HoverPopoverBubbleChrome {
        HoverPopoverBubbleChrome(
            model: renderModel,
            surface: surface,
            onHoverChanged: { [weak self] hovering in
                guard let self else { return }
                if hovering {
                    self.safeCorridorExitPoint = nil
                    self.corridorEnteredAt = nil
                    self.outsideSince = nil
                }
                self.onPointerHoverChanged?(hovering)
            }
        )
    }

    @MainActor
    private func measureAndComputePlacement(for chrome: HoverPopoverBubbleChrome) -> ScreenLookHoverPopoverPlacement {
        let visibleFrame = screenContaining(rect: triggerScreenRect)?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(80, visibleFrame.width - currentEdgeMargin * 2)
        let maxH = max(80, visibleFrame.height - currentEdgeMargin * 2)

        let sizer = NSHostingController(rootView: chrome.environment(\.isBeingMeasured, true))
        sizer.sizingOptions = []
        let fitted = sizer.sizeThatFits(in: CGSize(width: maxW, height: maxH))
        let bubbleSize = CGSize(
            width: max(60, ceil(fitted.width)),
            height: max(44, ceil(fitted.height))
        )

        return ScreenLookHoverPopoverPlacement.compute(
            bubbleSize: bubbleSize,
            triggerRect: triggerScreenRect,
            visibleFrame: visibleFrame,
            preferredArrowEdge: currentPreferredEdge,
            gap: currentGap,
            edgeMargin: currentEdgeMargin
        )
    }

    /// Cleanly dismisses the hover panel and stops the cursor watchdog and event monitors.
    @MainActor
    public func dismissPanel() {
        watchdogTask?.cancel()
        watchdogTask = nil
        outsideSince = nil
        corridorEnteredAt = nil
        safeCorridorExitPoint = nil
        removeOutsideClickMonitors()
        renderModel.isVisible = false
        isShowing = false
        orderOut(nil)
    }

    @MainActor
    private func startPointerWatchdog() {
        watchdogTask?.cancel()
        let intervalMs = max(25, watchdogIntervalMs)
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard let self, !Task.isCancelled, self.isVisible else { return }
                if self.isDismissalPaused?() == true {
                    self.outsideSince = nil
                    self.corridorEnteredAt = nil
                    continue
                }
                let mouse = NSEvent.mouseLocation
                if self.frame.insetBy(dx: -4, dy: -4).contains(mouse) {
                    self.safeCorridorExitPoint = nil
                    self.corridorEnteredAt = nil
                    self.outsideSince = nil
                    continue
                }
                let activeTriggerRect = self.resolveTriggerScreenRect?() ?? self.triggerScreenRect
                if !activeTriggerRect.isEmpty {
                    self.triggerScreenRect = activeTriggerRect
                    if activeTriggerRect.insetBy(dx: -4, dy: -4).contains(mouse) {
                        self.corridorEnteredAt = nil
                        self.outsideSince = nil
                        continue
                    }
                }
                if self.isPointerMovingAwayFromPanel(mouseLocation: mouse) {
                    self.onDismiss?()
                    return
                }
                let now = Date()
                if self.isPointerInSafeRegion(mouseLocation: mouse) {
                    if let entered = self.corridorEnteredAt {
                        if now.timeIntervalSince(entered) * 1000.0 < Double(self.maxCorridorHoldMs) {
                            self.outsideSince = nil
                            continue
                        }
                        // Corridor hold ceiling reached (300ms): dismiss immediately without
                        // stacking another 220ms leaveGraceMs on top.
                        self.onDismiss?()
                        return
                    } else {
                        self.corridorEnteredAt = now
                        self.outsideSince = nil
                        continue
                    }
                }
                if let started = self.outsideSince {
                    if now.timeIntervalSince(started) * 1000.0 >= Double(self.leaveGraceMs) {
                        self.onDismiss?()
                        return
                    }
                } else {
                    self.outsideSince = now
                }
            }
        }
    }

    @MainActor
    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isVisible else { return event }
            let clickScreen = NSEvent.mouseLocation
            let activeTriggerRect = self.resolveTriggerScreenRect?() ?? self.triggerScreenRect
            if !activeTriggerRect.isEmpty {
                self.triggerScreenRect = activeTriggerRect
            }
            let insidePanel = self.frame.contains(clickScreen)
            let insideTrigger = !activeTriggerRect.isEmpty && activeTriggerRect.contains(clickScreen)
            if !insidePanel && !insideTrigger && !self.childContains(clickScreen) {
                self.onDismiss?()
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                let clickScreen = NSEvent.mouseLocation
                let activeTriggerRect = self.resolveTriggerScreenRect?() ?? self.triggerScreenRect
                if !activeTriggerRect.isEmpty {
                    self.triggerScreenRect = activeTriggerRect
                }
                let insidePanel = self.frame.contains(clickScreen)
                let insideTrigger = !activeTriggerRect.isEmpty && activeTriggerRect.contains(clickScreen)
                if !insidePanel && !insideTrigger && !self.childContains(clickScreen) {
                    self.onDismiss?()
                }
            }
        }
    }

    @MainActor
    private func removeOutsideClickMonitors() {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    private func screenContaining(rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let exact = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return exact
        }
        return NSScreen.screens.first(where: { $0.frame.intersects(rect) }) ?? NSScreen.main
    }
}

// MARK: - Invisible Trigger Anchor + SwiftUI ViewModifier

/// Non-hit-testing AppKit anchor view that reports exact screen coordinates of its SwiftUI trigger
/// and tracks `mouseEntered`/`mouseExited` with `.activeAlways` (works reliably inside non-activating
/// menu-bar `NSPanel` windows).
private final class ScreenLookHoverAnchorNSView: NSView {
    var onMouseEntered: ((CGRect) -> Void)?
    var onMouseExited: ((CGPoint) -> Void)?
    var onScreenRectResolved: ((CGRect) -> Void)?

    private var hoverTrackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let rect = currentScreenRect() {
            onScreenRectResolved?(rect)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let rect = currentScreenRect() {
            onScreenRectResolved?(rect)
        }
    }

    override func layout() {
        super.layout()
        if let rect = currentScreenRect() {
            onScreenRectResolved?(rect)
        }
    }

    func currentScreenRect() -> CGRect? {
        guard let window, bounds.width > 0, bounds.height > 0 else { return nil }
        let inWindow = convert(bounds, to: nil)
        return window.convertToScreen(inWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        if let rect = currentScreenRect() {
            onScreenRectResolved?(rect)
            onMouseEntered?(rect)
        }
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?(NSEvent.mouseLocation)
    }
}

private struct ScreenLookHoverAnchorRepresentable: NSViewRepresentable {
    let onAttach: (ScreenLookHoverAnchorNSView) -> Void
    let onMouseEntered: (CGRect) -> Void
    let onMouseExited: (CGPoint) -> Void
    let onScreenRectResolved: (CGRect) -> Void

    func makeNSView(context: Context) -> ScreenLookHoverAnchorNSView {
        let view = ScreenLookHoverAnchorNSView(frame: .zero)
        view.onMouseEntered = onMouseEntered
        view.onMouseExited = onMouseExited
        view.onScreenRectResolved = onScreenRectResolved
        onAttach(view)
        return view
    }

    func updateNSView(_ nsView: ScreenLookHoverAnchorNSView, context: Context) {
        nsView.onMouseEntered = onMouseEntered
        nsView.onMouseExited = onMouseExited
        nsView.onScreenRectResolved = onScreenRectResolved
        onAttach(nsView)
    }
}

@MainActor
private final class ScreenLookHoverPopoverInstanceController: ObservableObject {
    fileprivate var panel: ScreenLookHoverPopoverPanel?
    weak var anchorView: ScreenLookHoverAnchorNSView?
    private var lastTriggerRect: CGRect = .zero
    private var lastExternalPinMutationTime: CFAbsoluteTime = 0
    private var latestContentBuilder: () -> AnyView = { AnyView(EmptyView()) }

    func attachAnchorView(_ view: ScreenLookHoverAnchorNSView) {
        anchorView = view
        if let rect = view.currentScreenRect(), !rect.isEmpty {
            lastTriggerRect = rect
            panel?.triggerScreenRect = rect
        }
    }

    func resolvedTriggerRect() -> CGRect {
        if let rect = anchorView?.currentScreenRect(), !rect.isEmpty {
            lastTriggerRect = rect
            panel?.triggerScreenRect = rect
            return rect
        }
        return lastTriggerRect
    }

    func setLatestContent<Content: View>(_ content: @escaping () -> Content) {
        latestContentBuilder = { AnyView(content()) }
        // The panel knows whether it is showing.
        panel?.updateContent { AnyView(content()) }
    }

    func updateTriggerRect(_ rect: CGRect) {
        guard !rect.isEmpty else { return }
        lastTriggerRect = rect
        panel?.triggerScreenRect = rect
    }

    func markExternalPinMutation() {
        lastExternalPinMutationTime = CFAbsoluteTimeGetCurrent()
    }

    var shouldSuppressTapToggleAfterExternalPinMutation: Bool {
        CFAbsoluteTimeGetCurrent() - lastExternalPinMutationTime < 0.05
    }

    func recordTriggerExit(at screenPoint: CGPoint) {
        panel?.safeCorridorExitPoint = screenPoint
    }

    func isPointerProtected() -> Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.isPointerInSafeRegion()
    }

    func isPointerMovingAway() -> Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.isPointerMovingAwayFromPanel()
    }

    var isPanelVisible: Bool {
        panel?.isVisible == true
    }

    func present(
        id: String,
        group: ScreenLookHoverPopoverGroup,
        arrowEdge: PopoverArrowEdge
    ) {
        let rect = resolvedTriggerRect()
        guard !rect.isEmpty else {
            // Do not leave `group.activeID` / `group.pinnedID` wedged when anchor has no layout yet.
            group.dismiss(id: id, recordWarmTimestamp: false)
            return
        }
        let targetPanel = panel ?? ScreenLookHoverPopoverPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 120))
        panel = targetPanel
        targetPanel.leaveGraceMs = group.leaveGraceMs
        targetPanel.resolveTriggerScreenRect = { [weak self] in
            self?.resolvedTriggerRect()
        }
        targetPanel.onDismiss = { [weak group] in
            group?.dismiss(id: id, recordWarmTimestamp: true)
        }
        targetPanel.onPointerHoverChanged = { [weak group] inside in
            group?.notifyPointerInsidePanel(inside, id: id)
        }
        targetPanel.isDismissalPaused = { [weak group] in
            guard let group else { return false }
            return group.isInteracting || group.pinnedID == id || group.hasChild
        }
        targetPanel.childContains = { [weak group] point in group?.submenu.containsClick(point) == true }
        targetPanel.surface = group.surface
        targetPanel.ordersFront = group.ordersPanelFront
        targetPanel.ignoresEvent = group.ignoresEvent
        // A window of its own follows macOS. This one is as light or dark as the window it opened from.
        targetPanel.appearance = anchorView?.window?.effectiveAppearance
        let builder = latestContentBuilder
        targetPanel.present(
            anchoredTo: rect,
            preferredArrowEdge: arrowEdge,
            content: builder
        )
        // Above whatever it opened from: a card can sit higher than a popover does, and would cover its own list.
        if let host = anchorView?.window, host.level.rawValue >= targetPanel.level.rawValue {
            targetPanel.level = NSWindow.Level(rawValue: host.level.rawValue + 1)
        }
        // Opened from the keyboard, its rows can be reached from the keyboard too.
        if group.ordersPanelFront, group.pinnedID == id, NSApp.currentEvent?.type == .keyDown {
            targetPanel.makeKey()
        }
    }

    func dismiss() {
        panel?.dismissPanel()
    }
}

private struct ScreenLookHoverPopoverModifier<PopoverContent: View>: ViewModifier {
    let id: String
    @ObservedObject var group: ScreenLookHoverPopoverGroup
    let arrowEdge: PopoverArrowEdge
    let isClickPinned: Binding<Bool>?
    let enabled: Bool
    let handlesTap: Bool
    let contentStamp: AnyHashable?
    let popoverContent: () -> PopoverContent

    @StateObject private var controller = ScreenLookHoverPopoverInstanceController()
    @Environment(\.isBeingMeasured) private var isBeingMeasured

    func body(content: Content) -> some View {
        let base = content
            .contentShape(Rectangle())
            .background {
                if enabled {
                    ScreenLookHoverAnchorRepresentable(
                        onAttach: { view in
                            controller.attachAnchorView(view)
                        },
                        onMouseEntered: { rect in
                            // Bind the actual trigger before beginning a nested hover.
                            registerWithGroup()
                            controller.updateTriggerRect(rect)
                            controller.setLatestContent(popoverContent)
                            group.beginHover(id: id)
                        },
                        onMouseExited: { exitPoint in
                            controller.recordTriggerExit(at: exitPoint)
                            group.endHover(id: id)
                        },
                        onScreenRectResolved: { rect in
                            controller.updateTriggerRect(rect)
                            controller.setLatestContent(popoverContent)
                        }
                    )
                }
            }
            .onHover { hovering in
                guard enabled else { return }
                if hovering {
                    registerWithGroup()
                    _ = controller.resolvedTriggerRect()
                    controller.setLatestContent(popoverContent)
                    group.beginHover(id: id)
                } else {
                    controller.recordTriggerExit(at: NSEvent.mouseLocation)
                    group.endHover(id: id)
                }
            }

        Group {
            if handlesTap {
                base.simultaneousGesture(
                    TapGesture().onEnded {
                        guard enabled else { return }
                        if isClickPinned != nil && controller.shouldSuppressTapToggleAfterExternalPinMutation {
                            return
                        }
                        _ = controller.resolvedTriggerRect()
                        controller.setLatestContent(popoverContent)
                        group.toggleClickPin(id: id)
                    }
                )
                .accessibilityAction {
                    controller.setLatestContent(popoverContent)
                    group.toggleClickPin(id: id)
                }
            } else {
                // The button does it all by itself, for a click and for a screen reader alike.
                base
            }
        }
            .onAppear {
                guard !isBeingMeasured else { return }
                controller.setLatestContent(popoverContent)
                registerWithGroup()
                if isClickPinned?.wrappedValue == true {
                    group.setClickPinned(true, id: id)
                }
            }
            .onDisappear {
                guard !isBeingMeasured else { return }
                controller.dismiss()
                group.unregister(id: id)
            }
            .onChange(of: group.activeID) { _, newActive in
                if newActive == id {
                    controller.setLatestContent(popoverContent)
                }
            }
            .onChange(of: contentStamp) { _, _ in
                controller.setLatestContent(popoverContent)
            }
            .onChange(of: group.pinnedID) { _, newPinned in
                guard let binding = isClickPinned else { return }
                let shouldBePinned = (newPinned == id)
                if binding.wrappedValue != shouldBePinned {
                    binding.wrappedValue = shouldBePinned
                }
            }
            .onChange(of: isClickPinned?.wrappedValue ?? false) { _, newValue in
                guard isClickPinned != nil else { return }
                controller.markExternalPinMutation()
                controller.setLatestContent(popoverContent)
                group.setClickPinned(newValue, id: id)
            }
    }

    private func registerWithGroup() {
        group.register(
            id: id,
            // No content is set here: this closure holds the view as it was when it appeared, and would put its old
            // values back over what the hover or the last change just set.
            onPresent: {
                controller.present(
                    id: id,
                    group: group,
                    arrowEdge: arrowEdge
                )
            },
            onDismiss: {
                controller.dismiss()
            },
            isPointerProtected: {
                controller.isPointerProtected()
            },
            isPointerMovingAway: {
                controller.isPointerMovingAway()
            },
            containsClick: { controller.panel?.frame.contains($0) == true },
            isPanelVisible: {
                controller.isPanelVisible
            }
        )
    }
}

private struct ScreenLookScreenHoverModifier: ViewModifier {
    let enabled: Bool
    let onChange: (Bool, CGRect) -> Void
    @State private var lastRect: CGRect = .zero
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                if enabled {
                    ScreenLookHoverAnchorRepresentable(
                        onAttach: { view in
                            if let rect = view.currentScreenRect(), !rect.isEmpty {
                                lastRect = rect
                            }
                        },
                        onMouseEntered: { rect in
                            lastRect = rect
                            isHovering = true
                            onChange(true, rect)
                        },
                        onMouseExited: { _ in
                            isHovering = false
                            onChange(false, lastRect)
                        },
                        onScreenRectResolved: { rect in
                            lastRect = rect
                        }
                    )
                    .onDisappear {
                        if isHovering {
                            isHovering = false
                            onChange(false, lastRect)
                        }
                    }
                }
            }
            .onDisappear {
                if isHovering {
                    isHovering = false
                    onChange(false, lastRect)
                }
            }
    }
}

public extension EnvironmentValues {
    /// True in the copy of a panel's content that only tells its size. It comes and goes beside the real one,
    /// so what appears and disappears in it must not sign anything on or off.
    @Entry var isBeingMeasured = false
}

public extension View {
    /// Reports pointer enter/exit along with the trigger's exact AppKit screen-space `CGRect`,
    /// using an `.activeAlways` tracking area that works reliably inside non-activating menu-bar
    /// panels (e.g., to peek a live wall or auxiliary panel on hover).
    func screenLookScreenHover(
        enabled: Bool = true,
        onChange: @escaping (Bool, CGRect) -> Void
    ) -> some View {
        modifier(ScreenLookScreenHoverModifier(enabled: enabled, onChange: onChange))
    }

    /// Attaches a canonical borderless Liquid Glass hover-and-click popover anchored directly to
    /// this trigger view with Floating-UI safe-corridor mouse handoff (`8pt` slack, `300ms` corridor
    /// ceiling, `0ms` away-from-panel dismiss), `65ms` cold dwell / `0ms` warm sibling switch,
    /// `220ms` leave grace, `45ms` real-cursor watchdog, and click-to-pin.
    /// An open panel is drawn and measured again when `contentStamp` changes: pass what its content is made from.
    func screenLookHoverPopover<Content: View>(
        id: String,
        group: ScreenLookHoverPopoverGroup,
        arrowEdge: PopoverArrowEdge = .top,
        isClickPinned: Binding<Bool>? = nil,
        enabled: Bool = true,
        handlesTap: Bool = true,
        contentStamp: AnyHashable? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(
            ScreenLookHoverPopoverModifier(
                id: id,
                group: group,
                arrowEdge: arrowEdge,
                isClickPinned: isClickPinned,
                enabled: enabled,
                handlesTap: handlesTap,
                contentStamp: contentStamp,
                popoverContent: content
            )
        )
    }
}
#endif
