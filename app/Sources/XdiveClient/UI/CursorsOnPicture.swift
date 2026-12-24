import SwiftUI

/// Everybody's cursors on the picture of one screen: the same ones, at the same places, that stand on the screen itself.
/// The picture is smaller than the screen, so the places shrink with it. The cursors shrink less: a name must stay readable.
public struct CursorsOnPicture: View {
    @ObservedObject private var cursors: LiveCursors
    /// The screen in the picture, in the points all screens share.
    private let screen: CGRect

    public init(cursors: LiveCursors, screen: CGRect) {
        self.cursors = cursors
        self.screen = screen
    }

    public var body: some View {
        GeometryReader { room in
            let scale = room.size.width / max(1, screen.width)
            ForEach(cursors.shown.filter { $0.screen == screen }) { cursor in
                OneCursor(cursor: cursor, place: cursor.place, screen: screen, scale: scale)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct OneCursor: View {
        let cursor: LiveCursor
        @ObservedObject var place: LiveCursor.Place
        let screen: CGRect
        let scale: CGFloat

        var body: some View {
            LiveCursorFigure(cursor: cursor)
                .scaleEffect(min(1, max(0.6, scale)), anchor: .topLeading)
                .offset(x: (place.tip.x - screen.minX) * scale, y: (place.tip.y - screen.minY) * scale)
        }
    }
}
