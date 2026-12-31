import AppKit
import CoreVideo
import Foundation
@preconcurrency import WebRTC

/// One window or display this Mac shares in a room: its capture, its picture, and what the owner keeps out of it.
/// A room has any number of these (RoomVideoSender.shares).
@MainActor
final class RoomSharedScreen {
    let surfaceID: String
    private let tracks: [RoomPictureWay: RTCVideoTrack]
    private let backend: any ActorSurfaceBufferCaptureBackend
    let sink: RoomPictureSink
    private let mask: SecureFieldMask
    /// The picture friends keep while macOS gives no recording.
    private var kept: CVPixelBuffer?
    private var token: ActorSurfaceStreamToken?
    /// Asks macOS again for a recording that ended, so many seconds after that.
    private var again: Task<Void, Never>?
    private let retryGap: Double
    private var windowID: CGWindowID?
    private var displayID: CGDirectDisplayID?
    var controlSurface: HostControlDoor.Surface? {
        guard !isStopped, token != nil else { return nil }
        if let windowID, let windowOwner { return .window(windowID, of: windowOwner) }
        return displayID.map { .display($0) }
    }
    private var windowOwner: pid_t?
    private var isStopped = false
    /// The keep-out choice in force, and the watch that looks again when apps change.
    private var keepOutNow: ScreenKeepOutInputs
    private var keepOutWatch: [NSObjectProtocol] = []
    private var keepOutTimer: Task<Void, Never>?
    private(set) var bounds: RoomSurfaceBounds?
    /// The window closed, macOS gives no picture of the display, or a keep-out choice could not be applied. Said once, after it stopped.
    private let onEnded: @MainActor (String) -> Void
    private let onCaptureInterrupted: @MainActor () -> Void

    init(surfaceID: String, keepOut: ScreenKeepOutInputs, factory: RTCPeerConnectionFactory,
         backend: any ActorSurfaceBufferCaptureBackend, mask: SecureFieldMask, retryGap: Double,
         onCaptureInterrupted: @escaping @MainActor () -> Void, onEnded: @escaping @MainActor (String) -> Void) {
        self.onCaptureInterrupted = onCaptureInterrupted
        (self.surfaceID, self.backend, self.mask, self.retryGap, self.onEnded, keepOutNow) = (surfaceID, backend, mask, retryGap, onEnded, keepOut)
        // The shared encoder knows itself how a screen is sent best. WebRTC's own ones have to be told that it is one.
        let sources = RoomPictureWay.allCases.map { way in (way, factory.videoSource(forScreenCast: way == .own)) }
        tracks = Dictionary(uniqueKeysWithValues: sources.map { way, source in (way, factory.videoTrack(with: source, trackId: "xdive-screen-\(surfaceID)-\(way)")) })
        let takers = sources.map { way, source in (way, source, RTCVideoCapturer(delegate: source)) }
        sink = RoomPictureSink { picture, timeStampNs, reason in
            SharedVideoEncoder.mark(picture, screen: surfaceID)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: ._0, timeStampNs: timeStampNs)
            for (way, source, capturer) in takers where reason != .sharper || way == .shared { source.capturer(capturer, didCapture: frame) }
        }
        // The recording hides what has to be hidden. This is about the picture friends have when none comes from there.
        mask.news(for: self) { [weak self] isHidden in
            Task { @MainActor in
                guard let self else { return isHidden() }
                if self.sink.blacken(self.kept) { self.sink.afterHold(isHidden) }
            }
        }
    }

    func track(_ way: RoomPictureWay) -> RTCVideoTrack? { tracks[way] }

    /// False, and nothing is captured, when its passwords can't be hidden, the chosen window or display is not there, or this was
    /// stopped meanwhile.
    func start(actorID: String, scopeID: String, scopeTarget: String?) async -> Bool {
        guard await record(actorID, scopeID, scopeTarget) else {
            stop()
            return false
        }
        startKeepOutWatch()
        return true
    }

    private func record(_ actorID: String, _ scopeID: String, _ scopeTarget: String?) async -> Bool {
        guard backend.hidesPasswords else { return false }
        let chosen = scopeTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Runs on the capture queue: no main-actor hop, so a busy interface cannot stall the picture.
        let onBuffer: @Sendable (CVPixelBuffer, UInt64) -> Void = { [sink] buffer, captured in
            sink.push(buffer, captured: captured)
        }
        let startedWith = keepOutNow
        var token: ActorSurfaceStreamToken?
        if scopeID == "window" {
            let windows = await backend.listWindowCandidates()
            // The window the owner picked, by its id. A window that is gone shares nothing; it never moves to another.
            if let window = RoomWindowChoice.pick(chosen, in: windows, excludingBundleID: Bundle.main.bundleIdentifier) {
                windowID = window.windowID
                let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]]
                windowOwner = (rows?.first?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                token = await backend.startWindowBufferStream(
                    actorID: actorID, candidate: window, maxEdgePx: RoomVideoSender.maxEdgePx, maxFPS: RoomVideoSender.maxFPS,
                    onBuffer: onBuffer, onEnded: { [weak self] why in Task { @MainActor in self?.end(why) } }
                )
            }
        } else if let display = RoomVideoSender.displayID(scopeID: scopeID, scopeTarget: scopeTarget) {
            displayID = display
            token = await backend.startDisplayBufferStream(
                actorID: actorID, displayID: display, label: chosen.isEmpty ? "Shared Screen" : chosen,
                maxEdgePx: RoomVideoSender.maxEdgePx, maxFPS: RoomVideoSender.maxFPS, keepOut: startedWith, onBuffer: onBuffer,
                onEnded: { [weak self] why in
                    Task { @MainActor in
                        if why == ScreenCaptureKitSurfaceBackend.stoppedInMacOS { self?.end(why) } else { self?.recordAgain(actorID, scopeID, scopeTarget) }
                    }
                }
            )
        }
        // Stopped while capture was starting: a stream that just began is stopped too.
        guard !isStopped, let token else {
            token?.stop()
            return false
        }
        (self.token, kept) = (token, nil)
        if keepOutNow != startedWith {
            // The choice changed while the capture was starting: the filter it began with is out of date.
            sink.hold()
            Task { @MainActor [weak self] in await self?.applyKeepOut() }
        }
        return true
    }

    /// macOS ended the recording of a display, for example while it slept. It is asked for again for half a minute, the same way as
    /// before: friends keep the last picture until then, and never get one that wasn't checked for passwords. When something else has to be
    /// hidden meanwhile, it is black.
    private func recordAgain(_ actorID: String, _ scopeID: String, _ scopeTarget: String?) {
        guard !isStopped else { return }
        (token, kept) = (nil, sink.latestPicture())
        onCaptureInterrupted()
        again = Task { [weak self, retryGap] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(retryGap))
                guard let self, !Task.isCancelled else { return }
                if await record(actorID, scopeID, scopeTarget) { return await applyKeepOut() }
            }
            self?.end(RoomVideoSender.noPicture)
        }
    }

    func stop() {
        isStopped = true
        mask.news(for: self, nil)
        kept = nil
        keepOutWatch.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        keepOutWatch = []
        keepOutTimer?.cancel()
        keepOutTimer = nil
        again?.cancel()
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
        guard windowID == nil else { return } // a shared window shows only itself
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
