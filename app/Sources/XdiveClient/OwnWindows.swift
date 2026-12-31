import CoreGraphics
import Darwin
import Foundation

/// xdive's own windows as the drive-mode click check sees them. AppKit
/// state lives on the main thread, but commands run on the input queue, and
/// `ClientSession.halt` waits on that queue from main, so the check cannot
/// ask main. The overlay publishes here instead and the check reads a copy.
public enum OwnWindows {
    private static let lock = NSLock()
    static let screensProtection = ScreensCaptureProtection()

    public static func protectScreensWindow(_ id: CGWindowID, protected: Bool) {
        screensProtection.change(id, protected: protected)
    }

    static func screensCaptureProtection() -> ScreensCaptureProtection.Snapshot {
        screensProtection.snapshot()
    }

    static func holdsScreensWindow(_ id: CGWindowID, captured: UInt64) -> Bool {
        let now = screensProtection.snapshot()
        return id != 0 && (now.ids.contains(id) || captured < now.since)
    }

    /// Serialize the pixel handoff with visibility registration. Work that can block, such as filtering
    /// or encoding, belongs in `allowed` or before this call, outside the registration lock.
    static func publishScreenCapture<T>(
        at captured: UInt64, allowed: () -> Bool = { true }, _ handOff: () -> T
    ) -> T? {
        screensProtection.publish(at: captured, allowed: allowed, handOff)
    }

    private static var clickThrough: Set<Int> = []
    private static var takingClicks: [String: [CGRect]] = [:]

    /// Record whether window `number` ignores mouse events right now.
    public static func set(_ number: Int, ignoresMouseEvents: Bool) {
        guard number > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if ignoresMouseEvents { clickThrough.insert(number) } else { clickThrough.remove(number) }
    }

    /// Parts of click-through windows that still take clicks (Quartz global
    /// points), e.g. the overlay's pill, which turns mouse events on as soon
    /// as the pointer reaches it. Each `source` (the pill, the drawings)
    /// keeps its own list.
    public static func setTakingClicks(_ rects: [CGRect], source: String = "pill") {
        lock.lock()
        defer { lock.unlock() }
        takingClicks[source] = rects
    }

    public static func snapshot() -> (clickThrough: Set<Int>, takingClicks: [CGRect]) {
        lock.lock()
        defer { lock.unlock() }
        return (clickThrough, takingClicks.keys.sorted().flatMap { takingClicks[$0] ?? [] })
    }

    /// The screen the person stands back from (Quartz global points). The room lies over all of it.
    private static var steppedBackFrom: CGRect?

    public static func stepBack(from screen: CGRect?) {
        lock.lock()
        defer { lock.unlock() }
        steppedBackFrom = screen
    }

    /// Whether the room lies over one of these points. No points: whether it is there at all, for the keys.
    static func roomLies(over points: [CGPoint]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let steppedBackFrom else { return false }
        return points.isEmpty || points.contains(where: steppedBackFrom.contains)
    }

    /// The drawing layer's windows and whether frames may show them
    /// (Settings > Drawings: "Let AIs see their own drawings"). Read by the
    /// capture filter.
    private static var drawWindows: [UInt32] = []
    private static var overlayWindows: [UInt32] = []
    private static var drawVisible = true

    public static func setDrawWindows(_ ids: [UInt32], visible: Bool) {
        lock.lock()
        defer { lock.unlock() }
        drawWindows = ids
        drawVisible = visible
    }

    /// Overlay panels (`LiveMarks` / `LiveCursors`) so `xdive_mark` drawings stay visible to `xdive_observe`
    /// even when a user sets xDive's own windows to `see: "hide"` in `window-policy.json`.
    public static func setOverlayWindows(_ ids: [UInt32]) {
        lock.lock()
        defer { lock.unlock() }
        overlayWindows = ids
    }

    public static func drawLayer() -> (ids: [UInt32], visible: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let combined = Array(Set(drawWindows).union(overlayWindows)).sorted()
        return (combined, drawVisible)
    }
}


/// A frame is admitted to a sink against one capture protection revision.
/// The handoff must synchronously insert into that sink and must not re-enter protection.
final class ScreensCaptureProtection: @unchecked Sendable {
    struct Snapshot: Sendable {
        var ids: Set<CGWindowID> = []
        var since: UInt64 = 0
        fileprivate var revision: UInt64 = 0
    }

    private let lock = NSLock()
    private var current = Snapshot()
    private let now: @Sendable () -> UInt64

    init(now: @escaping @Sendable () -> UInt64 = { ScreenCapturer.nanoseconds(mach_absolute_time()) }) {
        self.now = now
    }

    func change(_ id: CGWindowID, protected: Bool) {
        guard id != 0 else { return }
        lock.withLock {
            guard protected ? current.ids.insert(id).inserted : current.ids.remove(id) != nil else { return }
            current.since = now()
            current.revision &+= 1
        }
    }

    func snapshot() -> Snapshot { lock.withLock { current } }

    func publish<T>(at captured: UInt64, allowed: () -> Bool, _ handOff: () -> T) -> T? {
        let before = snapshot()
        guard (before.revision == 0 || captured > before.since), allowed() else { return nil }
        return lock.withLock {
            guard current.revision == before.revision else { return nil }
            return handOff()
        }
    }
}
