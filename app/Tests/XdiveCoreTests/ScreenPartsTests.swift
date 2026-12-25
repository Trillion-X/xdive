import CoreGraphics
import Testing
@testable import XdiveCore

@Suite struct ScreenPartsTests {
    static let display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
    static let button = CGRect(x: 100, y: 100, width: 80, height: 30)
    static let behind = ScreenWindow(pid: 1, layer: 0, frame: display)
    static let cover = ScreenWindow(pid: 2, layer: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 400))

    @Test func aCoveredThingIsNotSeenAndOneThatPeeksOutIs() {
        #expect(!ScreenParts.isSeen(Self.button, own: 1, windows: [Self.cover, Self.behind], display: Self.display))
        let peeks = CGRect(x: 380, y: 100, width: 80, height: 30)
        #expect(ScreenParts.isSeen(peeks, own: 1, windows: [Self.cover, Self.behind], display: Self.display))
    }

    @Test func aWindowBehindDoesNotCoverWhatIsInFrontOfIt() {
        // The button is in the first window; the one covering it sits behind.
        #expect(ScreenParts.isSeen(Self.button, own: 0, windows: [Self.behind, Self.cover], display: Self.display))
    }

    @Test func seeThroughOverlaysAndTransparentWindowsCoverNothing() {
        let overlay = ScreenWindow(pid: 3, layer: 25, frame: Self.display)
        #expect(ScreenParts.isSeen(Self.button, own: 1, windows: [overlay, Self.behind], display: Self.display))
        let clear = ScreenWindow(pid: 2, layer: 0, frame: Self.display, alpha: 0)
        #expect(ScreenParts.isSeen(Self.button, own: 1, windows: [clear, Self.behind], display: Self.display))
        // Covering the whole display on layer 0 is an ordinary window: it does cover.
        let plain = ScreenWindow(pid: 2, layer: 0, frame: Self.display)
        #expect(!ScreenParts.isSeen(Self.button, own: 1, windows: [plain, Self.behind], display: Self.display))
    }

    @Test func aThingHasFivePointsMiddleAndQuarterInFromEachCorner() {
        #expect(ScreenParts.points(of: Self.button) == [
            CGPoint(x: 140, y: 115), CGPoint(x: 120, y: 107.5), CGPoint(x: 160, y: 107.5),
            CGPoint(x: 120, y: 122.5), CGPoint(x: 160, y: 122.5),
        ])
    }
}
