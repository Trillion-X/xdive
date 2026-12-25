import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Suite("Canvas places: one world, one pinch")
struct CanvasPlacesTests {
    /// Right of and above the main display, so its origin is not 0,0.
    private let rightDisplay = DisplayGeometry(id: 2, x: 1728, y: -200, widthPt: 1440, heightPt: 900, scale: 2)

    @Test("A sticker is grabbed exactly where it is drawn on a display that is not at 0,0")
    func stickerIsGrabbedWhereItIsDrawn() {
        let sticker = StickerPlacement(
            id: "sticker:offset",
            src: "data:image/png;base64,AA==",
            origin: CGPoint(x: 1800, y: 100),
            size: CGSize(width: 168, height: 168)
        )
        let drawn = StickerOverlayHitTest.displayPoint(forWorldPoint: sticker.origin, on: rightDisplay)
        #expect(drawn == CGPoint(x: 72, y: 300))

        let local = StickerOverlayHitTest.localStickers([sticker], on: rightDisplay)[0]
        let frame = StickerPicture(nil)
        #expect(frame.covers(CGPoint(x: drawn.x + 84, y: drawn.y + 84), of: local))
        // Empty desktop beside it stays click-through.
        #expect(!frame.covers(CGPoint(x: 400, y: 20), of: local))
    }

    @MainActor
    @Test("Pinch zooms about the fingers, so the point under them stays put")
    func pinchKeepsThePointUnderTheFingers() {
        let viewport = CGSize(width: 800, height: 600)
        let state = SpatialCanvasState()
        let fingers = CGPoint(x: 40, y: 520)
        let before = SpatialCanvasMath.screenToCanvas(fingers, panOffset: state.panOffset, zoom: state.zoom, viewportSize: viewport)

        state.pinch(from: state.zoom, magnification: 2, at: fingers, viewportSize: viewport)

        let after = SpatialCanvasMath.screenToCanvas(fingers, panOffset: state.panOffset, zoom: state.zoom, viewportSize: viewport)
        #expect(state.zoom == 2)
        #expect(abs(after.x - before.x) < 0.001)
        #expect(abs(after.y - before.y) < 0.001)
    }
}
