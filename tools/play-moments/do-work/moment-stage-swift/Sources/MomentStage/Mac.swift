// Everything the stage asks of the Mac, in one place, so a test can answer instead of the person's own Mac.
import AppKit

struct Screen: Equatable {
    var id: CGDirectDisplayID
    var frame: CGRect
}

@MainActor struct Mac {
    var screens: () -> [Screen]
    /// Height of the main display: what turns AppKit's points from the bottom into points from the top.
    var mainHeight: () -> CGFloat
    var mouse: () -> CGPoint
    var buttons: () -> Int
    /// Front first, as the window server lists them. Bounds, layer, owner and see-through; never a name.
    var windows: () -> [[String: Any]]
    /// The bundle id of a program that has a window.
    var program: (pid_t) -> String?
    var reduceMotion: () -> Bool
    var lowPower: () -> Bool
    var hot: () -> Bool
    var visible: (NSView) -> Bool
    var tap: (String) -> Void
    var takeKeys: (MomentPanel) -> Void
    var dropKeys: (MomentPanel) -> Void
    /// Seconds that only go forward and stand still while the Mac sleeps.
    var now: () -> Double

    static var real: Mac {
        Mac(
            screens: {
                NSScreen.screens.compactMap { screen in
                    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                        .map { Screen(id: $0.uint32Value, frame: screen.frame) }
                }
            },
            mainHeight: { CGDisplayBounds(CGMainDisplayID()).height },
            mouse: { NSEvent.mouseLocation },
            buttons: { NSEvent.pressedMouseButtons },
            windows: {
                CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            },
            program: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
            reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
            lowPower: { ProcessInfo.processInfo.isLowPowerModeEnabled },
            hot: { [.serious, .critical].contains(ProcessInfo.processInfo.thermalState) },
            visible: { view in
                guard let window = view.window, !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else { return false }
                return window.isVisible && window.occlusionState.contains(.visible)
            },
            tap: { name in
                let pattern: NSHapticFeedbackManager.FeedbackPattern =
                    name == "alignment" ? .alignment : name == "level" ? .levelChange : .generic
                NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
            },
            takeKeys: { panel in
                panel.makeKey()
                panel.makeFirstResponder(panel.contentView)
            },
            // Ordering out is what hands the keyboard back to the window that had it.
            dropKeys: { panel in
                guard panel.isKeyWindow else { return }
                panel.orderOut(nil)
                panel.orderFrontRegardless()
            },
            now: { ProcessInfo.processInfo.systemUptime })
    }
}

/// Where things can stand: the parts of the windows' top edges that can be seen. And the window in front.
enum Ledges {
    static func owner(_ window: [String: Any]) -> pid_t { (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0 }

    private static func layer(_ window: [String: Any]) -> Int { (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 }

    private static func bounds(of window: [String: Any]) -> CGRect? {
        guard (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.05,
              let bounds = window[kCGWindowBounds as String],
              let frame = CGRect(dictionaryRepresentation: bounds as! CFDictionary),
              frame.width >= 60, frame.height >= 40 else { return nil }
        return frame
    }

    private static func bounds(of window: [String: Any], not own: Int32) -> CGRect? {
        layer(window) == 0 && owner(window) != own ? bounds(of: window) : nil
    }

    /// The windows of these programs that can be seen on this display, from its top left.
    static func asking(_ windows: [[String: Any]], on display: CGRect, by programs: Set<pid_t>) -> [CGRect] {
        var front: [CGRect] = []
        var asking: [CGRect] = []
        for window in windows {
            guard let frame = bounds(of: window) else { continue }
            if programs.contains(owner(window)) {
                // An old question that lies behind another window is no reason to keep anything back.
                if frame.intersects(display), !front.contains(where: { $0.contains(frame) }) {
                    asking.append(frame.offsetBy(dx: -display.minX, dy: -display.minY))
                }
            }
            if layer(window) == 0 { front.append(frame) }
        }
        return asking
    }

    /// The front window's part on this display, from the display's top left.
    static func front(_ windows: [[String: Any]], on display: CGRect, not own: Int32) -> [Double]? {
        for window in windows {
            guard let frame = bounds(of: window, not: own) else { continue }
            let part = frame.intersection(display)
            if part.width >= 60, part.height >= 40 {
                return [part.minX - display.minX, part.minY - display.minY, part.width, part.height].map { Double($0) }
            }
        }
        return nil
    }

    /// `asking`: programs whose windows are nothing to stand on.
    static func seen(_ windows: [[String: Any]], on display: CGRect, not own: Int32, asking: Set<pid_t> = []) -> [[Double]] {
        var boxes: [[Double]] = []
        var front: [CGRect] = []
        for window in windows {
            guard let frame = bounds(of: window, not: own) else { continue }
            let top = frame.minY
            if top >= display.minY, top < display.maxY, !asking.contains(owner(window)) {
                var spans = [(max(frame.minX, display.minX), min(frame.maxX, display.maxX))]
                for cover in front where cover.minY <= top && top < cover.maxY {
                    spans = spans.flatMap { from, to in
                        [(from, min(to, cover.minX)), (max(from, cover.maxX), to)].filter { $0.1 > $0.0 }
                    }
                }
                for (from, to) in spans where to - from >= 40 && boxes.count < 60 {
                    boxes.append([from - display.minX, top - display.minY, to - from,
                                  min(frame.maxY, display.maxY) - top].map { Double($0) })
                }
            }
            front.append(frame)
        }
        return boxes
    }
}

/// Key names as a web page knows them (`KeyboardEvent.key`).
enum Keys {
    static func name(_ event: NSEvent) -> String? {
        switch event.keyCode {
        case 123: return "ArrowLeft"
        case 124: return "ArrowRight"
        case 125: return "ArrowDown"
        case 126: return "ArrowUp"
        case 36, 76: return "Enter"
        case 48: return "Tab"
        case 51: return "Backspace"
        default:
            // Above U+F700 are AppKit's own numbers for keys that write nothing.
            guard let first = event.characters?.unicodeScalars.first, first.value >= 32, first.value < 0xF700 else { return nil }
            return String(first)
        }
    }
}

/// Every timer the stage has, by name, so none can be forgotten and a test can count them.
@MainActor final class Timers {
    private var running: [String: Timer] = [:]

    var names: [String] { running.keys.sorted() }

    func has(_ name: String) -> Bool { running[name] != nil }

    func after(_ name: String, _ seconds: Double, repeats: Bool = false, _ then: @escaping @MainActor () -> Void) {
        cancel(name)
        let timer = Timer(timeInterval: seconds, repeats: repeats) { [weak self] _ in
            MainActor.assumeIsolated {
                if !repeats { self?.running[name] = nil }
                then()
            }
        }
        // Common modes: it must run while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        running[name] = timer
    }

    func cancel(_ name: String) {
        running.removeValue(forKey: name)?.invalidate()
    }

    func cancel(startingWith prefix: String) {
        for name in names where name.hasPrefix(prefix) { cancel(name) }
    }

    func cancelAll() {
        running.values.forEach { $0.invalidate() }
        running = [:]
    }
}
