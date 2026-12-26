import AppKit
import ApplicationServices

/// xdive asks macOS what is in windows, and one of them may be its own: the drawing layer, the panel, Settings, the room. macOS answers
/// that inside xdive, on the thread that asked. AppKit and WebKit end a program that comes to them from another thread than main,
/// so what may be about xdive itself is asked on main, and only there. Nobody waits for main longer than `longest`: main may be
/// waiting for them right then (`ClientSession.halt`).
enum AsksItself {
    static let longest = 0.3

    /// Whether one of them may have the focus. True too until main has looked for the first time.
    static var mayHaveFocus: Bool { Focus.shared.isOurs }

    /// Whether xdive itself answers what this element is asked: one of its own, or the whole Mac's while the focus may be here.
    static func answer(for element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else { return mayHaveFocus }
        return pid == getpid()
    }

    /// Asks this element something, on main when xdive itself answers. `otherwise`: main had no time.
    static func ask<T>(_ element: AXUIElement, otherwise: T, _ question: () -> T) -> T {
        guard !Thread.isMainThread, answer(for: element) else { return question() }
        return onMain(within: longest, otherwise: otherwise, question)
    }

    /// Does this on main, now or not at all: once the time is up it isn't begun any more. What has begun is waited for, so nothing of it is left when this returns.
    static func onMain<T>(within limit: Double, otherwise: T, _ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        let turn = Turn()
        nonisolated(unsafe) var result = otherwise
        withoutActuallyEscaping(work) { work in
            nonisolated(unsafe) let work = work
            DispatchQueue.main.async {
                guard turn.begins() else { return }
                result = work()
                turn.done.signal()
            }
            if turn.done.wait(timeout: .now() + limit) == .timedOut, !turn.isCalledOff() { turn.done.wait() }
        }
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
            let now = NSApp.map { $0.isActive || $0.keyWindow != nil } ?? false
            lock.withLock { ours = now }
        }
    }
}
