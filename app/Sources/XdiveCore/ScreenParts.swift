import CoreGraphics

/// A window on the display, front to back, as the screen read sees it: where it is and whether it shows, never its name.
public struct ScreenWindow: Equatable, Sendable {
    public var pid: Int32
    public var layer: Int
    public var frame: CGRect
    public var alpha: Double
    /// False when its owner hides it from pictures (kCGWindowSharingState 0).
    public var shared: Bool

    public init(pid: Int32, layer: Int, frame: CGRect, alpha: Double = 1, shared: Bool = true) {
        self.pid = pid
        self.layer = layer
        self.frame = frame
        self.alpha = alpha
        self.shared = shared
    }
}

/// What covers what on the screen. Pure geometry, so it is testable without any window.
public enum ScreenParts {
    /// The five points that stand for a thing: its middle, and four a quarter in from its corners.
    public static func points(of frame: CGRect) -> [CGPoint] {
        let dx = frame.width / 4, dy = frame.height / 4
        return [
            CGPoint(x: frame.midX, y: frame.midY),
            CGPoint(x: frame.minX + dx, y: frame.minY + dy), CGPoint(x: frame.maxX - dx, y: frame.minY + dy),
            CGPoint(x: frame.minX + dx, y: frame.maxY - dy), CGPoint(x: frame.maxX - dx, y: frame.maxY - dy),
        ]
    }

    /// A see-through overlay covers the whole display on a layer above 0, so it covers nothing.
    public static func isOverlay(_ window: ScreenWindow, display: CGRect) -> Bool {
        window.layer > 0 && window.frame.contains(display)
    }

    /// Seen when one of its five points is under no window in front of its own. `own` is the index of
    /// its window in `windows` (front to back), so the windows before it are the ones in front.
    public static func isSeen(_ frame: CGRect, own: Int, windows: [ScreenWindow], display: CGRect) -> Bool {
        let front = windows.prefix(own).filter { $0.alpha > 0 && !isOverlay($0, display: display) }.map(\.frame)
        return points(of: frame).contains { point in !front.contains { $0.contains(point) } }
    }
}
