import SwiftUI

/// Everybody's cursors on the picture of one screen: the same ones, at the same places, that stand on the screen itself.
/// The picture is smaller than the screen, so the places shrink with it. The cursors shrink less: a name must stay readable.
public struct CursorsOnPicture: View {
    @ObservedObject private var cursors: LiveCursors
    /// The screen in the picture, in the points all screens share.
    private let screen: CGRect
    /// How big a cursor is, against its size on the screen. Nil: as small as the picture makes it, while a name can be read.
    private let figure: CGFloat?

    public init(cursors: LiveCursors, screen: CGRect, figure: CGFloat? = nil) {
        self.cursors = cursors
        self.screen = screen
        self.figure = figure
    }

    public var body: some View {
        GeometryReader { room in
            let scale = room.size.width / max(1, screen.width)
            ForEach(cursors.shown.filter { $0.screen == screen }) { cursor in
                OneCursor(cursor: cursor, place: cursor.place, screen: screen, scale: scale, figure: figure ?? min(1, max(0.6, scale)))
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
        let figure: CGFloat

        var body: some View {
            LiveCursorFigure(cursor: cursor)
                .scaleEffect(figure, anchor: .topLeading)
                .offset(x: (place.tip.x - screen.minX) * scale, y: (place.tip.y - screen.minY) * scale)
        }
    }
}
