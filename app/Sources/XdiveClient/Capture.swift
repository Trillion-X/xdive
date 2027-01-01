import CaptureTheScreen
import CoreImage
import CoreMedia
import Foundation
import XdiveCore
import ImageIO
@preconcurrency import ScreenCaptureKit
import os
import ShareLiveData
import UniformTypeIdentifiers

/// One encoded screen frame, ready for the wire.
public struct CapturedFrame: Sendable {
    public var jpeg: Data
    public var seq: UInt32
    public var ts: Double
    public var width: Int
    public var height: Int
    /// The screen area this frame shows: the whole display, or (when cropped
    /// to the target app) the app's windows, as a display-like geometry so
    /// `Mapping` works unchanged.
    public var display: DisplayGeometry
    public var changedRect: [Int]?
    public var cropped = false
    /// Target-app capture: how many of the app's windows the frame shows.
    public var windows: Int?
    /// When ScreenCaptureKit captured the pixels (session clock, at most `ts`);
    /// nil when unknown, e.g. the gray placeholder frame.
    public var captured: Double?

    /// The running copy of the app it shows, nil for a whole screen.
    public var app: ProcessIdentity?
    var screensCaptureTime: UInt64? = nil

    public var mapping: Mapping {
        var view = Mapping(shotW: width, shotH: height, display: display)
        view.observe(app)
        return view
    }
    public var meta: FrameMeta {
        FrameMeta(seq: seq, width: width, height: height, display: display.id, scale: display.scale, changedRect: changedRect,
                  region: cropped ? [display.x, display.y, display.widthPt, display.heightPt] : nil, windows: windows,
                  captured: captured.map { min($0, ts) })
    }
}

public struct CaptureOptions: Sendable {
    public var maxFPS: Double = 4
    public var maxEdge: Int = 1280
    public var jpegQuality: Double = 0.7
    /// Send at least one frame this often even when nothing changed (s).
    public var heartbeat: Double = 1.0
    /// Let the model see xdive's own windows (governed generically by `WindowPolicyStore`, default `true` via starter DATA).
    public var includeOwnWindows = true
    /// `screen`: the whole display, every window. `app` (Private mode): only
    /// `targetApp`'s windows, masked; nothing at all without a target app.
    public var mode: CaptureMode = .defaultMode
    /// The app input is aimed at (name, bundle id or pid). In `app` mode
    /// only its windows are captured, at their screen positions.
    public var targetApp: String?
    /// Private mode with a target app: mask, crop and bind to its process.
    public var guardsFrames: Bool { mode.guardsFrames(targetApp: targetApp) }
    /// How long a just-launched target app gets to appear on screen.
    public var targetWait: Double = 5
    /// With a target app, crop frames to the bounding box of its windows
    /// instead of sending the whole display with everything else black.
    /// Fewer pixels to encode and upload, fewer image tokens, and larger
    /// targets for the model to point at. The window mask still applies.
    public var cropToTarget = true
    public var displayID: CGDirectDisplayID = CGMainDisplayID()
    /// Never another display when that one is gone.
    public var isOnlyThatDisplay = false
    /// `targetApp` was picked by the person, so it may be one that keeps their passwords. An AI may not ask for such a one.
    public var isPickedByThem = false
    func isClosed(_ app: pid_t, isManager: (pid_t) -> Bool = { !PasswordManagers.among([$0]).isEmpty }) -> Bool { !isPickedByThem && isManager(app) }
    public init() {}
}

/// The person's yes to what is seen on their screen. Until they gave it, no part of xDive takes a picture of anything here or
/// reads out what is on it, for whomever that would be. Whom it may go to is `Disclosure.Consent`.
public enum ScreenConsent {
    private static let yes = OSAllocatedUnfairLock(initialState: false)
    public static var isGiven: Bool { yes.withLock { $0 } }
    public static func set(_ isGiven: Bool) { yes.withLock { $0 = isGiven } }
}

/// ScreenCaptureKit capture of one display. When the service is on this computer, every picture goes, as sharp as the screen is,
/// into memory it and its AIs look at (`LiveScreen`), and nothing is captured while nobody looks. A service on another
/// computer gets JPEGs: change-gated by SCFrameStatus plus a cheap luma diff, downscaled, session-clock timestamped. Either
/// way the numbers strictly increase.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let options: CaptureOptions
    let clock: SessionClock
    let onFrame: (CapturedFrame) -> Void
    public var onError: ((String) -> Void)?
    /// Diagnostics (target window changes, region switches), logged only,
    /// never sent to the brain.
    public var onLog: ((String) -> Void)?
    var stream: SCStream?
    /// The one that is being started.
    private var coming: SCStream?
    /// A picture on its way is as urgent as drawing one: on a busy Mac it would wait behind builds otherwise.
    let queue = DispatchQueue(label: "ai.xdive.capture", qos: .userInteractive)
    var gate = FrameGate()
    var seq: UInt32 = 0
    var lastSent: Double = -1
    let ci = CIContext(options: [.cacheIntermediates: false])
    var display: DisplayGeometry
    public private(set) var framesSeen = 0
    public private(set) var framesSent = 0
    /// Brings the pictures onto the live screen. Nil: they are sent.
    private(set) var live: LivePictures?
    /// The live screen looks like this now: the number of the look, and where a spot in it is. On the capture queue, a few times
    /// a second at most.
    var onShown: ((UInt32, Mapping) -> Void)?
    var omniCapture: OmniCapture?

    public init(options: CaptureOptions, clock: SessionClock, live screen: LiveScreen? = nil, onFrame: @escaping (CapturedFrame) -> Void) {
        self.options = options
        self.clock = clock
        self.onFrame = onFrame
        self.display = Displays.geometry(for: options.displayID)
        self.fullDisplay = display
        super.init()
        if options.includeOwnWindows { secureFields = { SecureFieldMask.shared.look($0, since: $1, changed: $2) { _ in false } } }
        live = screen.map(pictures)
        screen?.onWish { [weak self] in self?.queue.async { self?.settle() } }
    }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// What macOS says is on the screen now: everything xDive takes a picture of starts here, and nothing does before the person's
    /// yes (`ScreenConsent`).
    static func screenContent(desktop: Bool = true, onScreenOnly: Bool = false, mayLook: Bool = ScreenConsent.isGiven,
                              ask: (_ desktop: Bool, _ onScreenOnly: Bool) async throws -> SCShareableContent = askMacOS) async throws -> SCShareableContent {
        guard mayLook else { throw SCStreamError(.userDeclined) }
        return try await ask(desktop, onScreenOnly)
    }

    /// The tests' own program is told no, as macOS says it. Otherwise macOS asks the person whether the app that started the tests
    /// may record their screen.
    private static func askMacOS(desktop: Bool, onScreenOnly: Bool) async throws -> SCShareableContent {
        if ["swiftpm-testing-helper", "xctest"].contains(ProcessInfo.processInfo.processName) { throw SCStreamError(.userDeclined) }
        return try await onceMore { try await .excludingDesktopWindows(!desktop, onScreenWindowsOnly: onScreenOnly) }
    }

    /// Now and then macOS says at once that the person doesn't allow it, though they do: 2 of 130 starts. The same question right after
    /// is answered. A person who says no takes longer, and one who took the permission away is told no again.
    static func onceMore<T>(isAllowed: () -> Bool = CGPreflightScreenCaptureAccess, now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                            _ ask: () async throws -> T) async throws -> T {
        let began = now()
        do { return try await ask() } catch let no as SCStreamError where no.code == .userDeclined && now() - began < 0.3 && isAllowed() { return try await ask() }
    }

    /// The running process for `targetApp`: a pid, or the same lookup the
    /// executor uses (bundle id, then name), so capture and input agree on
    /// one process even when a second instance of the app is running.
    static func targetProcess(_ target: String) -> NSRunningApplication? {
        if let pid = Int32(target) { return NSRunningApplication(processIdentifier: pid) }
        return Apps.find(target)
    }

    /// The target's SCRunningApplication, matched by pid, when that process
    /// has a window, in view or on another desktop.
    static func capturableApp(pid: pid_t, in content: SCShareableContent) -> SCRunningApplication? {
        guard !windowBounds(pid: pid).isEmpty else { return nil }
        return content.applications.first { $0.processID == pid }
    }

    public func start() async throws {
        do { try await begin() } catch {
            queue.async { self.switching = false }
            throw error
        }
    }

    /// An app ended. When it is the shared one, there is nothing more to capture, also when nobody looks now.
    func ended(_ app: pid_t) { queue.async { if self.bound?.pid == app, !self.stopped { self.appExited() } } }

    private func begin() async throws {
        queue.sync {
            (hasBegun, switching, pace) = (true, true, max(1, live?.screen.wish ?? 1))
            filterGeneration &+= 1
        }
        wireMaskLog()
        var content = try await ScreenCapturer.screenContent()
        // A just-launched app can take a moment to appear in the shareable
        // content. Wait for it; never fall back to the whole display, or the
        // model would see everything else on screen.
        var targetApp: SCRunningApplication?
        var running: NSRunningApplication?
        if options.mode == .app, let target = options.targetApp {
            // After a rest it is still the same instance, or nothing.
            if let bound, !boundAlive(bound) { throw Self.stoppedError }
            let deadline = Date().addingTimeInterval(options.targetWait)
            while true {
                running = bound.map { NSRunningApplication(processIdentifier: $0.pid) } ?? Self.targetProcess(target)
                if let pid = running?.processIdentifier { targetApp = Self.capturableApp(pid: pid, in: content) }
                if targetApp != nil || !(Date() < deadline) { break }  // `<` only: see #1167
                try await Task.sleep(nanoseconds: 250_000_000)
                content = try await ScreenCapturer.screenContent()
            }
        }
        if stopped { throw Self.stoppedError }  // stop() during the startup wait
        if let app = running?.processIdentifier, options.isClosed(app) {
            throw NSError(domain: "xdive", code: 4, userInfo: [NSLocalizedDescriptionKey: "this app keeps your passwords, so no AI sees it"])
        }
        let plan = CaptureSource.choose(mode: options.mode, targetApp: options.targetApp, appCapturable: targetApp != nil)
        let noWindow = NSError(domain: "xdive", code: 2, userInfo: [NSLocalizedDescriptionKey:
            options.targetApp.map { "target app '\($0)' has no capturable window; not capturing anything else" }
                ?? "Private mode needs an app to share; not capturing anything"])
        if plan == .refuse { throw noWindow }
        // With a target app, capture the display that holds its first
        // window in view (it may live on a secondary display), else the one
        // that holds its window on another desktop.
        var displayID = options.displayID
        if let pid = targetApp?.processID {
            let seen = Set(Self.windowsInView(pid: pid).map(\.id)), its = seen.isEmpty ? Self.windowElsewhere(pid: pid).map { [$0.id] } ?? [] : seen
            if let w = content.windows.first(where: { its.contains($0.windowID) }),
               let d = content.displays.first(where: { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) }) {
                displayID = d.displayID
            }
        }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? (options.isOnlyThatDisplay ? nil : content.displays.first) else {
            throw NSError(domain: "xdive", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
        }
        fullDisplay = Displays.geometry(for: scDisplay.displayID)
        display = fullDisplay
        let filter: SCContentFilter
        switch plan {
        case .targetApp:
            // Bind to this process instance (pid + start time) for the whole
            // capture; a later owner of the same pid is never captured.
            guard let app = targetApp, let id = ProcessIdentity.of(app.processID), bound == nil || bound == id else { throw Self.stoppedError }
            guard let its = Self.show(app, on: scDisplay, in: content, crop: options.cropToTarget), let only = its.filter else { throw noWindow }
            filter = only
            bound = id
            display = its.area
            alone = its.alone.map(watched)
            // Crop only here, to the process matched and bound above.
            if options.cropToTarget {
                targetPID = id.pid
                onLog?("capture region \(Self.describe(display)); windows: \(Self.regionWindows(pid: id.pid))")
            }
        case .display:
            // Whole display: only in screen mode, never in Private mode.
            guard options.mode == .screen else { throw Self.stoppedError }
            let whole = Self.displayFilter(scDisplay, content: content, includeOwn: options.includeOwnWindows, me: getpid())
            filter = whole.filter
            let now = ShareFilterState(whole, keptOut: .init())
            follow(scDisplay, now)
            queue.sync { leftOut = now }
        case .refuse:
            throw Self.stoppedError  // handled above; never capture on refuse
        }
        try await run(filter)
    }

    /// The last step of every beginning: what the pictures show is set by now, so the first one already is of the right place.
    private func run(_ filter: SCContentFilter) async throws {
        let s = SCStream(filter: filter, configuration: configuration(), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if stopped { throw Self.stoppedError }
        queue.sync { coming = s }
        do { try await s.startCapture() } catch {
            queue.sync { if coming === s { coming = nil } }
            throw error
        }
        queue.async { [self] in
            switching = false
            // stop() raced the asynchronous start, or it ended before it began.
            guard !stopped, coming === s else {
                Self.end(s)
                return beginAgain()
            }
            (stream, coming, snapshotFilter, streamsSince) = (s, nil, filter, clock.now())
            (lastRegionCheck, lastCallback) = (streamsSince, streamsSince)
            startWatchdog()
            settle()
        }
    }

    /// A second later, from the start. With a live screen only while somebody looks.
    private func beginAgain() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !stopped, stream == nil, !switching else { return }
            guard live == nil else { return settle() }
            switching = true
            Task { do { try await self.start() } catch { self.beginAgain() } }
        }
    }

    private static func end(_ s: SCStream, then: @escaping @Sendable () -> Void = {}) {
        Task {
            try? await s.stopCapture()
            then()
        }
    }

    // MARK: Only while somebody looks

    /// How many pictures a second the stream gives.
    private var pace = 0
    /// The stream begins, changes or ends. Only one of these at a time.
    private var switching = false
    private var hasBegun = false
    private var streamsSince = 0.0
    /// Beginning again after a rest failed.
    public var onFailure: ((Error) -> Void)?

    /// Brings the stream to what is wanted of the live screen. When nobody looks, nothing is captured, nothing is asked about
    /// passwords, and there is nothing to be seen. Runs on the capture queue.
    private func settle() {
        guard let live, !stopped, !switching, !regionPending, movingTo == nil else { return }
        let wish = live.screen.wish
        guard let s = stream else {
            guard wish > 0, hasBegun else { return }  // the first time, `start` begins it
            switching = true
            Task {
                do { try await start() } catch {
                    onFailure?(error)
                    if Self.hasPermission { queue.asyncAfter(deadline: .now() + 2) { self.settle() } }
                }
            }
            return
        }
        if wish == 0 {
            // It shows what it can do once, however soon nobody looks: that is how the app knows it may capture at all.
            guard live.screen.isShown || clock.now() - streamsSince > 3 else { return }
            switching = true
            letGo()
            if holdReported != nil { onHold?(nil, holdSince ?? 0) }
            (lastHold, holdSince, holdReported) = (nil, nil, nil)
            Self.end(s) {
                self.queue.async {
                    self.switching = false
                    self.settle()  // somebody may look again by now
                }
            }
        } else if wish != pace {
            (switching, pace) = (true, wish)
            s.updateConfiguration(configuration()) { [weak self] error in
                self?.queue.async {
                    self?.switching = false
                    if error == nil { self?.settle() } else { self?.pace = 0 }  // tried again at the next tick
                }
            }
        }
    }

    /// There is no stream any more, and nothing to be seen. What was on its way for it is void.
    private func letGo() {
        (stream, coming, movingTo, regionPending) = (nil, nil, nil, false)
        filterGeneration &+= 1
        watchdog?.cancel()
        watchdog = nil
        live?.rest()
    }

    private func pictures(on screen: LiveScreen) -> LivePictures {
        let gate = PictureGate(queue: queue, ask: { [weak self] in self?.whatToHide($0, $1, $2) ?? .init(found: .hold(.focusedUnknown)) },
                               fields: { [weak self] in self?.fields(of: $0.verdict) })
        gate.bound = { [weak self] in self?.bound }
        gate.getNewer = { [weak self] isOver in
            self?.takeSnapshot { _ in true }  // never two at once
            isOver()
        }
        gate.mayShow = { [weak self] in
            guard let self, !self.stopped else { return false }
            return self.bound.map(self.boundAlive) ?? !self.options.guardsFrames
        }
        let live = LivePictures(screen, gate: gate)
        live.publish = { [weak self] captured, handOff in
            OwnWindows.publishScreenCapture(at: captured, allowed: { self?.screensCaptureAllows(captured) == true }, handOff) ?? false
        }
        live.onApproved = { [weak self] picture, cover in
            guard let self, let visibility = picture.omniVisibility,
                  !stopped, !regionPending, movingTo == nil, leftOut?.isFromBefore(picture.shownAt) != true else { return }
            let area = picture.area
            let sx = area.widthPt / Double(CVPixelBufferGetWidth(picture.pixels))
            let sy = area.heightPt / Double(CVPixelBufferGetHeight(picture.pixels))
            guard screensCaptureAllows(visibility.filterSelectedAt) else { return }
            let masks = cover.map {
                CGRect(x: area.x + Double($0.x) * sx, y: area.y + Double($0.y) * sy,
                       width: Double($0.w) * sx, height: Double($0.h) * sy)
            }
            omniCapture?.screen(picture.pixels, display: area, visibility: visibility, secureFields: masks)
        }
        live.onShown = { [weak self] number, area in
            guard let self else { return }
            self.framesSent += 1
            self.lastSent = self.clock.now()
            self.seq = number
            self.untold = (number, area)
            self.tellShown()
        }
        return live
    }

    /// What must not be seen now. Runs beside the capture queue.
    private func whatToHide(_ now: PictureGate.Moment, _ shown: Double, _ changed: [CGRect]?) -> PictureGate.Answer {
        guard options.guardsFrames else { return .init(found: secureFields(.screen(front: now.front), shown, changed)) }
        guard let id = now.bound else { return .init(found: .hold(.focusedUnknown)) }
        return whatToHide(of: id.pid, shown, changed)
    }

    /// The same for the shared app: its password fields, and the windows outside which everything is black.
    private func whatToHide(of app: pid_t, _ shown: Double, _ changed: [CGRect]?) -> PictureGate.Answer {
        guard let alone else { return .init(found: secureFields(.app(app), shown, changed), windows: appWindows(app)) }
        let its = alone.window, place = CGRect(x: its.x, y: its.y, width: its.w, height: its.h)
        func isThere() -> Bool { alone.mask.window(its.id).map { $0.pid == app && $0.rect == place } ?? false }
        // Where a field is in the picture is counted from the window. When that moved or closed, nobody knows it.
        guard isThere() else { return .init(found: .hold(.appUnknown), windows: []) }
        var found = alone.mask.look(.app(app), since: shown)
        found.servesOnce = true  // it can move before the next picture
        // What was known stays known in the mask. But of a window nobody sees, only a complete look counts, and each time the last one.
        if !isThere() || !alone.isWhole() { found.verdict = .hold(.appUnknown) } else if found.isTooOld, case .mask = found.verdict { found.verdict = .hold(.onItsWay) }
        return .init(found: found, windows: [its.bounds])
    }

    private var untold: (number: UInt32, area: DisplayGeometry)?
    private var told: (number: UInt32, area: DisplayGeometry, at: Double)?

    /// Says what the live screen looks like now: at once when it shows another area, else at most four times a second, and once
    /// a second when nothing changed.
    private func tellShown() {
        let now = clock.now()
        guard let (number, area) = untold, let mapping = live?.screen.mapping(of: number),
              told.map({ $0.area != area || now - $0.at >= ($0.number == number ? 1 : 0.25) }) ?? true else { return }
        (untold, told) = (nil, (number, area, now))
        onShown?(number, mapping)
    }

    static let stoppedError = NSError(domain: "xdive", code: 3, userInfo: [NSLocalizedDescriptionKey: "capture stopped"])

    /// Set once by stop() (or when the bound process goes away); no frame is
    /// emitted afterwards.
    private let stopLock = NSLock()
    private var _stopped = false
    var stopped: Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return _stopped
    }

    var fullDisplay: DisplayGeometry
    var targetPID: pid_t?
    var lastRegionCheck: Double = 0

    private func configuration() -> SCStreamConfiguration { configuration(for: display, full: fullDisplay, isAlone: alone != nil) }

    /// `full`: the display the stream captures. `isAlone`: `area` is one window that is captured by itself.
    func configuration(for area: DisplayGeometry, full: DisplayGeometry, isAlone: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        let (w, h, shows) = picture(of: area, isAlone: isAlone)
        cfg.width = w
        cfg.height = h
        if isAlone {
            // Exactly the window fills the picture, so a place in it is a place in the window: no shadow around it, no sheet beside it.
            cfg.scalesToFit = true
            cfg.ignoreShadowsSingleWindow = true
            if #available(macOS 14.2, *) { cfg.includeChildWindows = false }
        } else if shows != full {
            cfg.sourceRect = CGRect(x: shows.x - full.x, y: shows.y - full.y, width: shows.widthPt, height: shows.heightPt)
        }
        if live != nil {
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, pace)))
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            cfg.colorSpaceName = CGColorSpace.sRGB
            // An AI hears where the pointer is. In the picture it would be a change each time somebody moves it.
            cfg.showsCursor = false
            cfg.queueDepth = 5  // up to three are held: one that waits, one that is asked about, and the last one shown
            return cfg
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, options.maxFPS.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = !isAlone  // the pointer is on the desktop in view
        cfg.queueDepth = 3
        return cfg
    }

    /// How many pixels a picture of `area` has, and what it shows of it.
    private func picture(of area: DisplayGeometry, isAlone: Bool) -> (width: Int, height: Int, area: DisplayGeometry) {
        if live != nil {
            let its = LiveScreen.pixels(of: area)
            return isAlone ? (its.width, its.height, area) : its  // a window is scaled to it, not cut
        }
        let (w, h) = Mapping.frameSize(widthPt: area.widthPt, heightPt: area.heightPt, scale: area.scale, maxEdge: options.maxEdge)
        return (w, h, area)
    }

    /// The crop for `pid`: the bounding box of exactly the windows the mask
    /// keeps (`windowsInView`), padded and clipped to the display. With none in
    /// view it is its window on another desktop. Nil when there is neither.
    ///
    /// It used to take every window of the process in any state and most
    /// layers, so a popup opened by typing, the capture indicator or a window
    /// on another Space could stretch the crop (872x776, 1280x439 seen live)
    /// while the mask still blacked those windows out.
    public static func appRegion(pid: pid_t, in display: DisplayGeometry, pad: Double = 8) -> DisplayGeometry? {
        let seen = windowsInView(pid: pid)
        return seen.isEmpty ? windowElsewhere(pid: pid)?.area(on: display) : CaptureSource.cropRegion(windows: seen.map(\.bounds), display: display, pad: pad)
    }

    /// Private mode's filter: only the bound app's windows on `d`.
    static func appFilter(_ d: SCDisplay, app: SCRunningApplication) -> SCContentFilter {
        SCContentFilter(display: d, including: [app], exceptingWindows: [])
    }

    /// What is captured of the bound app: its windows in view on `d`, or, when it has none in view, one that is on another desktop.
    /// A filter for a display only shows the desktop in view.
    static func show(_ app: SCRunningApplication, on d: SCDisplay, in content: SCShareableContent, crop: Bool) -> DisplayMove? {
        let pid = app.processID, full = Displays.geometry(for: d.displayID), seen = windowsInView(pid: pid)
        guard seen.isEmpty else {
            let area = crop ? CaptureSource.cropRegion(windows: seen.map(\.bounds), display: full) : nil
            return DisplayMove(full: full, area: area ?? full, filter: appFilter(d, app: app))
        }
        guard let one = windowElsewhere(pid: pid),
              let its = content.windows.first(where: { $0.windowID == one.id && $0.owningApplication?.processID == pid }) else { return nil }
        return DisplayMove(full: full, area: one.area(on: full), filter: SCContentFilter(desktopIndependentWindow: its), alone: one)
    }

    /// The display the shared app moved to, or nil. A move only when every
    /// normal window has left the original display and all of them fit on
    /// one other display: a hidden, straddling or split app is not a move.
    /// (From public #852 by jiangjiangshishi123.)
    static func movedDisplay(from original: UInt32, displays: [DisplayGeometry],
                             windows: [(x: Double, y: Double, w: Double, h: Double)]) -> UInt32? {
        let rects = windows.filter { $0.w >= 8 && $0.h >= 8 }.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        guard !rects.isEmpty else { return nil }
        var destination: UInt32?
        for display in displays {
            let area = CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt)
            if display.id == original && rects.contains(where: { area.intersects($0) }) { return nil }
            if rects.allSatisfy({ area.contains($0) }) {
                guard destination == nil else { return nil }
                destination = display.id
            }
        }
        return destination
    }

    // MARK: Display moves (public #844)

    /// A finished move: the new display, the area frames show, and the filter now on the stream. `alone`: the window it shows, when
    /// that is one on another desktop.
    struct DisplayMove {
        var full: DisplayGeometry
        var area: DisplayGeometry
        var filter: SCContentFilter?
        var alone: CaptureSource.Window?
    }

    /// The bound app's windows in view (Quartz points). Replaceable in tests.
    var appWindows: (pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] = { ScreenCapturer.windowsInView(pid: $0).map(\.bounds) }
    /// The one to show when none is in view. `now`: the one that is shown already. Replaceable in tests.
    var appWindowElsewhere: (pid_t, _ now: CGWindowID?) -> CaptureSource.Window? = { ScreenCapturer.windowElsewhere(pid: $0, now: $1) }
    /// What finds the password fields of such a window. Replaceable in tests.
    var maskAlone: (CaptureSource.Window) -> (mask: SecureFieldMask, isWhole: () -> Bool) = { ScreenCapturer.mask(of: $0) }

    /// A window on another desktop that is captured by itself, and what finds its password fields.
    struct Alone {
        var window: CaptureSource.Window
        var mask: SecureFieldMask
        /// The last time it was looked through, nothing was left out.
        var isWhole: () -> Bool
    }
    /// Nil: the picture is of a display. It is asked about beside the capture queue too.
    var alone: Alone? {
        get { aloneNow.withLockUnchecked { $0 } }
        set { aloneNow.withLockUnchecked { $0 = newValue } }
    }
    private let aloneNow = OSAllocatedUnfairLock<Alone?>(uncheckedState: nil)

    /// What is known of the same window stays known when it moves.
    private func watched(_ window: CaptureSource.Window) -> Alone {
        if let alone, alone.window.id == window.id { return Alone(window: window, mask: alone.mask, isWhole: alone.isWhole) }
        let (mask, isWhole) = maskAlone(window)
        mask.onLog = { [weak self] in self?.onLog?($0) }
        mask.news(for: self) { [weak self] isHidden in
            self?.queue.async { self?.live?.gate.hideMore() }
            isHidden()
        }
        return Alone(window: window, mask: mask, isWhole: isWhole)
    }
    /// Every connected display. Replaceable in tests.
    var displays: () -> [DisplayGeometry] = { Displays.all() }
    /// The display a move is waiting for; every frame is dropped meanwhile.
    var movingTo: UInt32?
    var moveFailReported: UInt32?
    /// Bumped whenever the filter changes: a snapshot asked for before is dropped.
    var filterGeneration = 0

    /// Point the running stream at display `dest` with the same Private-mode
    /// filter (only the bound process instance) and crop rule, then answer
    /// with the new geometry, or nil when it could not. Replaceable in tests.
    lazy var retarget: (UInt32, ProcessIdentity, @escaping (DisplayMove?) -> Void) -> Void = { [weak self] dest, id, done in
        guard let self, let s = self.stream else { return done(nil) }
        let crop = self.options.cropToTarget, wasAlone = self.alone != nil
        Task {
            guard let content = try? await ScreenCapturer.screenContent(),
                  let d = content.displays.first(where: { $0.displayID == dest }),
                  ProcessIdentity.stillBound(id, current: ProcessIdentity.of(id.pid)),
                  let app = ScreenCapturer.capturableApp(pid: id.pid, in: content),
                  let move = ScreenCapturer.show(app, on: d, in: content, crop: crop), let filter = move.filter else { return done(nil) }
            // A window by itself gets a stream of its own, and so does the display after it. See `followDisplay`.
            if wasAlone || move.alone != nil { return done(move) }
            do {
                try await s.updateContentFilter(filter)
                try await s.updateConfiguration(self.configuration(for: move.area, full: move.full, isAlone: false))
            } catch {
                // Half of it can have worked, so nobody knows any more what this stream shows. A new one begins.
                self.queue.async {
                    guard self.stream === s else { return }
                    Self.end(s)
                    self.letGo()
                    self.beginAgain()
                }
                return done(nil)
            }
            done(move)
        }
    }

    /// The display to capture next, or nil while the picture is of the right thing: the app's windows in view, else the one on
    /// another desktop, where it is now.
    private func nextDisplay(_ pid: pid_t) -> UInt32? {
        let seen = appWindows(pid), all = displays()
        func display(of w: (x: Double, y: Double, w: Double, h: Double)) -> UInt32 {
            all.first { CGRect(x: $0.x, y: $0.y, width: $0.widthPt, height: $0.heightPt).contains(CGPoint(x: w.x + w.w / 2, y: w.y + w.h / 2)) }?.id ?? fullDisplay.id
        }
        if let first = seen.first { return alone == nil ? Self.movedDisplay(from: fullDisplay.id, displays: all, windows: seen) : display(of: first) }
        guard let next = appWindowElsewhere(pid, alone?.window.id), next != alone?.window else { return nil }
        return display(of: next.bounds)
    }

    /// The shared app's windows all moved to another display, or to another
    /// desktop, or came back into view: the stream's filter stays on what
    /// capture started on, so frames there show no window and the view
    /// stalls. Move the filter to where they are.
    /// From the moment the move is seen until the new filter and
    /// configuration are live, every frame is dropped, so nothing of the old
    /// display (or mapped with its geometry) goes out after the move. A failed
    /// move keeps dropping and is tried again a second later.
    /// Returns true while a move is in progress. Runs on the capture queue.
    func followDisplay(_ id: ProcessIdentity) -> Bool {
        guard let dest = nextDisplay(id.pid) else {
            movingTo = nil  // back on (or partly on) the capture display, or closed: no move
            return false
        }
        if movingTo != dest { onLog?("capture display \(fullDisplay.id) -> \(dest): the shared app's windows moved") }
        movingTo = dest
        regionPending = true
        filterGeneration &+= 1
        let number = filterGeneration
        retarget(dest, id) { [weak self] move in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                guard self.filterGeneration == number else { return }  // the stream was let go of meanwhile
                self.regionPending = false
                guard let move, !self.stopped, self.movingTo == dest else {
                    if move == nil, self.moveFailReported != dest {
                        self.moveFailReported = dest
                        self.onError?("capture could not follow the shared app to another display or desktop; retrying, reconnect if it stays blank")
                    }
                    return
                }
                // A stream that has shown one window by itself only gives black pictures of a display from then on (macOS 15.7). And
                // with a new one no picture of the old place can be taken for one of the new.
                let isNew = self.alone != nil || move.alone != nil
                if isNew {
                    if let old = self.stream { Self.end(old) }
                    self.letGo()
                }
                self.alone = move.alone.map(self.watched)
                self.fullDisplay = move.full
                self.display = move.area
                if let filter = move.filter { self.snapshotFilter = filter }
                self.filterGeneration &+= 1
                self.regionSince = applied
                self.gate.reset()
                self.movingTo = nil
                self.moveFailReported = nil
                self.onLog?("capture region \(Self.describe(move.area)) on display \(move.full.id)")
                guard isNew, let filter = move.filter else { return }
                self.switching = true
                Task {
                    do { try await self.run(filter) } catch {
                        self.queue.async { (self.switching, self.coming) = (false, nil) }
                        self.beginAgain()
                    }
                }
            }
        }
        return true
    }

    /// Follow the target app's windows (moved to another display, moved,
    /// resized, a dialog opened). Runs on the capture queue at most once a second.
    func refreshRegionIfDue() {
        guard let id = bound, !regionPending, !switching, clock.now() - lastRegionCheck >= 1 else { return }
        lastRegionCheck = clock.now()
        if followDisplay(id) { return }
        guard let pid = targetPID, let s = stream else { return }
        if let onLog {
            // Diagnostics: every change in the process's windows (any layer,
            // on screen or not), even when the crop does not move.
            let wins = Self.regionWindows(pid: pid)
            if wins != lastWindowsLogged {
                lastWindowsLogged = wins
                onLog("capture windows: \(wins)")
            }
        }
        // No window to crop to (closed, minimised, screen locked): keep the
        // current crop instead of widening to the whole display. The mask
        // drops frames that show no window anyway.
        guard alone == nil, let next = CaptureSource.cropRegion(windows: appWindows(pid), display: fullDisplay), next != display else { return }
        onLog?("capture region \(Self.describe(display)) -> \(Self.describe(next))")
        // Until the new configuration is live, frames are dropped; afterwards
        // only frames captured after the switch (and of the new size) are
        // used, so no frame is masked or mapped with the other geometry.
        regionPending = true
        let number = filterGeneration
        s.updateConfiguration(configuration(for: next, full: fullDisplay, isAlone: false)) { [weak self] error in
            guard let self else { return }
            let applied = mach_absolute_time()
            self.queue.async {
                guard self.filterGeneration == number else { return }  // another stream runs by now
                if error == nil {
                    self.display = next
                    self.regionSince = applied
                    self.gate.reset()
                }
                self.regionPending = false
            }
        }
    }

    static func describe(_ g: DisplayGeometry) -> String {
        "\(Int(g.x)),\(Int(g.y)) \(Int(g.widthPt))x\(Int(g.heightPt))pt"
    }

    var lastWindowsLogged = ""

    /// Diagnostics: every window of `pid` (any layer, on screen or not), with
    /// the fields that decide whether the mask and crop (windowsInView) count it.
    static func regionWindows(pid: pid_t) -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return "?" }
        return list.compactMap { w -> String? in
            guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 8, r.height >= 8 else { return nil }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            let on = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            return "[layer \(layer) onscreen \(on) alpha \(alpha) \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))]"
        }.joined(separator: " ")
    }

    /// Capture-queue state for region switches (see refreshRegionIfDue).
    var regionPending = false
    var regionSince: UInt64 = 0

    /// The geometry `pb` was captured with, or nil when the frame may belong
    /// to a configuration other than the current one.
    func geometry(of pb: CVPixelBuffer, displayTime: UInt64?) -> DisplayGeometry? {
        if regionPending || movingTo != nil { return nil }
        if let t = displayTime, t < regionSince { return nil }
        let (w, h, shows) = picture(of: display, isAlone: alone != nil)
        guard CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h else { return nil }
        return shows
    }

    /// The whole display, filtered generically by `WindowPolicyStore` (`~/.xdive/window-policy.json`).
    /// Any app/window with `see: "hide"` is excluded; if xDive itself is configured as `see: "hide"`,
    /// `LiveMarks` overlay and `ScreenLayer` draw windows stay exempted while `drawVisible` is true.
    static func displayFilter(
        _ d: SCDisplay,
        content: SCShareableContent,
        includeOwn: Bool,
        me: pid_t,
        policy: WindowPolicyStore = .shared
    ) -> ShareFilter {
        let layer = OwnWindows.drawLayer()
        var excludedPIDs = Set<pid_t>()
        for app in content.applications {
            let pid = app.processID
            let isPM = !PasswordManagers.among([pid]).isEmpty
            let target = WindowPolicyTarget(
                bundleID: app.bundleIdentifier.isEmpty ? (pid == me ? (Bundle.main.bundleIdentifier ?? "ai.xdive.app") : nil) : app.bundleIdentifier,
                app: app.applicationName.isEmpty ? (pid == me ? "xDive" : nil) : app.applicationName,
                categories: isPM ? ["password_managers"] : []
            )
            let decision = policy.evaluate(target: target, actorScope: "owner_ai")
            if decision.see == .hide {
                excludedPIDs.insert(pid)
            } else if pid == me && !includeOwn && decision.ruleID == nil {
                excludedPIDs.insert(pid)
            }
        }
        let ownIncluded = !excludedPIDs.contains(me)
        let own = OwnWindowFilter.choose(includeOwn: ownIncluded, drawVisible: layer.visible, drawWindows: layer.ids)
        // Window-level `see: "hide"` rules (e.g. matching a specific window_title or window_id on an otherwise allowed app).
        let protected = OwnWindows.screensCaptureProtection().ids
        let found = Set(content.windows.filter {
            $0.owningApplication?.processID == me && protected.contains($0.windowID)
        }.map(\.windowID))
        var hiddenWindowIDs = found
        for window in content.windows {
            guard let owner = window.owningApplication, !excludedPIDs.contains(owner.processID) else { continue }
            let target = WindowPolicyTarget(
                bundleID: owner.bundleIdentifier.isEmpty ? nil : owner.bundleIdentifier,
                app: owner.applicationName.isEmpty ? nil : owner.applicationName,
                windowTitle: window.title,
                windowID: UInt64(window.windowID)
            )
            if policy.evaluate(target: target, actorScope: "owner_ai").see == .hide {
                hiddenWindowIDs.insert(window.windowID)
            }
        }
        // An exception is shown when its app is left out, and not shown otherwise (SCStream.h).
        let (out, except): (Set<pid_t>, [UInt32]) = switch own {
        case .excludeApp(let except): (excludedPIDs.union([me]), except.filter { !protected.contains($0) })
        case .excludeWindows(let ids): (excludedPIDs.subtracting([me]), Array(Set(ids).union(hiddenWindowIDs)).sorted())
        }
        let filter = SCContentFilter(display: d, excludingApplications: content.applications.filter { out.contains($0.processID) },
                                     exceptingWindows: content.windows.filter { except.contains($0.windowID) })
        let covered = out.contains(me) ? protected : found
        return ShareFilter(filter: filter, key: "all but \(out.sorted()), \(own), hideW:\(hiddenWindowIDs.sorted()), private:\(covered.sorted())",
                           protectedOwnWindows: covered) {
            out.contains($0.pid) || hiddenWindowIDs.contains($0.id)
        }
    }

    /// What the whole display is captured without now. Nil: only one app is captured.
    var leftOut: ShareFilterState?
    var drawObserver: NSObjectProtocol?
    var policyObserver: NSObjectProtocol?

    /// Keeps the filter of a running full-display capture right: when a protected app opens, when `window-policy.json`
    /// changes (Settings / HTTP / MCP / CLI), and when the Screen-Layer panels change.
    private func follow(_ d: SCDisplay, _ now: ShareFilterState) {
        now.follow = { [weak self, weak now] in
            guard let now else { return }
            _ = await now.inTurn {
                guard let self, let s = self.queue.sync(execute: { self.stream }), let content = try? await ScreenCapturer.screenContent() else { return nil }
                let built = Self.displayFilter(d, content: content, includeOwn: self.options.includeOwnWindows, me: getpid())
                guard built.key != now.current().key, (try? await s.updateContentFilter(built.filter)) != nil else { return nil }
                self.queue.async { self.snapshotFilter = built.filter }  // quiet-stream snapshots see the same windows
                await now.set(built)
                self.queue.async { self.takeSnapshot { _ in true } }
                return nil
            }
        }
        if let o = drawObserver { NotificationCenter.default.removeObserver(o) }
        drawObserver = NotificationCenter.default.addObserver(forName: ScreenLayerHostController.windowsChanged, object: nil,
                                                              queue: .main) { _ in Task { await now.follow() } }
        if let p = policyObserver { NotificationCenter.default.removeObserver(p) }
        policyObserver = NotificationCenter.default.addObserver(forName: WindowPolicyStore.didChangeNotification, object: nil,
                                                                queue: .main) { _ in Task { await now.follow() } }
    }

    public func stop() {
        omniCapture?.close()
        if let o = drawObserver { NotificationCenter.default.removeObserver(o); drawObserver = nil }
        if let p = policyObserver { NotificationCenter.default.removeObserver(p); policyObserver = nil }
        stopLock.lock()
        _stopped = true
        stopLock.unlock()
        queue.async { [self] in
            if let s = stream { Self.end(s) }
            letGo()
        }
    }

    /// The target process instance this capture is bound to (nil without a target app).
    var bound: ProcessIdentity?

    /// Password fields to black out of every frame (SecureFieldMask): the
    /// shared app's in Private mode, the whole screen's otherwise. A held
    /// verdict sends nothing. `shown`: when the screen showed that frame. `changed`: where it changed since the one before, in
    /// global points, or nil. Replaceable in tests.
    var secureFields: (SecureFieldMask.Scope, _ shown: Double, _ changed: [CGRect]?) -> SecureFieldMask.Found = { SecureFieldMask.shared.look($0, since: $1, changed: $2) }
    /// The last reason frames were held, so the log says it once per change.
    var lastHold: SecureFieldMask.Hold?
    /// When the current hold began (session clock), and whether it was
    /// reported: after `holdReportAfter` s of holding, `onHold` tells the
    /// session (reason, since), and again with nil once frames flow.
    var holdSince: Double?
    var holdReported: SecureFieldMask.Hold?
    var holdReportAfter = 2.0
    public var onHold: ((SecureFieldMask.Hold?, Double) -> Void)?
    /// The mask's own log lines go to this capturer's log.
    func wireMaskLog() {
        SecureFieldMask.shared.onLog = { [weak self] in self?.onLog?($0) }
    }
    public static let needsAccessibility = "xdive needs Accessibility access to hide password fields, so no screen is sent until it is allowed in System Settings > Privacy & Security > Accessibility."

    /// The fields to mask, or nil when this frame is held.
    private func maskFields(_ scope: SecureFieldMask.Scope, _ captured: Double?, _ changed: [CGRect]?) -> [CGRect]? {
        fields(of: secureFields(scope, shown(captured), changed).verdict)
    }

    /// When the screen showed what was captured then (session clock), in seconds on the computer's own clock.
    private func shown(_ captured: Double?) -> Double { ProcessInfo.processInfo.systemUptime - max(0, captured.map { clock.now() - $0 } ?? 0) }

    /// What an answer about passwords means for the picture it was asked about.
    func fields(of verdict: SecureFieldMask.Verdict) -> [CGRect]? {
        switch verdict {
        case .mask(let fields):
            if lastHold != nil { onLog?("frames resumed: password fields can be hidden again") }
            lastHold = nil
            if holdReported != nil { onHold?(nil, holdSince ?? 0) }
            holdSince = nil
            holdReported = nil
            return fields
        case .hold(let why):
            let now = clock.now()
            let since = holdSince ?? now
            holdSince = since
            if now - since >= holdReportAfter, holdReported != why {
                holdReported = why
                onHold?(why, since)
            }
            if lastHold != why {
                lastHold = why
                onLog?(why.rawValue)
                if why == .noAccess { onError?(Self.needsAccessibility) }
            }
            return nil
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            guard stream === self.stream || stream === coming else { return }  // one that was replaced
            onError?("capture stopped: \(error.localizedDescription)")
            // The person's own Stop in the menu bar holds until they connect again. After anything else, like a display that slept,
            // it begins again for whoever looks.
            if (error as NSError).domain == SCStreamErrorDomain, (error as NSError).code == SCStreamError.userStopped.rawValue { return stop() }
            guard live != nil else { return }
            letGo()
            beginAgain()
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream || stream === coming else { return }  // not from one that was replaced
        lastCallback = clock.now()
        guard sb.isValid else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let displayTime = (info?[.displayTime] as? NSNumber)?.uint64Value
        // When these pixels were on screen (an idle frame: nothing changed
        // since), so the brain can place the frame after an input it saw
        // posted even when the frame beats that input's acknowledgement.
        let captured = displayTime.flatMap { clock.at(hostTicks: $0) }
        let status = (info?[.status] as? Int).flatMap { SCFrameStatus(rawValue: $0) }
        if let live, status == .idle {
            refreshRegionIfDue()
            // Nothing on the screen changed since the last picture, unless it is a picture of another area by now.
            if !regionPending, movingTo == nil { live.isStill(at: Self.nanoseconds(displayTime ?? mach_absolute_time())) }
            return
        }
        guard let pb = sb.imageBuffer else { return }
        // Where macOS says it changed, in pixels.
        let changed = live == nil ? nil : LiveArea.changed(info)
        process(pb, status: status, displayTime: displayTime, captured: captured, changed: changed,
                presentationNs: SafePictures.nanoseconds(sb.presentationTimeStamp))
    }

    /// The computer's own clock, on which the service and sound count too.
    static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        let whole = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        return UInt64(timebase.denom).dividingFullWidth(whole).quotient
    }
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    // MARK: Quiet streams (public #1307)

    /// When the stream last called back (session clock).
    var lastCallback: Double = -1
    var snapshotPending = false
    var watchdog: DispatchSourceTimer?
    /// The stream's current content filter, for `snapshot`.
    var snapshotFilter: SCContentFilter?
    /// One fresh picture with the stream's own filter and `cfg`, or nil.
    /// Replaceable in tests.
    var snapshot: ((SCStreamConfiguration, @escaping (CVPixelBuffer?) -> Void) -> Void)?

    private func snapshotPicture(_ done: @escaping (CVPixelBuffer?, UInt64?) -> Void) {
        if let snapshot {
            snapshot(configuration()) { done($0, nil) }
            return
        }
        guard let snapshotFilter else { return done(nil, nil) }
        SCScreenshotManager.captureSampleBuffer(contentFilter: snapshotFilter, configuration: configuration()) { sample, _ in
            let pts = sample?.presentationTimeStamp
            let time = pts.map { CMTimeConvertScale($0, timescale: 1_000_000_000, method: .default) }
            let ns = time.flatMap { $0.isNumeric && $0.value > 0 ? UInt64($0.value) : nil }
            done(sample?.imageBuffer, ns)
        }
    }

    /// ScreenCaptureKit can stop calling back on a quiet display (a still
    /// window on a 1x external display sent no idle frames for 8.9 s), and
    /// the heartbeat only runs inside a callback. When neither a callback nor
    /// a frame came for a whole heartbeat, ask once for a fresh screenshot
    /// with the same filter and configuration and handle it like a stream
    /// frame: same geometry check, Private-mode binding and password mask.
    /// New pixels, never an old frame with a new time. Runs on the capture queue.
    func quietTick() {
        guard clock.now() - lastCallback >= options.heartbeat, clock.now() - lastSent >= options.heartbeat else { return }
        // A stream callback since speaks for the screen itself.
        takeSnapshot { [weak self] asked in self.map { $0.lastCallback < asked } ?? false }
    }

    /// One picture by itself. `counts`: whether it is still wanted once it is there, asked for then.
    private func takeSnapshot(_ counts: @escaping (Double) -> Bool) {
        guard !stopped, !snapshotPending, !regionPending else { return }
        let askedNs = DispatchTime.now().uptimeNanoseconds
        let asked = clock.now()
        snapshotPending = true
        let generation = filterGeneration
        snapshotPicture { [weak self] pb, acquisitionNs in
            guard let self else { return }
            self.queue.async {
                self.snapshotPending = false
                // A filter change since (display move) makes the picture stale.
                guard let pb, !self.stopped, counts(asked), self.filterGeneration == generation else { return }
                // The pixels were taken after `asked`: that is the earliest they can date from.
                self.process(pb, status: nil, displayTime: nil, captured: asked, snapshotNs: acquisitionNs, filterSelectedAt: askedNs)
            }
        }
    }

    func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let often = live == nil ? max(0.1, options.heartbeat / 2) : 0.25
        t.schedule(deadline: .now() + (live == nil ? options.heartbeat : often), repeating: often, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            live?.tick()
            tellShown()
            settle()
            refreshRegionIfDue()  // no picture comes from a desktop that isn't in view any more
            quietTick()
            if stream != nil, omniCapture?.wantsPicture(at: DispatchTime.now().uptimeNanoseconds) == true {
                takeSnapshot { _ in true }
            }
        }
        t.resume()
        watchdog = t
    }

    private func screensCaptureAllows(_ captured: UInt64) -> Bool {
        let protected = OwnWindows.screensCaptureProtection()
        guard captured >= protected.since else { return false }
        if protected.ids.isEmpty { return true }
        if let leftOut { return leftOut.protectsOwnWindows(protected.ids, at: captured) }
        // A Private capture is constrained to its bound app; fail closed for xDive itself.
        return options.guardsFrames && bound.map { $0.pid != getpid() } == true
    }

    /// One picture from the stream or a quiet-stream snapshot. `status` nil:
    /// a complete frame. `changed` nil: nobody knows where it changed.
    func process(_ pb: CVPixelBuffer, status: SCFrameStatus?, displayTime: UInt64?, captured: Double?, changed: [LiveArea]? = nil,
                 snapshotNs: UInt64? = nil, filterSelectedAt: UInt64? = nil, presentationNs: UInt64? = nil) {
        refreshRegionIfDue()
        // This frame's own geometry: masking and mapping never use another config's.
        guard let area = geometry(of: pb, displayTime: displayTime) else {
            live?.lose()
            return
        }
        let streamNs = displayTime.map(Self.nanoseconds)
        let shownAt = filterSelectedAt ?? streamNs ?? presentationNs ?? UInt64(shown(captured) * 1e9)
        // An app that keeps passwords may be in it.
        guard screensCaptureAllows(shownAt), leftOut?.isFromBefore(shownAt) != true else {
            live?.lose()
            return
        }
        let visibility = options.mode == .screen && !options.guardsFrames && !options.isOnlyThatDisplay
            && !stopped && !regionPending && movingTo == nil && (status == .complete || status == nil)
            ? (streamNs ?? snapshotNs).flatMap { omniCapture?.visibility(acquisitionNs: $0, filterSelectedAt: shownAt) } : nil
        if let live {
            guard status == nil || status == .complete else { return }
            framesSeen += 1
            live.take(.init(pixels: pb, area: area, shownAt: shownAt, changed: changed, omniVisibility: visibility))
            return
        }
        // Only complete frames carry new pixels; idle/blank/suspended do not.
        if let status, status != .complete {
            if status != .idle { return }
            heartbeatIfDue(pb, area: area, captured: captured, shownAt: shownAt)
            return
        }
        framesSeen += 1
        if let visibility, let fields = maskFields(.screen(front: Apps.frontmost?.processIdentifier), captured, nil),
           screensCaptureAllows(visibility.filterSelectedAt) {
            omniCapture?.screen(pb, display: area, visibility: visibility, secureFields: fields)
        }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let grid = CVPixelBufferGetBaseAddress(pb).map {
            FrameGate.grid(bytes: $0, width: w, height: h, bytesPerRow: CVPixelBufferGetBytesPerRow(pb))
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        guard let grid else { return }
        let changed = gate.feed(grid, width: w, height: h)
        if changed != nil || clock.now() - lastSent >= options.heartbeat {
            // An empty rect marks a heartbeat: same picture, nothing to re-check.
            emit(pb, width: w, height: h, changed: changed ?? [], area: area, captured: captured, screensCaptureTime: shownAt)
        }
    }

    func heartbeatIfDue(_ pb: CVPixelBuffer, area: DisplayGeometry, captured: Double? = nil, shownAt: UInt64) {
        guard clock.now() - lastSent >= options.heartbeat else { return }
        emit(pb, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), changed: [], area: area, captured: captured, screensCaptureTime: shownAt)
    }

    func emit(_ pb: CVPixelBuffer, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, captured: Double? = nil,
              screensCaptureTime: UInt64? = nil) {
        guard !stopped else { return }
        let on = Mapping(shotW: width, shotH: height, display: area)
        let places = changed.map { $0.count < 4 ? [] : [on.place(of: CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]))] }
        let jpeg: Data?
        var windows: Int?
        if options.guardsFrames {
            // Private mode: only while the bound process instance is
            // alive, and only the pixels inside its own window rectangles,
            // whatever the capture filter returned. No window here: send nothing.
            guard let id = bound, boundAlive(id) else { return }
            let its = whatToHide(of: id.pid, shown(captured), places)
            guard let fields = self.fields(of: its.found.verdict) else { return }
            let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
            guard let out = Self.maskedJPEG(image, windows: its.windows ?? [],
                                            width: width, height: height, area: area, quality: options.jpegQuality, context: ci)
            else { return }
            windows = out.windows
            jpeg = out.jpeg
            // The process may have exited while encoding: drop the frame.
            guard boundAlive(id) else { return }
        } else {
            guard let fields = maskFields(.screen(front: Apps.frontmost?.processIdentifier), captured, places) else { return }
            let image = Self.redacted(CIImage(cvPixelBuffer: pb), fields: fields, width: width, height: height, area: area)
            jpeg = Self.jpeg(image, quality: options.jpegQuality, context: ci)
        }
        guard let jpeg, !stopped else { return }
        let captureTime = screensCaptureTime ?? UInt64(shown(captured) * 1e9)
        OwnWindows.publishScreenCapture(at: captureTime, allowed: { screensCaptureAllows(captureTime) }) {
            send(jpeg, width: width, height: height, changed: changed, area: area, windows: windows,
                 captured: captured, screensCaptureTime: captureTime)
        }
    }

    /// True while the bound process still runs under its pid. Once it exits
    /// (or the pid now belongs to another process) capture stops for good:
    /// a relaunch needs an explicit new session.
    func boundAlive(_ id: ProcessIdentity) -> Bool {
        if ProcessIdentity.stillBound(id, current: ProcessIdentity.of(id.pid)) { return true }
        appExited()
        return false
    }

    private func appExited() {
        stop()
        onError?("capture stopped: the target app exited")
    }

    /// The windows a picture of one process shows, Quartz global points: those in view, else the one on another desktop.
    static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] {
        let seen = windowsInView(pid: pid)
        return seen.isEmpty ? windowElsewhere(pid: pid).map { [$0.bounds] } ?? [] : seen.map(\.bounds)
    }

    /// The windows of one process that are in view.
    static func windowsInView(pid: pid_t) -> [CaptureSource.Window] {
        let all = listed([.optionOnScreenOnly, .excludeDesktopElements])
        guard CaptureSource.capturable(pid: pid, windows: all) else { return [] }
        // A menu bar that hides itself is only among those that aren't on the screen.
        let bars = menuBars(among: all)
        return CaptureSource.inView(pid: pid, windows: all, menuBars: bars.isEmpty ? menuBars(among: listed([.optionAll, .excludeDesktopElements])) : bars)
            .filter { $0.w >= 16 && $0.h >= 16 }  // some apps keep a window of a point or two that nobody sees
    }

    /// Its window to show when none is in view, or nil. `now`: the one that is shown already stays while accessibility names none.
    static func windowElsewhere(pid: pid_t, now: CGWindowID? = nil) -> CaptureSource.Window? {
        let all = listed([.optionAll, .excludeDesktopElements])
        guard all.contains(where: { $0.pid == pid && $0.layer == 0 }), NSRunningApplication(processIdentifier: pid)?.isHidden != true else { return nil }
        let its = named(pid: pid)
        return CaptureSource.elsewhere(pid: pid, windows: all, menuBars: menuBars(among: all), named: its.map { $0.id } + [now].compactMap(\.self),
                                       putAway: its.filter { $0.node.attr(kAXMinimizedAttribute) as? Bool == true }.map { $0.id })
    }

    private static func menuBars(among windows: [CaptureSource.Window]) -> [CaptureSource.Window] {
        windows.filter { $0.layer == Int(CGWindowLevelForKey(.mainMenuWindow)) }
    }

    /// Front to back.
    private static func listed(_ which: CGWindowListOption) -> [CaptureSource.Window] {
        (CGWindowListCopyWindowInfo(which, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w in
            guard let id = w[kCGWindowNumber as String] as? CGWindowID, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = w[kCGWindowLayer as String] as? Int, let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return CaptureSource.Window(id: id, pid: pid, onScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? false, layer: layer,
                                        x: Double(b["X"] ?? 0), y: Double(b["Y"] ?? 0), w: Double(b["Width"] ?? 0), h: Double(b["Height"] ?? 0))
        }
    }

    /// The windows an app names to accessibility, each with its number: the main one and the one with the focus first. It names
    /// these also when they are on another desktop, and leaves them out of its list then.
    private static func named(pid: pid_t) -> [(id: CGWindowID, node: AXNode)] {
        let app = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(app.element, SecureFieldMask.messagingTimeout)
        let first = [kAXMainWindowAttribute, kAXFocusedWindowAttribute].compactMap { app.node($0) }
        var seen: Set<CGWindowID> = []
        return (first + app.windows).compactMap { node in
            var id: CGWindowID = 0
            if Executor.windowNumber?(node.element, &id) != .success { id = Executor.identify(node)?.window.wid ?? 0 }
            return id != 0 && seen.insert(id).inserted ? (id: id, node: node) : nil
        }
    }

    /// What finds the password fields of one window on another desktop. An app may leave such a window out of its list, and would
    /// seem to have no field then. So this window itself is looked through, and until all of it was, no picture of it goes out.
    static func mask(of window: CaptureSource.Window, element: @escaping (CaptureSource.Window) -> AXUIElement? = { its in
        ScreenCapturer.named(pid: its.pid).first { $0.id == its.id }?.node.element
    }) -> (mask: SecureFieldMask, isWhole: () -> Bool) {
        let mask = SecureFieldMask(), isWhole = OSAllocatedUnfairLock(initialState: 0)  // looks in a row that left nothing out
        var nothingSince: [Int: Double] = [:]
        func scan(_ pid: pid_t, isAll: Bool) -> SecureFieldMask.Scan {
            guard let its = element(window) else {
                isWhole.withLock { $0 = -1 }
                return .init(fields: [], isPart: true, isCut: true)
            }
            let isMain = Thread.isMainThread, patience = isMain || isAll ? SecureFieldMask.messagingTimeout : 1
            var ax = SecureFieldMask.liveAX, showsPage = true
            let parts = ax.parts, now = ax.now
            ax.setTimeout = { AXUIElementSetMessagingTimeout($0, patience) }
            ax.parts = { el, name in
                if name == kAXWindowsAttribute { return (.success, [its]) }
                let answer = parts(el, name)
                // A window that doesn't say what is in it, and anything that failed to say it, hasn't been looked through.
                if answer.0 != .success, CFEqual(el, its) || answer.0 == .failure { return (.cannotComplete, []) }
                guard answer.0 == .noValue else {
                    nothingSince[SecureFieldMask.identity(el)] = nil
                    return answer
                }
                // A page that wakes up says at first that it has nothing. What still says so later is empty.
                let id = SecureFieldMask.identity(el), t = now(), since = nothingSince[id] ?? t
                nothingSince[id] = since
                return t - since < SecureFieldMask.longestUnknown ? answer : (.success, [])
            }
            var found = SecureFieldMask.scan(AXUIElementCreateApplication(pid), ax, isAll: isAll, isMain: isMain,
                                             field: { SecureFieldMask.field($0, of: pid, patience) },
                                             askForPages: {
                                                 showsPage = false
                                                 DispatchQueue.global(qos: .userInteractive).async { SecureFieldMask.askForPages(pid: pid) }
                                             })
            // Nor of a browser that hasn't said yet what is on its page.
            let hidesPage = !showsPage && SecureFieldMask.saysPagesOnlyWhenAsked(NSRunningApplication(processIdentifier: pid)?.bundleURL)
            found.isCut = found.isCut || found.isPart || found.capped || hidesPage
            isWhole.withLock { [isCut = found.isCut] in $0 = isCut ? -1 : $0 + 1 }
            return found
        }
        mask.scan = { scan($0, isAll: false) }
        mask.scanAll = { scan($0, isAll: true) }
        mask.windows = { SecureFieldMask.window(window.id).map { [$0] } ?? [] }
        return (mask, { isWhole.withLock { $0 > 0 } })  // after one that failed two are needed: what the first found is only known by the second
    }

    /// The pure part of emit() for target-app capture: black out everything
    /// outside the app's window rectangles (Quartz points) in a frame showing
    /// `area`, then encode. Nil when no window is in the frame (send nothing).
    static func maskedJPEG(_ img: CIImage, windows: [(x: Double, y: Double, w: Double, h: Double)], width: Int, height: Int,
                           area: DisplayGeometry, quality: Double, context: CIContext) -> (jpeg: Data, windows: Int)? {
        let rects = CaptureSource.maskRects(windows: windows, mapping: Mapping(shotW: width, shotH: height, display: area))
        guard !rects.isEmpty, let data = jpeg(masked(img, rects: rects, height: height), quality: quality, context: context) else {
            return nil
        }
        return (data, rects.count)
    }

    /// Black out `fields` (Quartz global points) in a frame showing `area`,
    /// rounded outward with a 2 px margin; fields off this frame are ignored.
    static func redacted(_ img: CIImage, fields: [CGRect], width: Int, height: Int, area: DisplayGeometry) -> CIImage {
        guard !fields.isEmpty, area.widthPt > 0, area.heightPt > 0 else { return img }
        let sx = Double(width) / area.widthPt, sy = Double(height) / area.heightPt
        var out = img
        for f in fields where [f.origin.x, f.origin.y, f.size.width, f.size.height].allSatisfy(\.isFinite) && f.size.width > 0 && f.size.height > 0 {
            let top = (Double(f.minY) - area.y) * sy
            let px = CGRect(x: (Double(f.minX) - area.x) * sx, y: Double(height) - top - Double(f.height) * sy,
                            width: Double(f.width) * sx, height: Double(f.height) * sy)  // CI is bottom-left
            let r = px.insetBy(dx: -2, dy: -2).integral.intersection(img.extent)
            if !r.isNull && !r.isEmpty { out = CIImage(color: .black).cropped(to: r).composited(over: out) }
        }
        return out
    }

    /// Black frame with only `rects` (frame pixels, top-left origin) copied in.
    static func masked(_ img: CIImage, rects: [[Int]], height: Int) -> CIImage {
        var out = CIImage(color: .black).cropped(to: img.extent)
        for r in rects {
            let ci = CGRect(x: r[0], y: height - r[1] - r[3], width: r[2], height: r[3])  // CI is bottom-left
            out = img.cropped(to: ci).composited(over: out)
        }
        return out
    }

    func send(_ jpeg: Data, width: Int, height: Int, changed: [Int]?, area: DisplayGeometry, windows: Int?, captured: Double? = nil,
              screensCaptureTime: UInt64? = nil) {
        seq &+= 1
        let ts = clock.now()
        lastSent = ts
        framesSent += 1
        onFrame(CapturedFrame(jpeg: jpeg, seq: seq, ts: ts, width: width, height: height, display: area, changedRect: changed,
                              cropped: area != fullDisplay, windows: windows, captured: captured, app: bound, screensCaptureTime: screensCaptureTime))
    }

    static func jpeg(_ pb: CVPixelBuffer, quality: Double, context: CIContext) -> Data? {
        jpeg(CIImage(cvPixelBuffer: pb), quality: quality, context: context)
    }

    static func jpeg(_ img: CIImage, quality: Double, context: CIContext) -> Data? {
        guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
        return jpeg(cg, quality: quality)
    }

    static func jpeg(_ cg: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

extension CaptureSource.Window {
    var bounds: (x: Double, y: Double, w: Double, h: Double) { (x, y, w, h) }
}
