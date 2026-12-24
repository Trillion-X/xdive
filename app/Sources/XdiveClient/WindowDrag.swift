import CoreGraphics

/// Tells a window being carried by the pointer from everything else a drag can be: selecting text, drawing, resizing.
/// It works for any app, because it only looks at whether the window itself moves.
public struct WindowDrag: Sendable {
    /// The window under the pointer, as it stood when the button went down.
    public let window: PlacedWindow
    public private(set) var isCarried = false

    private let start: CGPoint
    /// How far the pointer goes before the next look. It doubles, so a long text selection costs a few looks, not hundreds.
    private var nextLook: CGFloat = 12
    private static let lastLook: CGFloat = 400

    /// `windows` front to back. Nil when there is no window there.
    public init?(at point: CGPoint, windows: [PlacedWindow]) {
        guard let front = windows.first(where: { $0.frame.contains(point) }) else { return nil }
        window = front
        start = point
    }

    /// Whether the window is being carried, now that the pointer is here. `now` says where the window stands.
    public mutating func follows(_ point: CGPoint, now: () -> CGRect?) -> Bool {
        guard !isCarried else { return true }
        let far = hypot(point.x - start.x, point.y - start.y)
        guard far >= nextLook, nextLook <= Self.lastLook, let frame = now() else { return false }
        nextLook = far * 2
        let was = window.frame
        // A resize leaves one of two opposite edges where it was. A move takes both along.
        isCarried = (abs(frame.minX - was.minX) >= 4 && abs(frame.maxX - was.maxX) >= 4)
            || (abs(frame.minY - was.minY) >= 4 && abs(frame.maxY - was.maxY) >= 4)
        return isCarried
    }
}
