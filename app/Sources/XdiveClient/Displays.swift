import AppKit
import Combine
import CoreGraphics
import XdiveCore

public enum Displays {
    /// Active displays in Quartz global points, main display first.
    public static func all() -> [DisplayGeometry] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let main = CGMainDisplayID()
        return ids.sorted { a, _ in a == main }.map(geometry(for:))
    }

    public static func geometry(for id: CGDirectDisplayID) -> DisplayGeometry {
        let b = CGDisplayBounds(id)
        var scale = 1.0
        if let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 {
            scale = Double(mode.pixelWidth) / Double(mode.width)
        }
        return DisplayGeometry(id: id, x: b.origin.x, y: b.origin.y, widthPt: b.width, heightPt: b.height, scale: scale)
    }

    public static var main: DisplayGeometry { geometry(for: CGMainDisplayID()) }

    public static func containing(_ p: CGPoint) -> DisplayGeometry? { all().first { $0.contains(p.x, p.y) } }

    /// Mapping for a frame of the given display, with the default long-edge cap.
    public static func mapping(for d: DisplayGeometry, maxEdge: Int = 1280) -> Mapping {
        let (w, h) = Mapping.frameSize(widthPt: d.widthPt, heightPt: d.heightPt, scale: d.scale, maxEdge: maxEdge)
        return Mapping(shotW: w, shotH: h, display: d)
    }

    public static func info(_ d: DisplayGeometry) -> DisplayInfo {
        DisplayInfo(id: d.id, widthPt: d.widthPt, heightPt: d.heightPt, scale: d.scale, originX: d.x, originY: d.y)
    }

    /// The NSScreen for a display id.
    public static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { number(of: $0) == id }
    }

    private static func number(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// A screen as a window knows it: which one, where it lies, what the menu bar and the Dock leave of it, and how fine it is.
    public struct Place: Equatable, Sendable {
        public var id: CGDirectDisplayID?
        public var frame, free: CGRect
        public var scale: CGFloat
    }

    @MainActor public static var places: [Place] {
        NSScreen.screens.map { Place(id: number(of: $0), frame: $0.frame, free: $0.visibleFrame, scale: $0.backingScaleFactor) }
    }

    /// Tells you when a screen comes, goes or moves, or has another size, menu bar or Dock. macOS says the same when only its brightest white
    /// has changed: nine times a second when a film in HDR has ended. Whoever makes windows anew then is busy just when you hold a key.
    @MainActor public static func onMove(of places: @escaping @MainActor () -> [Place] = { Displays.places }, _ moved: @escaping @MainActor () -> Void) -> AnyCancellable {
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .map { _ in }
            .prepend(())
            .map { MainActor.assumeIsolated { places() } }
            .removeDuplicates()
            .dropFirst()
            .sink { _ in MainActor.assumeIsolated { moved() } }
    }

    /// Quartz global (top-left origin) -> AppKit global (bottom-left of the main screen).
    public static func toAppKit(_ p: CGPoint) -> CGPoint {
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: p.x, y: mainH - p.y)
    }

    public static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }
}
