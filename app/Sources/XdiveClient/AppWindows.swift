import AppKit
import ApplicationServices
import CoreGraphics
import XdiveCore

/// Moves an app's window without bringing the app to the front.
public protocol WindowMover: Sendable {
    /// True when the window really stands there afterwards.
    func move(_ window: PlacedWindow, to frame: CGRect) async -> Bool
    /// Puts it in front of everything. Only for a window the person asked for.
    func bringForward(_ window: PlacedWindow) async
    /// Asks an app that is running for a new window, and says which one it is.
    func openWindow(pid: pid_t, places: any SurfacePlaces) async -> NewWindow
    /// From now on its app sends the keys to this window. Nothing comes to the front.
    func giveKeys(to window: PlacedWindow) async
}

/// What came of asking an app for a new window.
public enum NewWindow: Equatable, Sendable {
    case opened(PlacedWindow)
    /// The app has no way to make one.
    case hasNoMore
    /// It was asked, and none came that is surely new.
    case none
}

/// Through Accessibility, off the main thread: an app that is slow to answer never holds xDive up.
public struct AXWindowMover: WindowMover {
    public init() {}

    public func move(_ window: PlacedWindow, to frame: CGRect) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let found = Self.find(window) else { return false }
            // Place, size, then place again: an app may hold a window back while it still has its old size.
            Self.set(found, kAXPositionAttribute, .cgPoint, frame.origin)
            Self.set(found, kAXSizeAttribute, .cgSize, frame.size)
            Self.set(found, kAXPositionAttribute, .cgPoint, frame.origin)
            guard let now = Self.frame(found) else { return false }
            return abs(now.minX - frame.minX) < 4 && abs(now.minY - frame.minY) < 4
        }.value
    }

    public func bringForward(_ window: PlacedWindow) async {
        await Task.detached(priority: .userInitiated) {
            _ = Self.find(window)?.perform(kAXRaiseAction)
            NSRunningApplication(processIdentifier: window.pid)?.activate()
        }.value
    }

    public func giveKeys(to window: PlacedWindow) async {
        await Self.alone(in: window.pid) { _ = Self.find(window)?.set(kAXMainAttribute, kCFBooleanTrue) }
    }

    /// An app sends its keys to one of its windows, whatever an event says, and a click changes which one (measured Dec 24 2026).
    /// So a window that somebody works in from afar becomes that one first. What comes back gives it to the window that had it.
    public static func borrowKeys(for window: PlacedWindow) -> Keys {
        let app = AXNode.application(pid: window.pid)
        // The only window of an app gets its keys, also when the app doesn't say so.
        let unsure = app.allWindows.count == 1 ? Keys.itsAlready : .notThere
        guard let its = find(window) else { return unsure }
        nonisolated(unsafe) let had = app.node(kAXMainWindowAttribute)
        return borrow(isMain: { app.node(kAXMainWindowAttribute).map { CFEqual($0.element, its.element) } ?? false },
                      makeMain: { its.set(kAXMainAttribute, kCFBooleanTrue) }, unsure: unsure) { _ = had?.set(kAXMainAttribute, kCFBooleanTrue) }
    }

    static func borrow(isMain: () -> Bool, makeMain: () -> Bool, unsure: Keys, giveBack: @escaping @Sendable () -> Void) -> Keys {
        if isMain() { return .itsAlready }
        guard makeMain() else { return unsure }
        // A yes is not enough: macOS's little window beside the cursor says yes too, and never has the keys.
        for _ in 0..<5 {
            if isMain() { return .borrowed(giveBack: giveBack) }
            usleep(10_000)
        }
        giveBack()
        return .notThere
    }

    public enum Keys: Sendable {
        case itsAlready
        case borrowed(giveBack: @Sendable () -> Void)
        /// It moved or closed, so words would land in another window.
        case notThere
    }

    private static func find(_ window: PlacedWindow) -> AXNode? {
        let app = AXNode.application(pid: window.pid)
        AXUIElementSetMessagingTimeout(app.element, 1)
        return match(window, in: app.allWindows.map { ($0, frame($0), $0.title) })
    }

    /// Accessibility doesn't say a window's number, so it is known by where it stands, and by its title when two stand there.
    static func match<W>(_ window: PlacedWindow, in listed: [(W, CGRect?, String)]) -> W? {
        let there = listed.filter { row in
            guard let f = row.1 else { return false }
            return abs(f.minX - window.frame.minX) < 2 && abs(f.minY - window.frame.minY) < 2
                && abs(f.width - window.frame.width) < 2 && abs(f.height - window.frame.height) < 2
        }
        if there.count == 1 { return there[0].0 }
        let titled = there.filter { $0.2 == window.title }
        return titled.count == 1 ? titled[0].0 : nil
    }

    static func frame(_ node: AXNode) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let p = node.attr(kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(), AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              let s = node.attr(kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func set<V: BitwiseCopyable>(_ node: AXNode, _ name: String, _ type: AXValueType, _ value: V) {
        var value = value
        if let boxed = AXValueCreate(type, &value) { AXUIElementSetAttributeValue(node.element, name as CFString, boxed) }
    }

    /// A new window takes the keys of its app, so nobody else acts there meanwhile. Nil when somebody goes on for ten seconds.
    @discardableResult
    private static func alone<T: Sendable>(in pid: pid_t, _ act: @escaping @Sendable () async -> T) async -> T? {
        await Task.detached(priority: .userInitiated) {
            let me = NSObject()
            guard await AppKeys.shared.take(pid, for: me, within: 10) else { return nil }
            defer { AppKeys.shared.leave(pid, for: me) }
            return await act()
        }.value
    }

    public func openWindow(pid: pid_t, places: any SurfacePlaces) async -> NewWindow {
        await Self.alone(in: pid) {
            // What the person types next still goes to the window they had.
            nonisolated(unsafe) let had = AXNode.application(pid: pid).node(kAXMainWindowAttribute)
            defer { _ = had?.set(kAXMainAttribute, kCFBooleanTrue) }
            // The app's own menu works while the app is in the back.
            return await Self.theNewOne(of: pid, places: places) { Self.triggerNewWindowViaMenuBar(pid: pid) }
        } ?? .none
    }

    /// The window that came after asking. An app that just started may still bring back what the person had open, in the same
    /// moment. So one that came alone is new, and when several came it's asked again.
    static func theNewOne(of pid: pid_t, places: any SurfacePlaces, wait: Duration = .milliseconds(80), ask: () -> Bool) async -> NewWindow {
        for _ in 0..<3 {
            let before = Set(places.windows().map(\.windowID))
            guard ask() else { return .hasNoMore }
            var came: [PlacedWindow] = [], since = 0
            for _ in 0..<60 where since < 6 {
                try? await Task.sleep(for: wait)
                came = places.windows().filter { $0.pid == pid && !before.contains($0.windowID) }
                since = came.isEmpty ? 0 : since + 1
            }
            if came.isEmpty { return .none }
            if came.count == 1 { return .opened(came[0]) }
        }
        return .none
    }

    /// Score an AXMenuItem as a candidate for creating a new normal window without activating the app.
    /// Returns 0 for non-matches (including Private/Incognito/Tab/Profile items).
    static func newWindowMenuItemPriority(
        title: String,
        cmdChar: String?,
        cmdModifiers: Int?,
        topMenuTitle: String
    ) -> Int {
        let norm = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let menuNorm = topMenuTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let excluded = ["incognito", "private", "guest", "ephemeral", "inprivate", "tor", "tab", "profile"]
        if excluded.contains(where: { norm.contains($0) }) {
            return 0
        }

        if norm == "new window" {
            return (menuNorm == "file" || menuNorm == "shell") ? 100 : 90
        }
        if norm.hasPrefix("new ") && norm.hasSuffix(" window") {
            return (menuNorm == "file" || menuNorm == "shell") ? 80 : 70
        }
        if (menuNorm == "file" || menuNorm == "shell"),
           let ch = cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines),
           ch.caseInsensitiveCompare("n") == .orderedSame,
           (cmdModifiers ?? 0) == 0,
           norm.hasPrefix("new") {
            return 60
        }
        return 0
    }

    /// Trigger `File -> New Window` (or equivalent) via AXMenuBar `AXPress` without activating the app or stealing focus.
    /// Chromium/Dia and many AppKit apps ignore background `Cmd+N` CGEvents when inactive, but honor AXMenuItem `AXPress`.
    @discardableResult
    static func triggerNewWindowViaMenuBar(pid: pid_t) -> Bool {
        guard !Apps.isXdive(pid) else { return false }  // what is in xDive's menu is the person's to press
        let app = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(app.element, 0.5)
        guard let menuBar = app.node(kAXMenuBarAttribute) else { return false }

        let preferredMenus: Set<String> = ["file", "shell", "window"]
        let orderedTopItems = menuBar.children.sorted { a, b in
            let aPref = preferredMenus.contains(a.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let bPref = preferredMenus.contains(b.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            return aPref && !bPref
        }

        var bestMatch: (node: AXNode, priority: Int)?
        for topItem in orderedTopItems {
            let topTitle = topItem.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if topTitle.isEmpty || topTitle == "apple" || topTitle == "help" { continue }
            for menu in topItem.children where menu.role == "AXMenu" {
                for item in menu.children where item.role == "AXMenuItem" && item.enabled {
                    let priority = Self.newWindowMenuItemPriority(
                        title: item.title,
                        cmdChar: item.string(kAXMenuItemCmdCharAttribute),
                        cmdModifiers: (item.attr(kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue,
                        topMenuTitle: topTitle
                    )
                    guard priority > 0 else { continue }
                    if bestMatch == nil || priority > bestMatch!.priority {
                        bestMatch = (item, priority)
                    }
                }
            }
            if let best = bestMatch, best.priority >= 100 { break }
        }

        guard let target = bestMatch?.node else { return false }
        return target.perform(kAXPressAction)
    }
}
