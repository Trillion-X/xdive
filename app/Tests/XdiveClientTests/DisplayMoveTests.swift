import CoreVideo
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// Private mode follows the shared app to another display (public #844).
/// Synthetic windows, displays and a fake filter switch: no real capture,
/// display, window or permission is used.
@Suite struct DisplayMoveTests {
    typealias Window = (x: Double, y: Double, w: Double, h: Double)
    /// Two 80x60 pt displays at scale 2, so both give 160x120 frames: the
    /// frame size alone could not tell an old-display frame from a new one.
    static let first = SecureFieldMaskTests.area  // id 1 at (-240, 40)
    static let second = DisplayGeometry(id: 2, x: 0, y: 0, widthPt: 80, heightPt: 60, scale: 2)
    static let onFirst: Window = (-230, 50, 40, 30)
    static let onSecond: Window = (10, 10, 40, 30)

    final class Box: @unchecked Sendable {
        var frames: [CapturedFrame] = []
        var windows: [Window] = [DisplayMoveTests.onFirst]
        var requests: [UInt32] = []
        var pending: ((ScreenCapturer.DisplayMove?) -> Void)?
        var errors: [String] = []
        var snapshots = 0
        /// The window on another desktop as it is now, and what a scan of it finds.
        var elsewhere: CaptureSource.Window?
        var scan = SecureFieldMask.Scan(rects: [])
    }

    func capturer() throws -> (ScreenCapturer, Box) {
        let box = Box()
        var options = CaptureOptions()
        options.mode = .app
        options.targetApp = String(getpid())
        options.cropToTarget = false
        let c = ScreenCapturer(options: options, clock: SessionClock()) { box.frames.append($0) }
        c.bound = try #require(ProcessIdentity.of(getpid()))
        c.display = Self.first
        c.fullDisplay = Self.first
        c.secureFields = { _, _, _ in .mask([]) }
        c.appWindows = { _ in box.windows }
        c.displays = { [Self.first, Self.second] }
        c.onError = { box.errors.append($0) }
        c.retarget = { dest, id, done in
            #expect(id == c.bound)  // the same process instance, never another
            box.requests.append(dest)
            box.pending = done
        }
        return (c, box)
    }

    /// One complete stream frame; `displayTime` nil like a snapshot.
    func frame(_ c: ScreenCapturer, displayTime: UInt64? = nil) throws {
        c.lastRegionCheck = -10  // the once-a-second check is due
        c.lastSent = -10  // the heartbeat is due, so an unchanged picture still goes out
        c.process(try SecureFieldMaskTests.white(), status: nil, displayTime: displayTime, captured: nil)
    }

    /// Finish the requested filter switch (nil: it failed), then let the capture queue apply it.
    func answer(_ box: Box, _ move: ScreenCapturer.DisplayMove?) throws {
        let done = try #require(box.pending)
        done(move)
    }

    func drain(_ c: ScreenCapturer) { c.queue.sync {} }

    @Test func movingTheWindowRetargetsTheFilterAndNoOldDisplayFrameIsSent() throws {
        let (c, box) = try capturer()
        try frame(c)
        #expect(box.frames.count == 1 && box.frames[0].display.id == 1 && box.requests.isEmpty)

        // The whole window is now on the second display.
        box.windows = [Self.onSecond]
        try frame(c)
        #expect(box.requests == [2])  // a new filter for display 2 is requested
        #expect(box.frames.count == 1)  // the old display's frame is dropped
        try frame(c)  // still switching: dropped, and no second request
        let before = c.filterGeneration
        c.lastCallback = -10
        c.lastSent = -10
        c.snapshot = { _, _ in box.snapshots += 1 }
        c.quietTick()  // no snapshot while the filter is switching
        #expect(box.frames.count == 1 && box.requests == [2] && box.snapshots == 0)

        let pending = try #require(box.pending)
        pending(ScreenCapturer.DisplayMove(full: Self.second, area: Self.second, filter: nil))
        drain(c)
        #expect(c.fullDisplay == Self.second && c.display == Self.second && c.movingTo == nil)
        #expect(c.filterGeneration != before)

        // A stream frame captured before the switch was applied is never used.
        try frame(c, displayTime: 1)
        #expect(box.frames.count == 1)

        // Frames after the switch show the second display, masked to the window there.
        try frame(c)
        let moved = try #require(box.frames.last)
        #expect(box.frames.count == 2 && moved.display.id == 2 && moved.windows == 1)
        #expect(box.frames.dropFirst().allSatisfy { $0.display.id == 2 })
        #expect(box.requests == [2] && box.errors.isEmpty)
    }

    @Test func aFailedMoveKeepsDroppingSaysSoOnceAndTriesAgain() throws {
        let (c, box) = try capturer()
        box.windows = [Self.onSecond]
        try frame(c)
        try answer(box, nil)
        drain(c)
        try frame(c)  // retried, still nothing of the old display
        #expect(box.requests == [2, 2] && box.frames.isEmpty && c.movingTo == 2)
        try answer(box, nil)
        drain(c)
        #expect(box.errors.count == 1 && box.errors[0].contains("reconnect"))
        // The window comes back: no move, frames of the first display flow again.
        box.windows = [Self.onFirst]
        try frame(c)
        #expect(c.movingTo == nil && box.frames.count == 1 && box.frames[0].display.id == 1)
    }

    @Test func aSnapshotAskedForBeforeTheMoveIsDropped() throws {
        let (c, box) = try capturer()
        var shot: ((CVPixelBuffer?) -> Void)?
        c.snapshot = { _, done in shot = done }
        c.lastCallback = -10
        c.lastSent = -10
        c.quietTick()  // asked with the first display's filter
        box.windows = [Self.onSecond]
        try frame(c)
        try answer(box, ScreenCapturer.DisplayMove(full: Self.second, area: Self.second, filter: nil))
        drain(c)
        let late = try #require(shot)
        late(try SecureFieldMaskTests.white())
        drain(c)
        #expect(box.frames.isEmpty)
    }

    // MARK: A window on another desktop

    /// Its picture has the size of the display's too. A password field is 10 pt in from its corner.
    static func elsewhere(x: Double = -250, _ pid: pid_t = getppid()) -> CaptureSource.Window {
        .init(id: 7, pid: pid, onScreen: false, layer: 0, x: x, y: 30, w: 80, h: 60)
    }
    static let password = CGRect(x: -240, y: 40, width: 20, height: 12)

    /// The app has no window in view, but one on another desktop, and the capture has followed it there. The app is the process that
    /// started this one: xdive's own windows are scanned on main.
    func capturerElsewhere(_ scan: SecureFieldMask.Scan) throws -> (ScreenCapturer, Box) {
        let (c, box) = try capturer()
        c.bound = try #require(ProcessIdentity.of(getppid()))
        (box.windows, box.elsewhere, box.scan) = ([], Self.elsewhere(), scan)
        c.appWindowElsewhere = { _, _ in box.elsewhere }
        c.maskAlone = { _ in
            let m = SecureFieldMask()
            (m.trusted, m.focused, m.inFocus, m.isRunning) = ({ true }, { _ in .none }, { nil }, { _ in true })
            (m.background, m.often) = ({ $1() }, { _ in })
            m.windows = { box.elsewhere.map { [.init(id: $0.id, pid: $0.pid, rect: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h))] } ?? [] }
            m.window = { [unowned m] id in m.windows().first { $0.id == id } }
            (m.scan, m.scanAll) = ({ _ in box.scan }, { _ in box.scan })
            return (m, { !box.scan.isCut })
        }
        try frame(c)
        #expect(box.requests == [1] && box.frames.isEmpty)
        try answer(box, .init(full: Self.first, area: Self.elsewhere().area(on: Self.first), filter: nil, alone: Self.elsewhere()))
        drain(c)
        return (c, box)
    }

    @Test func aPasswordInAWindowOnAnotherDesktopIsBlack() throws {
        let (c, box) = try capturerElsewhere(.init(rects: [Self.password]))
        for _ in 0..<3 { try frame(c) }
        #expect(box.requests == [1] && !box.frames.isEmpty)
        for sent in box.frames {
            #expect(sent.display == Self.elsewhere().area(on: Self.first) && sent.windows == 1)
            let (w, _, px) = MaskTests.luma(sent.jpeg)
            let at = try #require(Mapping(shotW: sent.width, shotH: sent.height, display: sent.display).toShot(Self.password.midX, Self.password.midY))
            #expect(at == (40, 32))
            #expect(px[at.y * w + at.x] < 40 && px[90 * w + 120] > 200)
        }
    }

    @Test func noPictureOfAWindowOnAnotherDesktopThatDidNotSayWhatIsInIt() throws {
        let (c, box) = try capturerElsewhere(.init(fields: [], isPart: true, isCut: true))
        for _ in 0..<3 { try frame(c) }
        #expect(box.frames.isEmpty && c.lastHold == .appUnknown)
        // So it is when accessibility doesn't know the window: that is no window without passwords.
        let unknown = ScreenCapturer.mask(of: Self.elsewhere()) { _ in nil }
        #expect(unknown.mask.scan(getppid()).isCut && unknown.mask.scanAll(getppid()).isCut && !unknown.isWhole())
    }

    @Test func aLookThatFailsAfterOneThatWorkedStopsThePictures() throws {
        let (c, box) = try capturerElsewhere(.init(rects: []))
        try frame(c)
        #expect(box.frames.count == 1)
        box.scan = .init(fields: [], isPart: true, isCut: true)
        for _ in 0..<3 { try frame(c) }
        #expect(box.frames.count == 1 && c.lastHold == .appUnknown)
        box.scan = .init(rects: [])
        try frame(c)
        #expect(box.frames.count == 2)
    }

    @Test func aWindowOnAnotherDesktopIsFollowedAndNeverWidenedToTheDisplay() throws {
        let (c, box) = try capturerElsewhere(.init(rects: []))
        try frame(c)
        #expect(box.frames.count == 1)
        // It moved: nothing goes out until the picture is of its new place.
        box.elsewhere = Self.elsewhere(x: -235)
        c.lastRegionCheck = c.clock.now()  // before the once-a-second check sees it
        c.lastSent = -10
        c.process(try SecureFieldMaskTests.white(), status: nil, displayTime: nil, captured: nil)
        #expect(box.frames.count == 1 && box.requests == [1])
        try frame(c)
        #expect(box.frames.count == 1 && box.requests == [1, 1])
        try answer(box, .init(full: Self.first, area: Self.elsewhere(x: -235).area(on: Self.first), filter: nil, alone: Self.elsewhere(x: -235)))
        drain(c)
        try frame(c)
        #expect(box.frames.count == 2 && box.frames.last?.display.x == -235)
        // It closed.
        box.elsewhere = nil
        try frame(c)
        #expect(box.frames.count == 2 && box.requests == [1, 1] && c.display.x == -235)
    }

    @Test func aWindowThatComesBackIntoViewIsShownAsBefore() throws {
        let (c, box) = try capturerElsewhere(.init(rects: []))
        try frame(c)
        #expect(box.frames.count == 1 && c.alone != nil)
        (box.windows, box.elsewhere) = ([Self.onFirst], nil)
        try frame(c)
        #expect(box.frames.count == 1 && box.requests == [1, 1])  // dropped while the filter is switching
        try answer(box, .init(full: Self.first, area: Self.first, filter: nil))
        drain(c)
        try frame(c)
        #expect(c.alone == nil && box.requests == [1, 1])
        #expect(box.frames.count == 2 && box.frames.last?.display == Self.first && box.frames.last?.windows == 1)
    }

    @Test func onlyAWholeMoveToOneDisplayCounts() {
        func moved(_ windows: [Window]) -> UInt32? {
            ScreenCapturer.movedDisplay(from: 1, displays: [Self.first, Self.second], windows: windows)
        }
        #expect(moved([Self.onSecond]) == 2)
        #expect(moved([Self.onFirst]) == nil)
        #expect(moved([]) == nil)  // hidden or minimised: not a move
        #expect(moved([Self.onFirst, Self.onSecond]) == nil)  // split across displays
        #expect(moved([(-200, 20, 300, 40)]) == nil)  // straddling the original display
        #expect(moved([(1000, 1000, 40, 30)]) == nil)  // off every display
    }
}
