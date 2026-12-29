import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import XdiveCore

/// Where OS events go.
public enum PostTarget: Hashable, Sendable {
    /// The HID event stream (drive mode): moves the real pointer.
    case system
    /// One process (background mode): the real pointer does not move.
    case process(pid_t)
    /// One window of a process, by its number and frame, also when it isn't on the desktop in view.
    case window(CGWindowID, of: pid_t, at: CGRect)
}

public protocol EventPoster: AnyObject {
    func post(_ e: OSEvent, to target: PostTarget) throws
}

public enum PostError: Error, CustomStringConvertible, Equatable {
    case createFailed(String)
    case noPostAccess
    /// No window of the app is at that place, so nothing could take the click.
    case nothingThere
    public var description: String {
        switch self {
        case .createFailed(let k): return "could not create \(k) event"
        case .noPostAccess: return "no permission to post events (Accessibility)"
        case .nothingThere: return "nothing was clicked: this app has no window at that place. Take a new picture and look where it is now"
        }
    }
}

/// Records events instead of posting them (dry-run and tests).
public final class RecordingPoster: EventPoster {
    public private(set) var log: [(OSEvent, PostTarget)] = []
    public init() {}
    public func post(_ e: OSEvent, to target: PostTarget) throws { log.append((e, target)) }
    public func clear() { log.removeAll() }
}

/// Builds CGEvents tagged with `Xdive.eventTag` and posts them.
///
/// An event for one process goes to one of its windows, by number and with a spot inside it. That is what makes an app in the
/// back (AppKit, SwiftUI and Chromium alike) take clicks, scrolls and keys while the person's pointer and front app stay put.
public final class CGEventPoster: EventPoster {
    let source: CGEventSource?
    /// Last position we sent to each target, used for button events without coordinates.
    var lastPoint: [PostTarget: CGPoint] = [:]
    /// Keys go to the window that was last pointed at.
    private var keyWindow: Executor.BackgroundWindow?
    /// The one the button went down in gets the rest of it too: the drag, the release, the second click.
    private var pressed: Executor.BackgroundWindow?
    private var downStrokes: [String: KeyStroke] = [:]
    private var eventNumber = 1

    public init() {
        source = CGEventSource(stateID: .privateState)
        source?.userData = Xdive.eventTag
        // Let our events through right after real user input.
        source?.localEventsSuppressionInterval = 0
    }

    public static var canPost: Bool { CGPreflightPostEventAccess() }

    /// The app's window at a place. Replaceable in tests.
    var windowAt: (pid_t, CGPoint?) -> Executor.BackgroundWindow? = { Executor.liveBackgroundWindow(for: $0, at: $1) }

    /// The next keys for this process go to its window at this spot. With no window there, they stay with the one they went to.
    func aimKeys(pid: pid_t, at point: CGPoint?) {
        if let point, let window = windowAt(pid, point) {
            keyWindow = window
        } else if keyWindow?.pid != pid {
            keyWindow = nil
        }
    }

    private func window(_ target: PostTarget, at point: CGPoint?) -> Executor.BackgroundWindow? {
        if case .window(let wid, let pid, let bounds) = target { keyWindow = .init(pid: pid, wid: wid, bounds: bounds); return keyWindow }
        guard case .process(let pid) = target else { return nil }
        if point == nil, let keyWindow, keyWindow.pid == pid { return keyWindow }
        guard let found = windowAt(pid, point) else { return nil }
        keyWindow = found
        return found
    }

    private func deliver(_ ev: CGEvent, _ target: PostTarget, to window: Executor.BackgroundWindow?, pointed: Bool = true, flags: UInt64) {
        ev.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
        ev.flags = CGEventFlags(rawValue: flags)
        if let window {
            let fields = pointed ? [Executor.windowIDField, Executor.windowUnderPointerField, Executor.windowThatCanHandleField] : [Executor.windowIDField]
            for field in fields { ev.setIntegerValueField(field, value: Int64(window.wid)) }
        }
        switch target {
        case .system: ev.post(tap: .cghidEventTap)
        case .process(let pid), .window(_, let pid, _): ev.postToPid(pid)
        }
    }

    private func currentPoint(_ target: PostTarget) -> CGPoint {
        lastPoint[target] ?? CGEvent(source: nil)?.location ?? .zero
    }

    public func post(_ e: OSEvent, to target: PostTarget) throws {
        let point = (e.x != nil && e.y != nil) ? CGPoint(x: e.x!, y: e.y!) : currentPoint(target)
        switch e.kind {
        case .sleep:
            if e.ms > 0 { usleep(useconds_t(e.ms) * 1000) }
        case .mouseMove, .mouseDown, .mouseUp, .mouseDrag:
            let goesOn = e.kind == .mouseUp || e.kind == .mouseDrag || e.kind == .mouseDown && e.clickState > 1
            let same: Executor.BackgroundWindow? = if goesOn, case .process(let pid) = target, pressed?.pid == pid { pressed } else { nil }
            let window = same ?? self.window(target, at: point)
            if e.kind == .mouseDown { pressed = window }
            if e.kind == .mouseDown, e.clickState <= 1, case .process = target, window?.bounds.contains(point) != true { throw PostError.nothingThere }
            guard let ev = window.flatMap({ mouse(e, at: point, in: $0) }) ?? mouse(e, at: point) else { throw PostError.createFailed(e.kind.rawValue) }
            deliver(ev, target, to: window, flags: e.flags)
            lastPoint[target] = point
            // An app in the back needs a moment between the button going down and coming up.
            if e.kind == .mouseDown, window != nil { usleep(15_000) }
        case .keyDown, .keyUp:
            // Character keys follow the user's layout (AZERTY code 0 is "q").
            guard let key = e.key, let stroke = downStrokes[key] ?? KeyboardLayout.shared.resolveStroke(key),
                let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.code), keyDown: e.kind == .keyDown)
            else { throw PostError.createFailed(e.kind.rawValue) }
            deliver(ev, target, to: window(target, at: nil), pointed: false, flags: e.flags | stroke.flags)
            downStrokes[key] = e.kind == .keyDown ? stroke : nil
        case .unicode:
            let units = Array((e.text ?? "").utf16), window = self.window(target, at: nil)
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                    throw PostError.createFailed("unicode")
                }
                units.withUnsafeBufferPointer { ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
                deliver(ev, target, to: window, pointed: false, flags: e.flags)
            }
        case .scroll:
            let window = self.window(target, at: point)
            lastPoint[target] = point
            if let window, let ev = Executor.makeWindowTargetedScrollEvent(
                dx: e.dx, dy: e.dy, flags: e.flags, point: point, window: window,
                mainScreenHeight: CGDisplayBounds(CGMainDisplayID()).height, eventNumber: nextNumber()
            ) {
                deliver(ev, target, to: window, flags: e.flags)
                return
            }
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(e.dy), wheel2: Int32(e.dx), wheel3: 0) else {
                throw PostError.createFailed("scroll")
            }
            ev.location = point
            deliver(ev, target, to: window, flags: e.flags)
        }
    }

    private func nextNumber() -> Int {
        defer { eventNumber += 1 }
        return eventNumber
    }

    private func mouse(_ e: OSEvent, at point: CGPoint) -> CGEvent? {
        let types: (down: CGEventType, up: CGEventType, drag: CGEventType, button: CGMouseButton)
        switch e.button {
        case .left: types = (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case .right: types = (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        case .middle: types = (.otherMouseDown, .otherMouseUp, .otherMouseDragged, .center)
        }
        let type: CGEventType = e.kind == .mouseMove ? .mouseMoved : e.kind == .mouseDown ? types.down : e.kind == .mouseUp ? types.up : types.drag
        let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: types.button)
        if e.kind == .mouseDown || e.kind == .mouseUp { ev?.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickState)) }
        return ev
    }

    /// The same, with its spot inside another app's window. Only AppKit writes that spot into an event.
    private func mouse(_ e: OSEvent, at point: CGPoint, in window: Executor.BackgroundWindow) -> CGEvent? {
        let types: (down: NSEvent.EventType, up: NSEvent.EventType, drag: NSEvent.EventType)
        switch e.button {
        case .left: types = (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
        case .right: types = (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case .middle: types = (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
        }
        let ev = NSEvent.mouseEvent(
            with: e.kind == .mouseMove ? .mouseMoved : e.kind == .mouseDown ? types.down : e.kind == .mouseUp ? types.up : types.drag,
            location: Executor.nsEventLocation(globalQuartz: point, windowBounds: window.bounds, mainScreenHeight: CGDisplayBounds(CGMainDisplayID()).height),
            modifierFlags: Executor.nsModifiers(from: e.flags),
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: Int(window.wid),
            context: nil,
            eventNumber: nextNumber(),
            clickCount: e.kind == .mouseDown || e.kind == .mouseUp ? e.clickState : 0,
            pressure: e.kind == .mouseDown || e.kind == .mouseDrag ? 1 : 0
        )?.cgEvent
        if e.button == .middle, e.kind != .mouseMove { ev?.setIntegerValueField(.mouseEventButtonNumber, value: 2) }
        return ev
    }
}
