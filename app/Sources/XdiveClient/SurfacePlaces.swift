import AppKit
import CoreGraphics
import XdiveCore

/// One window as it stands on the screen now.
public struct PlacedWindow: Equatable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let appName: String
    public let title: String
    public let frame: CGRect

    public init(windowID: CGWindowID, pid: pid_t, appName: String, title: String, frame: CGRect) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.title = title
        self.frame = frame
    }
}

/// Where a picture's screen or window really is, and which windows are in it, front to back.
/// Points are Quartz global (top-left of the main screen).
public protocol SurfacePlaces: Sendable {
    func frame(displayID: CGDirectDisplayID) -> CGRect?
    func windows() -> [PlacedWindow]
}

extension SurfacePlaces {
    /// The windows that stand on this screen: the ones whose middle is on it.
    public func windows(on displayID: CGDirectDisplayID) -> [PlacedWindow] {
        guard let screen = frame(displayID: displayID) else { return [] }
        return windows().filter { screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
    }
}

/// The places as the window server knows them. It only reads: nothing is raised, moved or clicked.
public struct ScreenPlaces: SurfacePlaces {
    public init() {}

    public func frame(displayID: CGDirectDisplayID) -> CGRect? {
        // One that is off still says where it would be.
        guard CGDisplayIsOnline(displayID) != 0 else { return nil }
        let bounds = CGDisplayBounds(displayID)
        return bounds.width >= 1 && bounds.height >= 1 ? bounds : nil
    }

    public func windows() -> [PlacedWindow] {
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return Self.placed(listed ?? [], ownPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// An app's own windows, dialogs and menus. The menu bar, the Dock, and policy-hidden windows are left out.
    private static let layers = Set([CGWindowLevelKey.normalWindow, .floatingWindow, .modalPanelWindow, .popUpMenuWindow]
        .map { Int(CGWindowLevelForKey($0)) })

    static func placed(_ listed: [[String: Any]], ownPID: pid_t, policy: WindowPolicyStore = .shared, actorScope: String = "owner_ai") -> [PlacedWindow] {
        listed.compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = row[kCGWindowLayer as String] as? Int, layers.contains(layer),
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  // macOS puts a tiny window of the app's own beside the text cursor. It isn't one the person or an AI has open.
                  layer != Int(CGWindowLevelForKey(.normalWindow)) || max(frame.width, frame.height) >= 64 else { return nil }
            let appName = row[kCGWindowOwnerName as String] as? String ?? ""
            let title = row[kCGWindowName as String] as? String ?? ""
            let target = WindowPolicyTarget.forProcess(pid, appName: appName, windowTitle: title, windowID: UInt64(id), ownPID: ownPID)
            guard policy.maySee(target: target, actorScope: actorScope) else { return nil }
            return PlacedWindow(
                windowID: id, pid: pid,
                appName: appName,
                title: title,
                frame: frame
            )
        }
    }
}
