import AppKit
import Testing
import WebRTC
@testable import XdiveClient

@MainActor
@Test func aFriendsScreenIsDrawnOnlyWhileItIsInAWindow() {
    let factory = RTCPeerConnectionFactory()
    let track = factory.videoTrack(with: factory.videoSource(), trackId: "t")
    let view = RoomScreenView(RoomScreen(from: "ana", name: "Ana", surfaceID: "s", size: nil, track: track))
    // Never put on the screen.
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
    #expect(!view.isDrawing)
    window.contentView = view
    #expect(view.isDrawing)
    #expect(view.hitTest(NSPoint(x: 10, y: 10)) === view)
    window.contentView = nil
    #expect(!view.isDrawing)
}
