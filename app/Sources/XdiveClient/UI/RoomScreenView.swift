import AppKit
import WebRTC

/// Draws one screen somebody in the room shares. It takes pictures only while it is in a window.
@MainActor
public final class RoomScreenView: NSView {
    private let track: RTCVideoTrack
    private let picture = RTCMTLNSVideoView()
    private(set) var isDrawing = false

    public init(_ screen: RoomScreen) {
        track = screen.track
        super.init(frame: .zero)
        picture.autoresizingMask = [.width, .height]
        addSubview(picture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("made in code only") }

    // The mouse is for whoever holds this view, not for the picture in it.
    public override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).map { _ in self } }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isDrawing != (window != nil) else { return }
        isDrawing = window != nil
        if isDrawing { track.add(picture) } else { track.remove(picture) }
    }
}

/// Reads the shape of the pictures that arrive, and tells each change.
final class RoomScreenShape: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let changed: @Sendable (CGSize) -> Void
    init(_ changed: @escaping @Sendable (CGSize) -> Void) { self.changed = changed }
    func setSize(_ size: CGSize) { changed(size) }
    func renderFrame(_ frame: RTCVideoFrame?) {}
}
