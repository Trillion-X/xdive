import CoreGraphics

/// Which display a point is on, from display frames in the window server's space (origin at the top left of the main
/// display). A display above, below, left of, or a different height from the main one has a negative or larger origin:
/// the frames are compared as they are, never converted from the bottom-left origin of NSScreen.
enum RoomDisplayLayout {
    static func displayIndex(containing point: CGPoint, in frames: [CGRect]) -> Int? {
        frames.firstIndex { $0.contains(point) }
    }
}
