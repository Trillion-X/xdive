import AppKit
import ApplicationServices

/// xdive asks macOS what is in windows, and one of them may be its own: the drawing layer, the panel, Settings, the room. macOS answers
/// that inside xdive, on the thread that asked. AppKit and WebKit end a program that comes to them from another thread than main,
/// so what may be about xdive itself is asked on main, and only there. Nobody waits for main longer than `longest`: main may be
/// waiting for them right then (`ClientSession.halt`).
enum AsksItself {
    static let longest = 0.3

    /// Whether one of them has the keys, and so the focus. True too until main has looked for the first time.
    static var mayHaveFocus: Bool { Focus.shared.isOurs }

    /// Whether one of them has the keys at this moment. What main saw last can be a moment old, and a key typed then lands in somebody else's window.
    /// nil: main had no time to say.
    static var hasFocus: Bool? { mayHaveFocus ? onMain(within: longest, otherwise: nil) { MainActor.assumeIsolated { NSApp?.keyWindow != nil } } : false }

    struct NoTime: Error {}

    /// Whether xdive itself answers what this element is asked.
    static func answer(for element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid == getpid()
    }

    /// Asks this element something, on main when xdive itself answers. `otherwise`: main had no time.
    static func ask<T>(_ element: AXUIElement, otherwise: T, _ question: @escaping () -> T) -> T {
        guard !Thread.isMainThread, answer(for: element) else { return question() }
        return onMain(within: longest, otherwise: otherwise, question)
    }

    /// Does this on main, now or not at all: once the time is up it isn't begun any more. What has begun is waited for, so nothing of it is left when this returns.
    static func onMain<T>(within limit: Double, otherwise: T, _ work: @escaping () -> T) -> T {
        if Thread.isMainThread { return work() }
        let turn = Turn()
        nonisolated(unsafe) var result = otherwise
        nonisolated(unsafe) let work = work
        DispatchQueue.main.async {
            guard turn.begins() else { return }
            result = work()
            turn.done.signal()
        }
        if turn.done.wait(timeout: .now() + limit) == .timedOut, !turn.isCalledOff() { turn.done.wait() }
        return result
    }

    private final class Turn: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var hasBegun = false, isOff = false
        func begins() -> Bool { lock.withLock { hasBegun = !isOff; return hasBegun } }
        func isCalledOff() -> Bool { lock.withLock { isOff = !hasBegun; return isOff } }
    }

    private final class Focus: @unchecked Sendable {
        static let shared = Focus()
        private let lock = NSLock()
        private var ours = true, isWatched = false

        var isOurs: Bool {
            lock.withLock {
                if !isWatched {
                    isWatched = true
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.watch() } }
                }
                return ours
            }
        }

        @MainActor private func watch() {
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                    MainActor.assumeIsolated { self.look() }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.look() } }  // while a window gives the keys away it still has them
                }
            }
            look()
        }

        @MainActor private func look() {
            let now = NSApp?.keyWindow != nil  // being the active app with no window open is no focus, and another app may have it then
            lock.withLock { ours = now }
        }
    }
}
