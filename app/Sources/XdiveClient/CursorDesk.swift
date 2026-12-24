import AppKit
import XdiveCore

/// The screens and windows as they are now, for placing cursors. Window names and pictures are never read, so this needs no permission.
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

    public init(screens: [Screen] = [], windows: [CursorPlaces.Window] = [], filled: [CGRect] = []) {
        self.screens = screens
        self.windows = windows
        self.filled = filled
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

    /// Asks the window server. It takes a few milliseconds, so not on the main thread.
    public static func now(screens: [Screen]) -> CursorDesk {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var windows: [CursorPlaces.Window] = []
        var menuBars: [CGRect] = []
        for row in rows {
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any], let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  let layer = row[kCGWindowLayer as String] as? Int else { continue }
            // Other windows sit on that level too, so only a low one counts.
            if layer == Int(CGWindowLevelForKey(.mainMenuWindow)), frame.height < 100 { menuBars.append(frame) }
            guard layer == 0, frame.width >= 200, frame.height >= 150, row[kCGWindowAlpha as String] as? Double != 0,
                  let id = row[kCGWindowNumber as String] as? Int, let pid = row[kCGWindowOwnerPID as String] as? Int32 else { continue }
            windows.append(.init(id: id, pid: pid, owner: row[kCGWindowOwnerName as String] as? String ?? "", frame: frame))
        }
        return CursorDesk(screens: screens, windows: windows, filled: screens.map(\.bounds).filter { screen in !menuBars.contains { $0.intersects(screen) } })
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
