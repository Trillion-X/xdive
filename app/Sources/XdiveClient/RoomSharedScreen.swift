import AppKit
import CoreVideo
import Foundation
import SharedCameraBus
@preconcurrency import WebRTC

/// One window, display or camera this Mac shares in a room: its capture, its picture, and what the owner keeps out of it.
/// A room has any number of these (RoomVideoSender.shares).
@MainActor
final class RoomSharedScreen {
    let surfaceID: String
    private let tracks: [RoomPictureWay: RTCVideoTrack]
    private let backend: any ActorSurfaceBufferCaptureBackend
    private let camera: () -> any CameraCaptureBackend
    private let sink: RoomPictureSink
    private var token: ActorSurfaceStreamToken?
    private var windowID: CGWindowID?
    private var displayID: CGDirectDisplayID?
    private var isCamera = false
    private var isStopped = false
    /// The keep-out choice in force, and the watch that looks again when apps change.
    private var keepOutNow: ScreenKeepOutInputs
    private var keepOutWatch: [NSObjectProtocol] = []
    private var keepOutTimer: Task<Void, Never>?
    private(set) var bounds: RoomSurfaceBounds?
    /// The window closed, the display is gone, or a keep-out choice could not be applied. Said once, after it stopped.
    private let onEnded: @MainActor (String) -> Void

    init(surfaceID: String, keepOut: ScreenKeepOutInputs, factory: RTCPeerConnectionFactory,
         backend: any ActorSurfaceBufferCaptureBackend, camera: @escaping () -> any CameraCaptureBackend, onEnded: @escaping @MainActor (String) -> Void) {
        (self.surfaceID, self.backend, self.camera, self.onEnded, keepOutNow) = (surfaceID, backend, camera, onEnded, keepOut)
        // The shared encoder knows itself how a screen is sent best. WebRTC's own ones have to be told that it is one.
        let sources = RoomPictureWay.allCases.map { way in (way, factory.videoSource(forScreenCast: way == .own)) }
        tracks = Dictionary(uniqueKeysWithValues: sources.map { way, source in (way, factory.videoTrack(with: source, trackId: "xdive-screen-\(surfaceID)-\(way)")) })
        let takers = sources.map { way, source in (way, source, RTCVideoCapturer(delegate: source)) }
        sink = RoomPictureSink { picture, timeStampNs, reason in
            SharedVideoEncoder.mark(picture, screen: surfaceID)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: ._0, timeStampNs: timeStampNs)
            for (way, source, capturer) in takers where reason != .sharper || way == .shared { source.capturer(capturer, didCapture: frame) }
        }
    }

    func track(_ way: RoomPictureWay) -> RTCVideoTrack? { tracks[way] }

    /// False, and nothing is captured, when the chosen window or display is not there, or this was stopped meanwhile.
    func start(actorID: String, scopeID: String, scopeTarget: String?) async -> Bool {
        let chosen = scopeTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Runs on the capture queue: no main-actor hop, so a busy interface cannot stall the picture.
        let onBuffer: @Sendable (CVPixelBuffer) -> Void = { [sink] buffer in sink.push(buffer) }
        let onEnded: @Sendable (String) -> Void = { [weak self] why in Task { @MainActor in self?.end(why) } }
        let startedWith = keepOutNow
        var token: ActorSurfaceStreamToken?
        if scopeID == "window" {
            let windows = await backend.listWindowCandidates()
            // The window the owner picked, by its id. A window that is gone shares nothing; it never moves to another.
            if let window = RoomWindowChoice.pick(chosen, in: windows, excludingBundleID: Bundle.main.bundleIdentifier) {
                windowID = window.windowID
                token = await backend.startWindowBufferStream(
                    actorID: actorID, candidate: window, maxEdgePx: RoomVideoSender.maxEdgePx, maxFPS: RoomVideoSender.maxFPS,
                    onBuffer: onBuffer, onEnded: onEnded
                )
            }
        } else if scopeID == "camera" {
            isCamera = true
            token = await RoomCamera.start(chosen, backend: camera(), onBuffer: onBuffer, onEnded: onEnded)
        } else if let display = RoomVideoSender.displayID(scopeID: scopeID, scopeTarget: scopeTarget) {
            displayID = display
            token = await backend.startDisplayBufferStream(
                actorID: actorID, displayID: display, label: chosen.isEmpty ? "Shared Screen" : chosen,
                maxEdgePx: RoomVideoSender.maxEdgePx, maxFPS: RoomVideoSender.maxFPS, keepOut: startedWith, onBuffer: onBuffer, onEnded: onEnded
            )
        }
        // Stopped while capture was starting: a stream that just began is stopped too.
        guard !isStopped, let token else {
            token?.stop()
            stop()
            return false
        }
        self.token = token
        if keepOutNow != startedWith {
            // The choice changed while the capture was starting: the filter it began with is out of date.
            sink.hold()
            Task { @MainActor [weak self] in await self?.applyKeepOut() }
        }
        if !isCamera { startKeepOutWatch() }
        return true
    }

    func stop() {
        isStopped = true
        keepOutWatch.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        keepOutWatch = []
        keepOutTimer?.cancel()
        keepOutTimer = nil
        token?.stop()
        token = nil
        sink.close()
    }

    private func end(_ why: String) {
        guard !isStopped else { return }
        stop()
        onEnded(why)
    }

    // MARK: Pictures

    /// A still picture goes again when it is due, or at once when somebody starts to look.
    func resendIfDue() { sink.resendIfDue() }
    func restartStill() { sink.restartStill() }
    func counts() -> (pushed: Int, handed: Int) { sink.counts() }
    /// The longer side of the picture, in pixels.
    var longestSide: Int { sink.longestSide ?? RoomVideoSender.maxEdgePx }

    // MARK: Kept out

    /// The owner's choice for a whole screen: applied now, and looked at again when apps open or close and on a slow
    /// check (a new app's first window). A failure stops the share; the old filter is never kept.
    func setKeepOut(_ inputs: ScreenKeepOutInputs) {
        guard windowID == nil, !isCamera else { return } // these show only themselves
        if inputs != keepOutNow { sink.hold() }
        keepOutNow = inputs
        Task { @MainActor [weak self] in await self?.applyKeepOut() }
    }

    private func applyKeepOut() async { await keepOutApplier.request(keepOutNow) }

    /// Applies the newest choice, one at a time.
    private lazy var keepOutApplier = ScreenKeepOutApplier(
        apply: { [weak self] inputs in
            guard let self, let token = self.token else { return nil }
            if let why = await token.updateKeepOut(inputs) { return why }
            // Pictures wait for the newest filter: release only when no newer choice is waiting to be applied.
            if !self.isStopped, self.keepOutNow == inputs {
                self.sink.release()
                // Nothing moves on the screen: people who join late still get a picture.
                if self.sink.latestPicture() == nil { await token.sendStill() }
            }
            return nil
        },
        onFailure: { [weak self] why in self?.end(why) }
    )

    private func startKeepOutWatch() {
        let center = NSWorkspace.shared.notificationCenter
        keepOutWatch = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.applyKeepOut() }
            }
        }
        keepOutTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.applyKeepOut()
            }
        }
    }

    // MARK: Where it is

    /// The new place and size, when they changed. Windows and displays both come from the window server, with the origin
    /// at the top left of the main display.
    func newBounds() -> RoomSurfaceBounds? {
        guard let latest = sink.latestPicture() else { return nil }
        let frame: CGRect, scale: Double
        if let windowID {
            guard let place = RoomVideoSender.windowFrame(windowID) else { return nil }
            (frame, scale) = (place, RoomVideoSender.backingScale(x: place.midX, y: place.midY))
        } else if let displayID {
            frame = CGDisplayBounds(displayID)
            guard frame.width > 0, frame.height > 0 else { return nil }
            scale = Double(RoomVideoSender.screen(displayID: displayID)?.backingScaleFactor ?? 2)
        } else { return nil }
        let now = RoomSurfaceBounds(
            originX: Int(frame.minX.rounded()), originY: Int(frame.minY.rounded()),
            widthPt: Int(frame.width.rounded()), heightPt: Int(frame.height.rounded()),
            backingScale: scale, streamW: CVPixelBufferGetWidth(latest), streamH: CVPixelBufferGetHeight(latest)
        )
        guard now != bounds else { return nil }
        bounds = now
        return now
    }
}
