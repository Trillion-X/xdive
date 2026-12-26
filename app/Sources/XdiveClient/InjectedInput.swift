import AppKit
import CoreGraphics
import Foundation
import XdiveCore

/// Input xdive posts itself, so nothing it posts can answer its own
/// question (the confirmation pill): events carry `Xdive.eventTag`, and
/// the executor marks the time it spends acting, plus a short grace for
/// events still in flight once it returns.
public final class InjectedInput: @unchecked Sendable {
    public static let shared = InjectedInput()
    /// Seconds after the executor returns during which input still counts as its own.
    public static let grace = 0.3

    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private let lock = NSLock()
    private var active = 0
    private var lastEnd = -Double.infinity

    public init() {}

    public func begin() {
        lock.lock()
        active += 1
        lock.unlock()
    }

    public func end() {
        lock.lock()
        active = max(0, active - 1)
        lastEnd = clock()
        lock.unlock()
    }

    /// The executor is acting, or stopped less than `grace` seconds ago.
    public var posting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active > 0 || clock() - lastEnd < Self.grace
    }

    /// The press being handled now is an AI's. While an AI works, a person can press something, too: that comes as an event of
    /// its own, just now and without the tag. An AI's press comes with the tag, or without any event.
    public static func pressed(_ event: NSEvent? = (NSApp as NSApplication?)?.currentEvent, posting: Bool = shared.posting,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if isOurs(event?.cgEvent) { return true }
        guard posting else { return false }
        guard let event, [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp].contains(event.type) else { return true }
        return now - event.timestamp > 0.1
    }

    /// An event xdive posted (kCGEventSourceUserData is its tag).
    public static func isOurs(_ event: CGEvent?) -> Bool {
        event?.getIntegerValueField(.eventSourceUserData) == Xdive.eventTag
    }
}
