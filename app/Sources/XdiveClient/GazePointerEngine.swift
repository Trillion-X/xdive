// Tier-1 MIT/Apache-2.0 Eye Gaze Pointer Engine, Decide-Once ClickableProbe,
// and Toggleable ON/OFF Live Eye Cursor State (wired into existing Overlay.swift — ZERO 2nd overlay window!).
//
// Adopted Tier-1 mechanisms:
// - Isotropic 2D vector-speed 1-Euro filter (`paarth-r__jarvis` MIT / `casiez/OneEuroFilter` BSD-3)
// - 1.5 s `targetHistory` 80 ms pre-onset rollback, 200 ms post-click freeze, `yieldToMouse` (>12 pt / 600 ms),
//   and 2.5 s stuck-drag watchdog (`ydisli__nod` MIT)
// - Off-main-thread Decide-Once `GazeClickableProbe` with 0.15 s AX timeout, own-PID/own-window skip,
//   `isCompact()` Electron container filter (`<= 600 x 240`, area `<= 90_000`), and `NSCursor.pointingHand` fallback
//   (`m-afham__AirCursor` MIT)
// - Open-DATA eye cursor skins (`reticle`, `soft_dot`, `halo_ring`, or custom skin IDs — zero closed enums!)
// - 5-point 5-second quick calibration saving JSON-only calibration to `~/.xdive/gaze-calibration.json` (zero pickle!)

import AppKit
import ApplicationServices
import Combine
import Foundation
import SharedCameraBus
import SwiftUI

// MARK: - 1. Isotropic 2D Vector-Speed 1-Euro Filter (`paarth-r__jarvis` MIT)

public struct GazeOneEuroFilter2D: Sendable {
    public var minCutoffHz: Double
    public var beta: Double
    public var dCutoffHz: Double
    public var saccadeVelocityPxPerSec: Double

    private var filtered: CGPoint?
    private var velocity: CGPoint = .zero
    private var lastTimeMs: Double?
    public private(set) var isSaccade: Bool = false

    public init(
        minCutoffHz: Double = 0.9,
        beta: Double = 0.012,
        dCutoffHz: Double = 1.0,
        saccadeVelocityPxPerSec: Double = 1400.0
    ) {
        self.minCutoffHz = minCutoffHz
        self.beta = beta
        self.dCutoffHz = dCutoffHz
        self.saccadeVelocityPxPerSec = saccadeVelocityPxPerSec
    }

    public mutating func reset() {
        filtered = nil
        velocity = .zero
        lastTimeMs = nil
        isSaccade = false
    }

    private static func alpha(cutoffHz: Double, dtSec: Double) -> Double {
        let cutoff = max(1e-4, cutoffHz)
        let tau = 1.0 / (2.0 * Double.pi * cutoff)
        return 1.0 / (1.0 + tau / max(1e-6, dtSec))
    }

    public mutating func filter(_ point: CGPoint, atMs timeMs: Double) -> CGPoint {
        guard let prev = filtered, let prevMs = lastTimeMs else {
            filtered = point
            velocity = .zero
            lastTimeMs = timeMs
            isSaccade = false
            return point
        }
        let dtSec = (timeMs - prevMs) / 1000.0
        guard dtSec > 1e-6 else { return prev }
        lastTimeMs = timeMs

        let vx = Double(point.x - prev.x) / dtSec
        let vy = Double(point.y - prev.y) / dtSec
        let rawSpeed = hypot(vx, vy)
        if saccadeVelocityPxPerSec > 0 && rawSpeed >= saccadeVelocityPxPerSec {
            filtered = point
            velocity = CGPoint(x: vx, y: vy)
            isSaccade = true
            return point
        }

        isSaccade = false
        let aD = Self.alpha(cutoffHz: dCutoffHz, dtSec: dtSec)
        let dx = aD * vx + (1.0 - aD) * Double(velocity.x)
        let dy = aD * vy + (1.0 - aD) * Double(velocity.y)
        velocity = CGPoint(x: dx, y: dy)

        let speed = hypot(dx, dy)
        let cutoff = minCutoffHz + beta * speed
        let a = Self.alpha(cutoffHz: cutoff, dtSec: dtSec)
        let out = CGPoint(
            x: a * Double(point.x) + (1.0 - a) * Double(prev.x),
            y: a * Double(point.y) + (1.0 - a) * Double(prev.y)
        )
        filtered = out
        return out
    }
}

// MARK: - 2. 1.5s TargetHistory Pre-Onset Rollback + Yield-to-Mouse + Stuck-Drag Watchdog (`ydisli__nod` MIT)

public struct GazeTargetHistory: Sendable {
    public struct Sample: Equatable, Sendable {
        public let timeMs: Double
        public let point: CGPoint
        public let confidence: Double
    }

    public var historyMs: Double
    public var anchorLookbackMs: Double
    public var maxFreezeMs: Double
    public var freezeAfterClickMs: Double
    public var yieldDeltaPt: Double
    public var yieldMs: Double
    public var stuckDragWatchdogMs: Double

    private var samples: [Sample] = []
    public private(set) var frozenPoint: CGPoint?
    private var freezeUntilMs: Double = -.infinity
    private var yieldUntilMs: Double = -.infinity
    private var lastMousePoint: CGPoint?
    private var dragStartedMs: Double?

    public init(
        historyMs: Double = 1500.0,
        anchorLookbackMs: Double = 80.0,
        maxFreezeMs: Double = 1200.0,
        freezeAfterClickMs: Double = 200.0,
        yieldDeltaPt: Double = 12.0,
        yieldMs: Double = 600.0,
        stuckDragWatchdogMs: Double = 2500.0
    ) {
        self.historyMs = historyMs
        self.anchorLookbackMs = anchorLookbackMs
        self.maxFreezeMs = maxFreezeMs
        self.freezeAfterClickMs = freezeAfterClickMs
        self.yieldDeltaPt = yieldDeltaPt
        self.yieldMs = yieldMs
        self.stuckDragWatchdogMs = stuckDragWatchdogMs
    }

    public mutating func push(point: CGPoint, atMs timeMs: Double, confidence: Double = 1.0) {
        samples.append(Sample(timeMs: timeMs, point: point, confidence: confidence))
        let cutoff = timeMs - historyMs
        if let firstKeep = samples.firstIndex(where: { $0.timeMs >= cutoff }), firstKeep > 0 {
            samples.removeFirst(firstKeep)
        }
    }

    /// Rewind to the recorded gaze point at `targetMs` (used for `t_onset - 80 ms` pre-blink rollback).
    public func anchor(atMs targetMs: Double) -> CGPoint? {
        guard !samples.isEmpty else { return nil }
        var chosen: CGPoint?
        for sample in samples {
            if sample.timeMs <= targetMs {
                chosen = sample.point
            } else {
                break
            }
        }
        return chosen ?? samples.first?.point
    }

    @discardableResult
    public mutating func freezeForOnset(atMs onsetMs: Double, lookbackMs: Double? = nil) -> CGPoint? {
        let lb = lookbackMs ?? anchorLookbackMs
        guard let pt = anchor(atMs: onsetMs - lb) else { return nil }
        frozenPoint = pt
        freezeUntilMs = onsetMs + maxFreezeMs
        return pt
    }

    public mutating func freezeAfterClick(atMs clickMs: Double, anchor: CGPoint? = nil) {
        if let anchor { frozenPoint = anchor }
        freezeUntilMs = max(freezeUntilMs, clickMs + freezeAfterClickMs)
    }

    public mutating func releaseFreeze() {
        frozenPoint = nil
        freezeUntilMs = -.infinity
    }

    public func isFrozen(atMs nowMs: Double) -> Bool {
        frozenPoint != nil && nowMs < freezeUntilMs
    }

    @discardableResult
    public mutating func notePhysicalMouse(at point: CGPoint, nowMs: Double) -> Bool {
        guard let prev = lastMousePoint else {
            lastMousePoint = point
            return false
        }
        let dist = hypot(Double(point.x - prev.x), Double(point.y - prev.y))
        lastMousePoint = point
        if dist > yieldDeltaPt {
            yieldUntilMs = nowMs + yieldMs
            return true
        }
        return false
    }

    public func isYieldedToMouse(atMs nowMs: Double) -> Bool {
        nowMs < yieldUntilMs
    }

    public mutating func beginDrag(atMs nowMs: Double) {
        dragStartedMs = nowMs
    }

    public mutating func endDrag() {
        dragStartedMs = nil
    }

    public mutating func checkStuckDragTimeout(atMs nowMs: Double) -> Bool {
        guard let started = dragStartedMs else { return false }
        if (nowMs - started) >= stuckDragWatchdogMs {
            dragStartedMs = nil
            return true
        }
        return false
    }
}

// MARK: - 3. Hardened Decide-Once ClickableProbe (`m-afham__AirCursor` MIT)

public struct GazeSnapTarget: Equatable, Sendable {
    public let frame: CGRect
    public let role: String
    public let title: String
    public let clickable: Bool
    public let cachedAtMs: Double

    public var center: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }

    public init(frame: CGRect, role: String, title: String = "", clickable: Bool = true, cachedAtMs: Double = 0) {
        self.frame = frame
        self.role = role
        self.title = title
        self.clickable = clickable
        self.cachedAtMs = cachedAtMs
    }
}

/// Off-main-thread Decide-Once AX clickable probe with 0.15s messaging timeout, own-PID & own-window skip,
/// compact Electron container filter (`<= 600 x 240`, area `<= 90_000`), and cached invalidation
/// (`focus_change`, `layout_change`, `window_move`, `scroll_end`, `500ms_stale`) — never walks AX at 60 Hz!
public final class GazeClickableProbe: @unchecked Sendable {
    private static let workerQueue = DispatchQueue(label: "xdive.gaze.clickable-probe", qos: .userInitiated)

    public static let clickableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXDisclosureTriangle",
        "AXTextField", "AXTextArea", "AXComboBox", "AXDockItem", "AXSegment", "AXTab",
    ]

    public static let boundaryRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXWebArea", "AXScrollArea", "AXSheet", "AXDrawer",
    ]

    public static let compactMaxWidth: CGFloat = 600
    public static let compactMaxHeight: CGFloat = 240
    public static let compactMaxArea: CGFloat = 90_000
    public static let defaultCacheTTLMs: Double = 500.0
    public static let defaultSnapRadiusPx: CGFloat = 56.0
    public static let defaultAmbiguityMargin: Double = 0.08

    private let cacheLock = NSLock()
    private var cachedTargets: [GazeSnapTarget] = []
    private var cacheBuiltAtMs: Double = -.infinity
    private var cacheRevision: UInt64 = 0

    public init() {}

    /// Pure geometry gate rejecting oversized Electron/web panels masquerading as pressable buttons.
    public static func isCompact(size: CGSize) -> Bool {
        size.width > 0 && size.height > 0
            && size.width <= compactMaxWidth
            && size.height <= compactMaxHeight
            && (size.width * size.height) <= compactMaxArea
    }

    /// Decide-Once cache write (called on focus/layout/window-move/scroll-end or fresh probe).
    public func replaceCache(targets: [GazeSnapTarget], atMs nowMs: Double) {
        cacheLock.lock()
        cachedTargets = targets
        cacheBuiltAtMs = nowMs
        cacheRevision &+= 1
        cacheLock.unlock()
    }

    /// Explicit Decide-Once invalidation hook (`focus_change`, `layout_change`, `window_move`, `scroll_end`).
    public func invalidate(reason: String = "layout_change") {
        _ = reason
        cacheLock.lock()
        cachedTargets.removeAll()
        cacheBuiltAtMs = -.infinity
        cacheRevision &+= 1
        cacheLock.unlock()
    }

    public func isCacheFresh(atMs nowMs: Double, ttlMs: Double = defaultCacheTTLMs) -> Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return !cachedTargets.isEmpty && (nowMs - cacheBuiltAtMs) <= ttlMs
    }

    /// Sub-0.2ms Decide-Once lookup against cached interactive AX targets with ambiguity guard.
    /// Returns `nil` when no target is within `snapRadiusPx` OR when top-2 targets tie within `ambiguityMargin`.
    public func snapCachedTarget(
        near gazePoint: CGPoint,
        atMs nowMs: Double,
        snapRadiusPx: CGFloat = defaultSnapRadiusPx,
        ambiguityMargin: Double = defaultAmbiguityMargin,
        ttlMs: Double = defaultCacheTTLMs
    ) -> GazeSnapTarget? {
        cacheLock.lock()
        let fresh = (nowMs - cacheBuiltAtMs) <= ttlMs
        let snapshot = fresh ? cachedTargets : []
        cacheLock.unlock()
        guard !snapshot.isEmpty else { return nil }

        var scored: [(target: GazeSnapTarget, score: Double, dist: CGFloat)] = []
        for target in snapshot where target.clickable {
            let clampedX = min(max(gazePoint.x, target.frame.minX), target.frame.maxX)
            let clampedY = min(max(gazePoint.y, target.frame.minY), target.frame.maxY)
            let dist = hypot(gazePoint.x - clampedX, gazePoint.y - clampedY)
            guard dist <= snapRadiusPx else { continue }
            let inside = target.frame.contains(gazePoint)
            let prox = max(0.0, 1.0 - Double(dist / max(1.0, snapRadiusPx)))
            let score = 0.70 * prox + (inside ? 0.30 : 0.0)
            scored.append((target, score, dist))
        }
        guard !scored.isEmpty else { return nil }
        scored.sort { a, b in
            if abs(a.score - b.score) > 1e-6 { return a.score > b.score }
            return a.dist < b.dist
        }
        if scored.count >= 2 && (scored[0].score - scored[1].score) < ambiguityMargin {
            return nil
        }
        return scored[0].target
    }

    /// Off-main-thread AX clickable check (skips own app windows & own PID to prevent AppKit/SwiftUI deadlock).
    @MainActor
    public func probeAsync(at point: CGPoint, completion: @escaping @MainActor (Bool) -> Void) {
        if Self.isOwnWindow(at: point) {
            let hand = Self.cursorLooksClickable()
            DispatchQueue.main.async { completion(hand) }
            return
        }
        Self.workerQueue.async {
            let verdict = Self.accessibilityVerdict(at: point)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(verdict ?? Self.cursorLooksClickable())
                }
            }
        }
    }

    private static func accessibilityVerdict(at point: CGPoint) -> Bool? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success,
              var element = hit else { return nil }

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        if pid == getpid() { return nil }

        for depth in 0..<4 {
            let role = copyStringAttr(element, kAXRoleAttribute) ?? ""
            if boundaryRoles.contains(role) { break }
            if clickableRoles.contains(role) { return true }
            if depth <= 2, supportsPress(element), let sz = copySizeAttr(element), isCompact(size: sz) {
                return true
            }
            guard let parent = copyParent(element) else { break }
            element = parent
        }
        return false
    }

    private static func copyStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func copySizeAttr(_ el: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &sz) ? sz : nil
    }

    private static func copyParent(_ el: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func supportsPress(_ el: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success,
              let actions = names as? [String] else { return false }
        return actions.contains(kAXPressAction)
    }

    @MainActor
    private static func isOwnWindow(at quartzPoint: CGPoint) -> Bool {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let cocoaPoint = NSPoint(x: quartzPoint.x, y: primaryHeight - quartzPoint.y)
        let num = NSWindow.windowNumber(at: cocoaPoint, belowWindowWithWindowNumber: 0)
        return NSApp.window(withWindowNumber: num) != nil
    }

    @MainActor
    private static func cursorLooksClickable() -> Bool {
        guard let current = NSCursor.currentSystem else { return false }
        let hand = NSCursor.pointingHand
        return current.hotSpot == hand.hotSpot && current.image.size == hand.image.size
    }
}

// MARK: - 4. Open-DATA Toggleable Eye Cursor State & 5-Point 5-Second Calibration (ZERO Closed Enums!)

public struct GazeCursorSkinOption: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let accentHex: String
    public let radiusPx: Double
    public let strokeWidthPx: Double
    public let dotRadiusPx: Double
    public let hasGlow: Bool

    public init(
        id: String,
        label: String,
        accentHex: String = "#22D3EE",
        radiusPx: Double = 18.0,
        strokeWidthPx: Double = 2.0,
        dotRadiusPx: Double = 2.5,
        hasGlow: Bool = false
    ) {
        self.id = id
        self.label = label
        self.accentHex = accentHex
        self.radiusPx = radiusPx
        self.strokeWidthPx = strokeWidthPx
        self.dotRadiusPx = dotRadiusPx
        self.hasGlow = hasGlow
    }

    public static let defaultSkins: [GazeCursorSkinOption] = [
        GazeCursorSkinOption(id: "reticle", label: "Fovea Reticle", accentHex: "#22D3EE", radiusPx: 18, strokeWidthPx: 2.0, dotRadiusPx: 2.5, hasGlow: false),
        GazeCursorSkinOption(id: "soft_dot", label: "Soft Dot", accentHex: "#06B6D4", radiusPx: 0, strokeWidthPx: 1.0, dotRadiusPx: 4.5, hasGlow: false),
        GazeCursorSkinOption(id: "halo_ring", label: "Halo Ring", accentHex: "#A5B4FC", radiusPx: 14, strokeWidthPx: 1.5, dotRadiusPx: 0, hasGlow: true),
    ]
}

/// Turns where the eyes seem to point into where they do: x' and y' are each `a*x + b*y + c`.
public struct GazeCorrection: Codable, Equatable, Sendable {
    public var x: [Double]
    public var y: [Double]

    public init(x: [Double], y: [Double]) {
        self.x = x
        self.y = y
    }

    public func apply(_ p: CGPoint) -> CGPoint {
        func line(_ k: [Double]) -> Double { k[0] * p.x + k[1] * p.y + k[2] }
        return CGPoint(x: line(x), y: line(y))
    }

    /// The best fit for these pairs; nil when the eyes didn't move enough with the dots to tell.
    public static func fit(_ pairs: [(seen: CGPoint, target: CGPoint)]) -> GazeCorrection? {
        guard pairs.count >= 3 else { return nil }
        let n = Double(pairs.count)
        let mx = pairs.reduce(0) { $0 + $1.seen.x } / n, my = pairs.reduce(0) { $0 + $1.seen.y } / n
        var xx = 0.0, xy = 0.0, yy = 0.0
        for p in pairs {
            let dx = p.seen.x - mx, dy = p.seen.y - my
            xx += dx * dx
            xy += dx * dy
            yy += dy * dy
        }
        let det = xx * yy - xy * xy
        guard xx / n > 25, yy / n > 25, det > 0.01 * xx * yy else { return nil }
        func solve(_ want: (CGPoint) -> Double) -> [Double] {
            let mean = pairs.reduce(0) { $0 + want($1.target) } / n
            let sx = pairs.reduce(0) { $0 + ($1.seen.x - mx) * (want($1.target) - mean) }
            let sy = pairs.reduce(0) { $0 + ($1.seen.y - my) * (want($1.target) - mean) }
            let a = (sx * yy - sy * xy) / det, b = (sy * xx - sx * xy) / det
            return [a, b, mean - a * mx - b * my]
        }
        return GazeCorrection(x: solve { $0.x }, y: solve { $0.y })
    }

    /// How far off it is on a dot it wasn't fitted to, averaged over the dots.
    public static func meanError(_ pairs: [(seen: CGPoint, target: CGPoint)]) -> Double? {
        var total = 0.0
        for i in pairs.indices {
            var others = pairs
            let left = others.remove(at: i)
            guard let fit = fit(others) else { return nil }
            let at = fit.apply(left.seen)
            total += hypot(at.x - left.target.x, at.y - left.target.y)
        }
        return pairs.isEmpty ? nil : total / Double(pairs.count)
    }
}

/// A finished calibration. Files from before it was measured have no `correction` and don't load.
public struct GazeCalibrationReceipt: Codable, Equatable, Sendable {
    public var schema = "trillion.gaze-calibration.v2"
    public let pointCount: Int
    public let meanErrorPx: Double
    public let correction: GazeCorrection
    public let calibratedAtISO: String

    private enum CodingKeys: String, CodingKey {
        case schema, correction
        case pointCount = "point_count"
        case meanErrorPx = "mean_error_px"
        case calibratedAtISO = "calibrated_at"
    }

    public init(pointCount: Int, meanErrorPx: Double, correction: GazeCorrection, calibratedAtISO: String) {
        self.pointCount = pointCount
        self.meanErrorPx = meanErrorPx
        self.correction = correction
        self.calibratedAtISO = calibratedAtISO
    }

    /// Farther off than this and a click would land on something else.
    public static let clickErrorLimitPx = 120.0
    public var canClick: Bool { meanErrorPx <= Self.clickErrorLimitPx }
}

public struct GazeCalibrationStage {
    public static let idle = "idle"
    public static let settling = "settling"
    public static let locking = "locking"
    public static let confirmed = "confirmed"
    public static let completed = "completed"
    /// The eyes weren't seen well enough to measure; the last calibration stays.
    public static let failed = "failed"
}

public struct GazeCalibrationTarget: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let normalizedPoint: CGPoint

    public init(id: String, label: String, normalizedPoint: CGPoint) {
        self.id = id
        self.label = label
        self.normalizedPoint = normalizedPoint
    }
}

public struct GazeCalibrationTiming: Equatable, Sendable {
    /// Grace period after target glides to a new location so the eyes settle before lock-on starts.
    public var settleGraceSeconds: Double
    /// Lock-on dwell duration while the circular progress ring animates from 0 -> 1.
    public var lockOnDwellSeconds: Double
    /// Crisp checkmark confirmation pulse before smoothly gliding to the next point.
    public var confirmPulseSeconds: Double
    /// Final "Calibrated" checkmark banner duration before fading out cleanly.
    public var completeBannerSeconds: Double

    public init(
        settleGraceSeconds: Double = 0.50,
        lockOnDwellSeconds: Double = 1.60,
        confirmPulseSeconds: Double = 0.35,
        completeBannerSeconds: Double = 0.80
    ) {
        self.settleGraceSeconds = max(0.40, settleGraceSeconds)
        self.lockOnDwellSeconds = max(1.40, lockOnDwellSeconds)
        self.confirmPulseSeconds = max(0.20, confirmPulseSeconds)
        self.completeBannerSeconds = max(0.40, completeBannerSeconds)
    }

    public static let `default` = GazeCalibrationTiming()

    public var perPointTotalSeconds: Double {
        settleGraceSeconds + lockOnDwellSeconds + confirmPulseSeconds
    }
}

/// Canonical live eye-gaze cursor & 5-point spotlight calibration state consumed directly by the ONE existing
/// `OverlayRootView` in `Overlay.swift` (ZERO 2nd overlay window!).
///
/// Key Invariant (CSSOT G6):
/// `gazeEnabled` (perception + blinks + gestures) and `showGazeCursor` (visual reticle pixels) are
/// strictly independent. Turning `showGazeCursor` OFF hides 100% of cursor pixels while live gaze
/// coordinates, 80ms pre-onset rollback, blinks, and combos stay active — and toggling ON restores
/// immediately on the next frame with 0 ms sensor warm-up.
@MainActor
public final class GazeCursorState: ObservableObject {
    public static let shared = GazeCursorState()

    /// Master switch for eye-gaze tracking & blink/face gesture evaluation.
    @Published public var gazeEnabled: Bool = false
    /// Independent visual toggle for the live eye cursor reticle (`ON / OFF` anytime; blinks & gaze keep running when OFF!).
    @Published public var showGazeCursor: Bool = false
    /// Open-DATA skin ID (`reticle`, `soft_dot`, `halo_ring`, `gaze-fovea-ring`, or any custom JSON skin ID).
    @Published public var activeSkinID: String = "reticle"
    /// Available open-DATA skins loaded from `cursor-collection.json` + user overrides.
    @Published public var availableSkins: [GazeCursorSkinOption] = GazeCursorSkinOption.defaultSkins
    /// Live smoothed global screen point (Quartz top-left coordinates); updates EVEN WHEN `showGazeCursor == false`!
    @Published public var livePoint: CGPoint?
    /// Snapped AX target frame (when Decide-Once `ClickableProbe` finds a clean non-ambiguous target).
    @Published public var snappedTargetFrame: CGRect?
    /// True during pre-onset freeze (e.g. while a hard blink or wink is forming).
    @Published public var isFrozenForOnset: Bool = false
    /// Continuous `[0..1]` blink-hold / dwell progress ring.
    @Published public var holdProgress: Double = 0.0
    /// True when the eye cursor overlay pixels should actually be drawn on the existing `OverlayPanel`.
    public var shouldRenderCursorPixels: Bool {
        gazeEnabled && showGazeCursor && livePoint != nil
    }

    // 5-point guided spotlight calibration overlay state (drawn inside the SAME existing `OverlayPanel`!)
    public static let fivePointTargets: [GazeCalibrationTarget] = [
        GazeCalibrationTarget(id: "center", label: "Center", normalizedPoint: CGPoint(x: 0.50, y: 0.50)),
        GazeCalibrationTarget(id: "top_left", label: "Top-Left", normalizedPoint: CGPoint(x: 0.12, y: 0.14)),
        GazeCalibrationTarget(id: "top_right", label: "Top-Right", normalizedPoint: CGPoint(x: 0.88, y: 0.14)),
        GazeCalibrationTarget(id: "bottom_right", label: "Bottom-Right", normalizedPoint: CGPoint(x: 0.88, y: 0.86)),
        GazeCalibrationTarget(id: "bottom_left", label: "Bottom-Left", normalizedPoint: CGPoint(x: 0.12, y: 0.86)),
    ]
    public static let fivePointNormalizedTargets: [CGPoint] = fivePointTargets.map(\.normalizedPoint)

    @Published public var calibrationActive: Bool = false
    /// Open-DATA calibration stage ID (`idle`, `settling`, `locking`, `confirmed`, `completed`).
    @Published public var calibrationPhase: String = GazeCalibrationStage.idle
    @Published public var calibrationStepIndex: Int = 0
    @Published public var calibrationStepProgress: Double = 0.0
    @Published public var calibrationPhaseElapsed: Double = 0.0
    @Published public var calibrationCompletedPoints: Int = 0
    @Published public var calibrationTiming: GazeCalibrationTiming = .default
    @Published public var lastCalibrationReceipt: GazeCalibrationReceipt?
    /// The screen the eyes are followed on, from its top left corner.
    public var screenBounds = CGRect.null
    private var seenAtDots: [[CGPoint]] = []

    public var filter = GazeOneEuroFilter2D()
    public var history = GazeTargetHistory()
    public let clickableProbe = GazeClickableProbe()

    private var calibrationTimer: Timer?
    private var calibrationTargetFileURL: URL = GazeCursorState.defaultCalibrationFileURL()
    private var calibrationOnComplete: ((GazeCalibrationReceipt?) -> Void)?
    private var escapeLocalMonitor: Any?
    private var escapeGlobalMonitor: Any?

    public init() {
        loadSavedCalibrationReceipt()
    }

    public var activeCalibrationTarget: GazeCalibrationTarget {
        let idx = min(max(0, calibrationStepIndex), Self.fivePointTargets.count - 1)
        return Self.fivePointTargets[idx]
    }

    public var activeSkin: GazeCursorSkinOption {
        if let exact = availableSkins.first(where: { $0.id.caseInsensitiveCompare(activeSkinID) == .orderedSame }) {
            return exact
        }
        return GazeCursorSkinOption(id: activeSkinID, label: activeSkinID.replacingOccurrences(of: "_", with: " ").capitalized)
    }

    /// Feed one raw eye-gaze sample. Updates live coordinates & 1.5s `targetHistory` regardless of `showGazeCursor`!
    @discardableResult
    public func ingestGazeSample(
        rawPoint: CGPoint,
        atMs timeMs: Double,
        confidence: Double = 1.0,
        blinkLevel: Double = 0.0
    ) -> CGPoint? {
        guard gazeEnabled else { return nil }
        if calibrationActive, calibrationPhase == GazeCalibrationStage.locking, blinkLevel < 0.35, seenAtDots.indices.contains(calibrationStepIndex) {
            seenAtDots[calibrationStepIndex].append(rawPoint)
        }
        var rawPoint = lastCalibrationReceipt?.correction.apply(rawPoint) ?? rawPoint
        if !screenBounds.isNull {
            rawPoint.x = min(max(rawPoint.x, screenBounds.minX), screenBounds.maxX)
            rawPoint.y = min(max(rawPoint.y, screenBounds.minY), screenBounds.maxY)
        }
        let smoothed: CGPoint
        if blinkLevel >= 0.35, let held = livePoint {
            smoothed = held
        } else {
            smoothed = filter.filter(rawPoint, atMs: timeMs)
            history.push(point: smoothed, atMs: timeMs, confidence: confidence)
        }
        let effective = history.isFrozen(atMs: timeMs) ? (history.frozenPoint ?? smoothed) : smoothed
        livePoint = effective
        isFrozenForOnset = history.isFrozen(atMs: timeMs)
        snappedTargetFrame = clickableProbe.snapCachedTarget(near: effective, atMs: timeMs)?.frame
        return effective
    }

    /// Freeze aim at `t_onset - 80 ms` when a blink/wink/face gesture begins forming.
    @discardableResult
    public func freezeAimForGestureOnset(atMs onsetMs: Double, lookbackMs: Double = 80.0) -> CGPoint? {
        let anchor = history.freezeForOnset(atMs: onsetMs, lookbackMs: lookbackMs)
        isFrozenForOnset = anchor != nil
        if let anchor {
            livePoint = anchor
        }
        return anchor
    }

    public func releaseAimFreeze() {
        history.releaseFreeze()
        isFrozenForOnset = false
    }

    /// Where a click by eye goes; nil until calibration shows it would land where the person looks.
    public var clickPoint: CGPoint? {
        guard gazeEnabled, !calibrationActive, lastCalibrationReceipt?.canClick == true else { return nil }
        return livePoint
    }

    /// Start the guided 5-point spotlight calibration flow directly inside the existing `OverlayPanel`.
    /// Each point enforces a `0.5s` settle grace period, `1.6s` circular lock-on dwell, and `0.35s` checkmark
    /// confirmation before gliding smoothly to the next point, finishing with a `0.8s` `"Calibrated"` banner.
    /// Pressing `Esc` cancels cleanly at any moment and restores normal pass-through overlay state.
    public func startFivePointCalibration(
        calibrationFileURL: URL = GazeCursorState.defaultCalibrationFileURL(),
        timing: GazeCalibrationTiming = .default,
        installEscapeMonitors: Bool = true,
        startTimer: Bool = true,
        onComplete: ((GazeCalibrationReceipt?) -> Void)? = nil
    ) {
        cancelCalibration()
        gazeEnabled = true
        calibrationTiming = timing
        calibrationTargetFileURL = calibrationFileURL
        calibrationOnComplete = onComplete
        calibrationActive = true
        calibrationPhase = GazeCalibrationStage.settling
        calibrationStepIndex = 0
        calibrationStepProgress = 0.0
        calibrationPhaseElapsed = 0.0
        calibrationCompletedPoints = 0
        seenAtDots = Array(repeating: [], count: Self.fivePointTargets.count)

        if installEscapeMonitors {
            attachEscapeMonitors()
        }

        if startTimer {
            let tickSec = 0.025
            let t = Timer(timeInterval: tickSec, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.advanceCalibrationTick(dt: tickSec)
                }
            }
            RunLoop.main.add(t, forMode: .common)
            calibrationTimer = t
        }
    }

    /// Deterministic calibration clock step (driven by the live 40 Hz timer and unit tests alike).
    public func advanceCalibrationTick(dt: Double) {
        guard calibrationActive, dt > 0 else { return }
        calibrationPhaseElapsed += dt

        switch calibrationPhase {
        case GazeCalibrationStage.settling:
            calibrationStepProgress = 0.0
            if calibrationPhaseElapsed + 1e-9 >= calibrationTiming.settleGraceSeconds {
                calibrationPhaseElapsed = 0.0
                calibrationPhase = GazeCalibrationStage.locking
            }

        case GazeCalibrationStage.locking:
            let dwell = max(0.01, calibrationTiming.lockOnDwellSeconds)
            calibrationStepProgress = min(1.0, calibrationPhaseElapsed / dwell)
            if calibrationPhaseElapsed + 1e-9 >= dwell {
                calibrationStepProgress = 1.0
                calibrationPhaseElapsed = 0.0
                calibrationCompletedPoints = min(Self.fivePointTargets.count, calibrationStepIndex + 1)
                calibrationPhase = GazeCalibrationStage.confirmed
            }

        case GazeCalibrationStage.confirmed:
            calibrationStepProgress = 1.0
            if calibrationPhaseElapsed + 1e-9 >= calibrationTiming.confirmPulseSeconds {
                calibrationPhaseElapsed = 0.0
                let next = calibrationStepIndex + 1
                if next >= Self.fivePointTargets.count {
                    let receipt = measureCalibration()
                    if let receipt {
                        lastCalibrationReceipt = receipt
                        filter = GazeOneEuroFilter2D()
                        history = GazeTargetHistory()
                        saveCalibrationJSON(receipt, to: calibrationTargetFileURL)
                    }
                    calibrationPhase = receipt == nil ? GazeCalibrationStage.failed : GazeCalibrationStage.completed
                    let handler = calibrationOnComplete
                    calibrationOnComplete = nil
                    handler?(receipt)
                } else {
                    calibrationStepIndex = next
                    calibrationStepProgress = 0.0
                    calibrationPhase = GazeCalibrationStage.settling
                }
            }

        case GazeCalibrationStage.completed, GazeCalibrationStage.failed:
            if calibrationPhaseElapsed + 1e-9 >= calibrationTiming.completeBannerSeconds {
                cancelCalibration()
            }

        default:
            cancelCalibration()
        }
    }

    public func cancelCalibration() {
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        detachEscapeMonitors()
        calibrationOnComplete = nil
        calibrationActive = false
        calibrationPhase = GazeCalibrationStage.idle
        calibrationStepIndex = 0
        calibrationStepProgress = 0.0
        calibrationPhaseElapsed = 0.0
        calibrationCompletedPoints = 0
    }

    private func attachEscapeMonitors() {
        detachEscapeMonitors()
        guard NSApp != nil else { return }
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    self?.cancelCalibration()
                }
                return nil
            }
            return event
        }
        escapeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    self?.cancelCalibration()
                }
            }
        }
    }

    private func detachEscapeMonitors() {
        if let local = escapeLocalMonitor {
            NSEvent.removeMonitor(local)
            escapeLocalMonitor = nil
        }
        if let global = escapeGlobalMonitor {
            NSEvent.removeMonitor(global)
            escapeGlobalMonitor = nil
        }
    }

    private func measureCalibration() -> GazeCalibrationReceipt? {
        guard !screenBounds.isNull, seenAtDots.allSatisfy({ $0.count >= 5 }) else { return nil }
        func middle(_ values: [CGFloat]) -> CGFloat { values.sorted()[values.count / 2] }
        let pairs = zip(seenAtDots, Self.fivePointNormalizedTargets).map { seen, dot in
            (seen: CGPoint(x: middle(seen.map(\.x)), y: middle(seen.map(\.y))),
             target: CGPoint(x: screenBounds.minX + dot.x * screenBounds.width, y: screenBounds.minY + dot.y * screenBounds.height))
        }
        guard let correction = GazeCorrection.fit(pairs), let error = GazeCorrection.meanError(pairs) else { return nil }
        return GazeCalibrationReceipt(pointCount: pairs.count, meanErrorPx: error, correction: correction,
                                      calibratedAtISO: ISO8601DateFormatter().string(from: Date()))
    }

    public nonisolated static func defaultCalibrationFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/gaze-calibration.json")
    }

    public func saveCalibrationJSON(_ receipt: GazeCalibrationReceipt, to url: URL) {
        // Strict JSON-only persistence (NEVER pickle!)
        guard !url.pathExtension.lowercased().hasPrefix("pkl") && url.pathExtension.lowercased() != "pickle" else {
            return
        }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(receipt) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func loadSavedCalibrationReceipt(from url: URL = GazeCursorState.defaultCalibrationFileURL()) {
        guard let data = try? Data(contentsOf: url),
              let first = data.first, first != 0x80,
              let decoded = try? JSONDecoder().decode(GazeCalibrationReceipt.self, from: data) else {
            return
        }
        lastCalibrationReceipt = decoded
    }
}
