import AppKit
import XdiveCore

/// The screens and windows as they are now, for placing cursors. Window names and pictures are never read, so this needs no
/// permission. What lies under a point is asked of its program, which needs Accessibility; without it nothing is known.
public struct CursorDesk: Equatable, Sendable {
    public struct Screen: Equatable, Sendable {
        /// The whole screen, and what the menu bar and the Dock leave free. Quartz global points.
        public var bounds: CGRect
        public var free: CGRect

        public init(bounds: CGRect, free: CGRect) {
            self.bounds = bounds
            self.free = free
        }
    }

    public var screens: [Screen] = []
    /// Front to back. Small ones (palettes, tooltips) are left out.
    public var windows: [CursorPlaces.Window] = []
    /// Screens with no menu bar now: somebody's window fills them.
    public var filled: [CGRect] = []
    /// What a click can press, under the points it was asked about.
    public var controls: [CGRect] = []
    /// The menus that are open, of any program.
    public var menus: [CGRect] = []

    public init(screens: [Screen] = [], windows: [CursorPlaces.Window] = [], filled: [CGRect] = [], controls: [CGRect] = [], menus: [CGRect] = []) {
        self.screens = screens
        self.windows = windows
        self.filled = filled
        self.controls = controls
        self.menus = menus
    }

    /// Where a cursor may stand: every screen, except one filled by a window of a program none of these AIs live in (a film, a talk).
    public func free(for homes: [CursorPlaces.Home]) -> [CGRect] {
        screens.filter { screen in
            guard filled.contains(screen.bounds), let front = windows.first(where: { $0.frame.intersects(screen.bounds) }) else { return true }
            return homes.contains { $0.has(front) }
        }
        .map(\.free)
    }

    @MainActor
    public static func screensNow() -> [Screen] {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            let bounds = CGDisplayBounds(id)
            return Screen(bounds: bounds, free: OverlayController.localVisibleFrame(for: screen, displayBounds: bounds, mainDisplayHeight: mainHeight)
                .offsetBy(dx: bounds.minX, dy: bounds.minY))
        }
    }

    /// Asks the window server, and for each point the program that is there. It takes a few milliseconds, so not on the main thread.
    public static func now(screens: [Screen], asking points: [CGPoint] = []) -> CursorDesk {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var windows: [CursorPlaces.Window] = []
        var menuBars: [CGRect] = [], menus: [CGRect] = []
        /// Everything on screen but xdive's own, and but what others lay over a whole screen and let clicks through.
        var inFront: [(pid: Int32, frame: CGRect)] = []
        for row in rows {
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any], let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  let layer = row[kCGWindowLayer as String] as? Int else { continue }
            // Other windows sit on that level too, so only a low one counts.
            if layer == Int(CGWindowLevelForKey(.mainMenuWindow)), frame.height < 100 { menuBars.append(frame) }
            guard row[kCGWindowAlpha as String] as? Double != 0, let pid = row[kCGWindowOwnerPID as String] as? Int32 else { continue }
            let isWholeScreen = screens.contains { frame.contains($0.bounds) }
            if pid != getpid(), layer == 0 || !isWholeScreen { inFront.append((pid, frame)) }
            if layer == Int(CGWindowLevelForKey(.popUpMenuWindow)), !isWholeScreen { menus.append(frame) }
            guard layer == 0, frame.width >= 200, frame.height >= 150, let id = row[kCGWindowNumber as String] as? Int else { continue }
            windows.append(.init(id: id, pid: pid, owner: row[kCGWindowOwnerName as String] as? String ?? "", frame: frame))
        }
        var controls: [CGRect] = []
        for point in points where !controls.contains(where: { $0.contains(point) }) {
            controls += inFront.first { $0.frame.contains(point) }.flatMap { GazeClickableProbe.control(at: point, of: $0.pid) }.map { [$0] } ?? []
        }
        return CursorDesk(screens: screens, windows: windows, filled: screens.map(\.bounds).filter { screen in !menuBars.contains { $0.intersects(screen) } }, controls: controls, menus: menus)
    }

    /// The program with windows that a process belongs to: itself, or the nearest of the programs that started it.
    public static func program(of pid: Int32, among owners: Set<Int32>, parent: (Int32) -> Int32? = parent) -> Int32? {
        var pid = pid
        for _ in 0 ..< 24 where pid > 1 {
            if owners.contains(pid) { return pid }
            guard let up = parent(pid) else { return nil }
            pid = up
        }
        return nil
    }

    public static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
