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

    private let picture = CGSize(width: 400, height: 268)
    private let row = CGSize(width: 120, height: 32)

    @Test("The rows start below the pictures and every tile has room", arguments: [1, 6, 26])
    func mixedSizes(_ count: Int) throws {
        let pictures = (count + 1) / 2
        let tiles = (0..<count).map { (id: String($0), size: $0 < pictures ? picture : row) }
        let places = SpatialCanvasMath.flow(tiles)
        let bounds = try #require(SpatialCanvasMath.boundingRect(of: Array(places.values)))
        #expect(bounds.midX == 0 && bounds.midY == 0)
        #expect(places.count == count)
        for (i, tile) in tiles.enumerated() {
            let frame = try #require(places[tile.id]?.frame)
            #expect(frame.size == tile.size)
            for earlier in tiles.prefix(i) {
                let other = try #require(places[earlier.id]?.frame)
                #expect(!frame.intersects(other))
                if i >= pictures && earlier.size == picture { #expect(frame.minY > other.maxY) }
            }
        }
    }

    @MainActor
    @Test("The last move, pan and zoom survive closing the board")
    func reopening() throws {
        let name = "canvas-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let tiles = [(id: "picture", size: picture), (id: "row", size: row)]
        let first = SpatialCanvasState(store: store, key: "board")
        first.take(Array(SpatialCanvasMath.flow(tiles).values))
        first.bringToFront(id: "picture")
        first.placements["picture"]?.x = 81
        first.panOffset = CGSize(width: 122, height: -17)
        first.zoom = 1.75
        first.reconcile([tiles[0]])
        first.saveNow()

        let again = SpatialCanvasState(store: store, key: "board")
        again.reconcile(tiles)
        again.fitOnce(CGSize(width: 500, height: 300))
        #expect(again.placements == first.placements)
        #expect(again.panOffset == first.panOffset)
        #expect(again.zoom == first.zoom)
        again.saveNow()
    }

    @MainActor
    @Test("A broken board opens like a new one, even if the tiles arrive late")
    func brokenBoard() throws {
        let name = "canvas-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        store.set(Data("broken".utf8), forKey: "board")
        let state = SpatialCanvasState(store: store, key: "board")
        #expect(state.placements.isEmpty && state.panOffset == .zero && state.zoom == 1)
        let viewport = CGSize(width: 320, height: 240)
        let tiles = [(id: "picture", size: picture)]
        state.reconcile(tiles)
        state.fitOnce(viewport)
        #expect(state.placements.isEmpty)
        state.take(Array(SpatialCanvasMath.flow(tiles).values))
        state.saveNow()
        #expect(SpatialCanvasState(store: store, key: "board").placements == state.placements)
        state.panOffset = CGSize(width: 90, height: 10)
        state.zoom = 2
        state.clear()
        state.saveNow()
        for board in [state, SpatialCanvasState(store: store, key: "board")] {
            board.reconcile(tiles)
            #expect(board.placements.isEmpty && board.panOffset == .zero && board.zoom == 1)
        }
    }

    @MainActor
    @Test("When everyone is new the board fits them once, even if they arrive late")
    func everyoneChanged() throws {
        let state = SpatialCanvasState()
        let viewport = CGSize(width: 320, height: 240)
        state.take([SpatialTilePlacement(id: "away", x: 5000, y: 0, width: 120, height: 32)])
        state.reconcile([])
        state.fitOnce(viewport)
        let tiles = (0..<26).map { (id: String($0), size: picture) }
        state.reconcile(tiles)
        state.fitOnce(viewport)
        let here = state.placements.filter { $0.key != "away" }
        #expect(here == SpatialCanvasMath.flow(tiles))
        let bounds = try #require(SpatialCanvasMath.boundingRect(of: Array(here.values)))
        #expect(bounds.width * state.zoom <= viewport.width && bounds.height * state.zoom <= viewport.height)
        #expect(state.panOffset == .zero)
        state.zoom = 2
        state.reconcile(tiles)
        state.fitOnce(viewport)
        #expect(state.zoom == 2)
    }

    @MainActor
    @Test("Fit leaves an absent tile alone, and it comes back at the same corner")
    func comingBack() throws {
        let state = SpatialCanvasState()
        let viewport = CGSize(width: 800, height: 600)
        state.take(Array(SpatialCanvasMath.flow([("here", picture), ("away", row)]).values))
        state.placements["away"]?.x = 5000
        let before = try #require(state.placements["away"])
        state.reconcile([("here", picture)])
        state.fitAll(viewportSize: viewport)
        #expect(state.zoom == 1)
        state.reconcile([("here", picture), ("away", row)])
        #expect(state.placements["away"] == before)
        state.reconcile([("here", picture), ("away", picture)])
        #expect(state.placements["away"]?.frame == CGRect(origin: before.frame.origin, size: picture))
    }

    @MainActor
    @Test("A new tile leaves room for one that comes back in the same moment")
    func joining() throws {
        let state = SpatialCanvasState()
        state.take(Array(SpatialCanvasMath.flow([("a", row), ("b", row), ("c", row)]).values))
        state.placements["b"]?.x = 0
        state.placements["b"]?.y = 0
        state.placements["a"]?.x = -row.width - SpatialCanvasMath.spacing
        state.placements["a"]?.y = 0
        state.reconcile([("a", row), ("c", row)])
        state.reconcile([("new", picture), ("a", row), ("b", row), ("c", row)])
        let new = try #require(state.placements["new"]?.frame)
        for other in state.placements.values where other.id != "new" {
            #expect(!new.intersects(other.frame))
        }
    }

    @MainActor
    @Test("Only the 300 most recently absent places stay, besides everyone still here")
    func oldestAbsenceGoesFirst() {
        let state = SpatialCanvasState()
        let tiles = (0..<302).map { (id: String($0), size: row) }
        let places = SpatialCanvasMath.flow(tiles)
        state.take(tiles.compactMap { places[$0.id] })
        state.reconcile(tiles.filter { $0.id != "90" })
        state.reconcile([tiles[0]])
        #expect(state.placements.count == 301)
        #expect(state.placements["0"] != nil && state.placements["90"] == nil)
        state.reconcile([])
        #expect(state.placements.count == 300)
        #expect(state.placements["0"] != nil && state.placements["1"] == nil)
    }
}
