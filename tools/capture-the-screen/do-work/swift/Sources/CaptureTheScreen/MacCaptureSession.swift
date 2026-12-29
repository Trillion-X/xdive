import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Capture operating mode for `MacCaptureSession`.
public enum MacCaptureMode: String, Codable, Equatable, Sendable {
    case audioOnly
    case screenOnly
    case screenAndAudio

    public var capturesAudio: Bool {
        self == .audioOnly || self == .screenAndAudio
    }

    public var capturesScreen: Bool {
        self == .screenOnly || self == .screenAndAudio
    }
}

/// Target surface for `MacCaptureSession`.
public enum MacCaptureTarget: Equatable, Sendable {
    case mainDisplay
    case display(CGDirectDisplayID)
    case window(CGWindowID)
}

/// Structured errors surfaced by `MacCaptureSession` and `MacCaptureInventory`.
public enum MacCaptureError: Error, Equatable, Sendable, LocalizedError {
    case consentRequired
    case permissionDenied
    case noDisplay
    case windowNotFound(CGWindowID)
    case alreadyRunning
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .consentRequired:
            return "Explicit user consent is required before starting screen or system-audio capture."
        case .permissionDenied:
            return "Screen & System Audio Recording permission is not granted. Enable it in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .noDisplay:
            return "No active display is available for capture."
        case .windowNotFound(let windowID):
            return "Window \(windowID) is no longer available for capture."
        case .alreadyRunning:
            return "Capture session is already running."
        case .streamFailed(let detail):
            return "Capture stream failed: \(detail)"
        }
    }
}

/// Configuration for `MacCaptureSession`. All app-specific policy is injected here as data.
public struct MacCaptureConfig: Equatable, Sendable {
    public var mode: MacCaptureMode
    public var target: MacCaptureTarget
    public var excludedBundleIDs: [String]
    public var excludedAppNames: [String]
    public var excludedWindowTitleSubstrings: [String]
    /// Prevents capturing audio emitted by the host process itself (prevents TTS feedback loops).
    public var excludesCurrentProcessAudio: Bool
    public var videoFPS: Int
    public var videoSize: (width: Int, height: Int)?
    public var showsCursor: Bool
    public var audioFormat: SystemAudioFormat
    /// When `false`, only preflights permission without popping a system dialog.
    public var requestPermissionIfNeeded: Bool

    public init(
        mode: MacCaptureMode = .audioOnly,
        target: MacCaptureTarget = .mainDisplay,
        excludedBundleIDs: [String] = [],
        excludedAppNames: [String] = [],
        excludedWindowTitleSubstrings: [String] = [],
        excludesCurrentProcessAudio: Bool = true,
        videoFPS: Int = 30,
        videoSize: (width: Int, height: Int)? = nil,
        showsCursor: Bool = true,
        audioFormat: SystemAudioFormat = .sttMono16k,
        requestPermissionIfNeeded: Bool = false
    ) {
        self.mode = mode
        self.target = target
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedAppNames = excludedAppNames
        self.excludedWindowTitleSubstrings = excludedWindowTitleSubstrings
        self.excludesCurrentProcessAudio = excludesCurrentProcessAudio
        self.videoFPS = max(1, videoFPS)
        self.videoSize = videoSize
        self.showsCursor = showsCursor
        self.audioFormat = audioFormat
        self.requestPermissionIfNeeded = requestPermissionIfNeeded
    }

    public static func == (lhs: MacCaptureConfig, rhs: MacCaptureConfig) -> Bool {
        lhs.mode == rhs.mode
            && lhs.target == rhs.target
            && lhs.excludedBundleIDs == rhs.excludedBundleIDs
            && lhs.excludedAppNames == rhs.excludedAppNames
            && lhs.excludedWindowTitleSubstrings == rhs.excludedWindowTitleSubstrings
            && lhs.excludesCurrentProcessAudio == rhs.excludesCurrentProcessAudio
            && lhs.videoFPS == rhs.videoFPS
            && lhs.videoSize?.width == rhs.videoSize?.width
            && lhs.videoSize?.height == rhs.videoSize?.height
            && lhs.showsCursor == rhs.showsCursor
            && lhs.audioFormat == rhs.audioFormat
            && lhs.requestPermissionIfNeeded == rhs.requestPermissionIfNeeded
    }

    /// Builds the `SCStreamConfiguration` for this config (pure and unit-testable without TCC access).
    public func makeStreamConfiguration(
        audioEnabledOverride: Bool? = nil,
        contentPointSize: CGSize? = nil,
        pointPixelScale: Double = 1.0
    ) -> SCStreamConfiguration {
        let capturesAudio = audioEnabledOverride ?? mode.capturesAudio
        let configuration = SCStreamConfiguration()

        if mode == .audioOnly {
            // Minimal 2x2 @ 0.5 fps video placeholder gives negligible GPU/CPU overhead while
            // staying compatible with macOS 13/14/15+ ScreenCaptureKit audio capture.
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 2)
            configuration.queueDepth = 3
            configuration.showsCursor = false
        } else {
            let safeScale = max(1.0, pointPixelScale)
            if let explicit = videoSize {
                configuration.width = max(2, explicit.width & ~1)
                configuration.height = max(2, explicit.height & ~1)
            } else if let points = contentPointSize, points.width > 0, points.height > 0 {
                configuration.width = max(2, Int((Double(points.width) * safeScale).rounded()) & ~1)
                configuration.height = max(2, Int((Double(points.height) * safeScale).rounded()) & ~1)
            }
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, videoFPS)))
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.showsCursor = showsCursor
            configuration.queueDepth = 6
        }

        configuration.capturesAudio = capturesAudio
        configuration.excludesCurrentProcessAudio = excludesCurrentProcessAudio
        if capturesAudio {
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
        }
        return configuration
    }
}

/// Pure representation of a display filter exclusion plan for `SCContentFilter(display:excludingApplications:exceptingWindows:)`.
///
/// Per `SCStream.h`, `excludingApplications:` excludes all windows (including future newly opened
/// windows) and audio of those apps, while `exceptingWindows:` hides any window NOT owned by an
/// excluded app (and would re-show a window if its owner WERE in `excludingApplications:`).
internal struct DisplayFilterPlan: Equatable, Sendable {
    struct AppDescriptor: Equatable, Sendable {
        let pid: pid_t
        let bundleID: String
        let appName: String
    }

    struct WindowDescriptor: Equatable, Sendable {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let ownerBundleID: String
        let ownerAppName: String
        let title: String
    }

    let excludedAppPIDs: [pid_t]
    let exceptedWindowIDs: [CGWindowID]
}

/// Internal abstraction over `SCStream` enabling deterministic concurrency and lifecycle tests
/// without invoking macOS Screen Recording TCC dialogs.
@available(macOS 13.0, *)
internal protocol CaptureStreamDriver: AnyObject {
    func addStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType, sampleHandlerQueue: DispatchQueue?) throws
    func removeStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType) throws
    func startCapture() async throws
    func stopCapture() async throws
    func updateConfiguration(_ streamConfig: SCStreamConfiguration) async throws
}

@available(macOS 13.0, *)
extension SCStream: CaptureStreamDriver {}

/// Canonical macOS ScreenCaptureKit session supporting `.audioOnly`, `.screenOnly`, and `.screenAndAudio`.
@available(macOS 13.0, *)
public final class MacCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public typealias PermissionChecker = @Sendable (_ requestIfNeeded: Bool) -> Bool

    internal typealias StreamFactory = @Sendable (
        _ config: MacCaptureConfig,
        _ audioEnabled: Bool,
        _ delegate: SCStreamDelegate
    ) async throws -> (stream: any CaptureStreamDriver, contentPointSize: CGSize?, pointPixelScale: Double)

    /// Explicit single-source-of-truth lifecycle phase for each run in `runsByID`.
    private enum RunPhase {
        case starting
        case running
        case stopping(Task<Error?, Never>)
        case stopFailed
        case stopped
    }

    /// Canonical record for one capture generation. Lives in `runsByID` from reservation in `start()`
    /// until transitioning atomically to `.stopped`.
    private final class RunRecord: @unchecked Sendable {
        let id: UInt64
        let tapSessionID = UUID()
        /// Dedicated per-generation converter strictly owned by `audioOutputQueue`.
        let audioConverter: SystemAudioConverter
        /// Per-generation bound callbacks (updated while active, frozen once detached).
        var audioCallback: (@Sendable (SystemAudioChunk) -> Void)?
        var videoCallback: (@Sendable (CMSampleBuffer) -> Void)?
        var stopCallback: (@Sendable (String) -> Void)?
        var stream: (any CaptureStreamDriver)?
        var phase: RunPhase = .starting
        /// True once `stream.startCapture()` actually returned without throwing.
        var everStarted: Bool = false
        /// True once `didStopWithError` or a successful `stopCapture()` confirmed stream termination.
        var streamTerminated: Bool = false
        /// True strictly when the OS `SCStreamDelegate` confirmed stream termination.
        var delegateTerminated: Bool = false
        /// Upgraded atomically when public `stop()` initiates or joins `.stopping`; checked after `stopCapture()`.
        var deliverTrailingAudioOnStop: Bool = false
        /// Upgraded atomically when public `stop()` stops the current latest active run.
        var restoreActiveOnStopFailure: Bool = false
        /// True while a public `stop()` (or delegate stop) owns firing `stopCallback` for the current stop attempt.
        var stopNotifierClaimed: Bool = false
        var audioEnabled: Bool
        var audioDraining: Bool = false
        var audioOutputAttached: Bool = false
        var audioTapRegistered: Bool = false
        var activeAudioTransitionID: UUID?
        var contentPointSize: CGSize?
        var pointPixelScale: Double = 1.0

        init(
            id: UInt64,
            audioEnabled: Bool,
            audioFormat: SystemAudioFormat,
            audioCallback: (@Sendable (SystemAudioChunk) -> Void)?,
            videoCallback: (@Sendable (CMSampleBuffer) -> Void)?,
            stopCallback: (@Sendable (String) -> Void)?
        ) {
            self.id = id
            self.audioEnabled = audioEnabled
            self.audioConverter = SystemAudioConverter(outputFormat: audioFormat)
            self.audioCallback = audioCallback
            self.videoCallback = videoCallback
            self.stopCallback = stopCallback
        }
    }

    public let config: MacCaptureConfig

    private let consentCheck: @Sendable () -> Bool
    private let permissionCheck: PermissionChecker
    private let tapTracker: AudioTapTracker
    private let tapListReader: AudioTapTracker.TapListReader
    private let tapOwnerPIDReader: AudioTapTracker.TapOwnerPIDReader
    private let streamFactory: StreamFactory
    private let audioApplications: AudioApplications?

    private let stateQueue = DispatchQueue(label: "capture-the-screen.session.state")
    private let audioOutputQueue = DispatchQueue(label: "capture-the-screen.session.audio", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "capture-the-screen.session.video", qos: .userInitiated)

    // Single canonical table of all non-`.stopped` runs + optional active run pointer (confined to `stateQueue`).
    private var nextGeneration: UInt64 = 1
    private var latestGeneration: UInt64 = 0
    private var runsByID: [UInt64: RunRecord] = [:]
    /// Runs currently awaiting `stream.startCapture()` (or post-start settlement) so `handleStreamDidStop`
    /// still records `delegateTerminated = true` even if a premature `stop()` temporarily removed them from `runsByID`.
    private var inFlightStartRunsByID: [UInt64: RunRecord] = [:]
    private var activeRunID: UInt64?

    private var _onAudioChunk: (@Sendable (SystemAudioChunk) -> Void)?
    private var _onVideoSampleBuffer: (@Sendable (CMSampleBuffer) -> Void)?
    private var _onStopped: (@Sendable (String) -> Void)?

    public var onAudioChunk: (@Sendable (SystemAudioChunk) -> Void)? {
        get { stateQueue.sync { _onAudioChunk } }
        set {
            stateQueue.sync {
                _onAudioChunk = newValue
                activeRunLocked?.audioCallback = newValue
            }
        }
    }

    public var onVideoSampleBuffer: (@Sendable (CMSampleBuffer) -> Void)? {
        get { stateQueue.sync { _onVideoSampleBuffer } }
        set {
            stateQueue.sync {
                _onVideoSampleBuffer = newValue
                activeRunLocked?.videoCallback = newValue
            }
        }
    }

    public var onStopped: (@Sendable (String) -> Void)? {
        get { stateQueue.sync { _onStopped } }
        set {
            stateQueue.sync {
                _onStopped = newValue
                activeRunLocked?.stopCallback = newValue
            }
        }
    }

    public var isRunning: Bool {
        stateQueue.sync { !runsByID.isEmpty }
    }

    /// A stop can finish before ScreenCaptureKit returns from startCapture.
    /// Keep shutdown ownership until that start and any compensating stop have settled.
    public var isSettled: Bool {
        stateQueue.sync { runsByID.isEmpty && inFlightStartRunsByID.isEmpty }
    }

    public var isAudioEnabled: Bool {
        stateQueue.sync { activeRunLocked?.audioEnabled ?? config.mode.capturesAudio }
    }

    /// Only processes approved in the snapshot used to build the filter may enter the stream.
    public typealias AudioApplications = @Sendable (SCShareableContent) -> Set<pid_t>

    public init(
        config: MacCaptureConfig,
        audioApplications: AudioApplications? = nil,
        consentCheck: @escaping @Sendable () -> Bool = { true },
        tapTracker: AudioTapTracker = .shared
    ) {
        self.config = config
        self.audioApplications = audioApplications
        self.consentCheck = consentCheck
        self.permissionCheck = { requestIfNeeded in
            requestIfNeeded ? CGRequestScreenCaptureAccess() : CGPreflightScreenCaptureAccess()
        }
        self.tapTracker = tapTracker
        self.tapListReader = { AudioTapTracker.systemTapIDs() }
        self.tapOwnerPIDReader = { AudioTapTracker.ownerPID(for: $0) }
        self.streamFactory = { cfg, audioEnabled, delegate in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let (filter, contentSize, scale) = try Self.buildFilter(for: cfg, from: content, audioApplications: audioApplications)
            let streamConfig = cfg.makeStreamConfiguration(
                audioEnabledOverride: audioEnabled,
                contentPointSize: contentSize,
                pointPixelScale: scale
            )
            let stream = SCStream(filter: filter, configuration: streamConfig, delegate: delegate)
            return (stream, contentSize, scale)
        }
        super.init()
    }

    /// Internal initializer allowing tests to inject permission checks, tap readers, and a mock stream driver.
    internal init(
        config: MacCaptureConfig,
        consentCheck: @escaping @Sendable () -> Bool,
        permissionCheck: @escaping PermissionChecker,
        tapTracker: AudioTapTracker = .shared,
        tapListReader: @escaping AudioTapTracker.TapListReader = { AudioTapTracker.systemTapIDs() },
        tapOwnerPIDReader: @escaping AudioTapTracker.TapOwnerPIDReader = { AudioTapTracker.ownerPID(for: $0) },
        streamFactory: StreamFactory? = nil
    ) {
        self.config = config
        self.audioApplications = nil
        self.consentCheck = consentCheck
        self.permissionCheck = permissionCheck
        self.tapTracker = tapTracker
        self.tapListReader = tapListReader
        self.tapOwnerPIDReader = tapOwnerPIDReader
        self.streamFactory = streamFactory ?? { cfg, audioEnabled, delegate in
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let (filter, contentSize, scale) = try Self.buildFilter(for: cfg, from: content)
            let streamConfig = cfg.makeStreamConfiguration(
                audioEnabledOverride: audioEnabled,
                contentPointSize: contentSize,
                pointPixelScale: scale
            )
            let stream = SCStream(filter: filter, configuration: streamConfig, delegate: delegate)
            return (stream, contentSize, scale)
        }
        super.init()
    }

    /// Starts the capture stream. Reserves session ownership synchronously before any `await` so
    /// concurrent calls cannot double-open `SCStream`.
    public func start() async throws {
        guard consentCheck() else {
            throw MacCaptureError.consentRequired
        }

        let run: RunRecord? = stateQueue.sync {
            guard activeRunID == nil else { return nil }
            let id = nextGeneration
            nextGeneration &+= 1
            latestGeneration = id
            let created = RunRecord(
                id: id,
                audioEnabled: config.mode.capturesAudio,
                audioFormat: config.audioFormat,
                audioCallback: _onAudioChunk,
                videoCallback: _onVideoSampleBuffer,
                stopCallback: _onStopped
            )
            runsByID[id] = created
            activeRunID = id
            return created
        }
        guard let run else {
            throw MacCaptureError.alreadyRunning
        }

        do {
            guard permissionCheck(config.requestPermissionIfNeeded) else {
                throw MacCaptureError.permissionDenied
            }

            let (stream, contentSize, scale) = try await streamFactory(config, run.audioEnabled, self)
            guard isStillStartingActive(run) else {
                throw CancellationError()
            }

            stateQueue.sync {
                run.contentPointSize = contentSize
                run.pointPixelScale = scale
            }

            if run.audioEnabled {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioOutputQueue)
                stateQueue.sync { run.audioOutputAttached = true }
            }
            if config.mode.capturesScreen {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoOutputQueue)
            }

            // Snapshot system taps BEFORE exposing `run.stream` to concurrent `stop()` / delegate calls.
            let beforeTaps: Set<AudioObjectID>? = run.audioEnabled
                ? tapTracker.beginOwnCapture(readTaps: tapListReader)
                : nil

            let installed = stateQueue.sync { () -> Bool in
                guard activeRunID == run.id, case .starting = run.phase, !Task.isCancelled else { return false }
                run.stream = stream
                inFlightStartRunsByID[run.id] = run
                return true
            }
            guard installed else {
                if stateQueue.sync(execute: { run.audioOutputAttached }) {
                    if (try? stream.removeStreamOutput(self, type: .audio)) != nil {
                        stateQueue.sync { run.audioOutputAttached = false }
                    }
                }
                throw CancellationError()
            }
            defer {
                stateQueue.sync {
                    _ = inFlightStartRunsByID.removeValue(forKey: run.id)
                }
            }

            try await stream.startCapture()

            // `startCapture()` succeeded: unconditionally record `everStarted = true` and register
            // tap ownership before deciding whether to run, coalesce, or stop a newly-live stream.
            enum PostStartAction {
                case running
                case awaitTask(Task<Error?, Never>)
                case awaitThenStopLiveStream(Task<Error?, Never>)
                case alreadySettled
            }

            func registerTapIfNeededLocked() {
                guard let beforeTaps, run.audioEnabled, !run.audioTapRegistered, !run.delegateTerminated else {
                    return
                }
                tapTracker.completeOwnCapture(
                    for: run.tapSessionID,
                    before: beforeTaps,
                    readTaps: tapListReader,
                    readOwnerPID: tapOwnerPIDReader
                )
                run.audioTapRegistered = true
            }

            let action: PostStartAction = stateQueue.sync {
                run.everStarted = true
                if activeRunID == run.id, case .starting = run.phase, !Task.isCancelled {
                    registerTapIfNeededLocked()
                    run.phase = .running
                    return .running
                }
                if activeRunID == run.id {
                    activeRunID = nil
                }
                if run.delegateTerminated {
                    if case .stopping(let existingTask) = run.phase {
                        return .awaitTask(existingTask)
                    }
                    return .alreadySettled
                }
                switch run.phase {
                case .stopping(let existingTask):
                    if run.streamTerminated {
                        // A premature `stopCapture()` already returned before `startCapture()` succeeded;
                        // await that task, then issue a real stop on the now-live stream.
                        return .awaitThenStopLiveStream(existingTask)
                    }
                    registerTapIfNeededLocked()
                    return .awaitTask(existingTask)
                case .stopFailed, .stopped:
                    // Concurrent `stop()` failed or settled prematurely before `startCapture()` returned.
                    // Because `delegateTerminated == false`, the stream just went live on the OS:
                    // re-insert into `runsByID`, track its tap, and launch a real serialized stop.
                    runsByID[run.id] = run
                    run.streamTerminated = false
                    run.stopNotifierClaimed = false
                    run.deliverTrailingAudioOnStop = false
                    run.restoreActiveOnStopFailure = false
                    registerTapIfNeededLocked()
                    let task = startStopTaskLocked(
                        for: run,
                        deliverTrailingAudio: false,
                        restoreActiveIfLatest: false
                    )
                    return .awaitTask(task)
                case .starting, .running:
                    registerTapIfNeededLocked()
                    let task = startStopTaskLocked(
                        for: run,
                        deliverTrailingAudio: false,
                        restoreActiveIfLatest: false
                    )
                    return .awaitTask(task)
                }
            }

            switch action {
            case .running:
                return
            case .awaitTask(let task):
                _ = await task.value
                throw CancellationError()
            case .awaitThenStopLiveStream(let existingTask):
                _ = await existingTask.value
                let realStopTask: Task<Error?, Never>? = stateQueue.sync {
                    guard !run.delegateTerminated else { return nil }
                    runsByID[run.id] = run
                    run.streamTerminated = false
                    run.stopNotifierClaimed = false
                    run.deliverTrailingAudioOnStop = false
                    run.restoreActiveOnStopFailure = false
                    registerTapIfNeededLocked()
                    return startStopTaskLocked(
                        for: run,
                        deliverTrailingAudio: false,
                        restoreActiveIfLatest: false
                    )
                }
                if let realStopTask {
                    _ = await realStopTask.value
                }
                throw CancellationError()
            case .alreadySettled:
                throw CancellationError()
            }
        } catch let captureError as MacCaptureError {
            await settleStartFailure(for: run)
            throw captureError
        } catch is CancellationError {
            await settleStartFailure(for: run)
            throw CancellationError()
        } catch {
            await settleStartFailure(for: run)
            throw MacCaptureError.streamFailed(error.localizedDescription)
        }
    }

    /// Stops ALL non-`.stopped` runs in `runsByID` (active, starting, already-stopping, or
    /// previously failed-to-stop), coalescing concurrent `stop()` calls onto each run's shared stop
    /// task, draining trailing audio, and notifying each run's own bound `stopCallback` once.
    public func stop() async {
        struct StopTarget {
            let run: RunRecord
            let task: Task<Error?, Never>
            let stopCallback: (@Sendable (String) -> Void)?
            let shouldNotify: Bool
        }

        let targets: [StopTarget] = stateQueue.sync {
            let currentActiveID = activeRunID
            activeRunID = nil

            var list: [StopTarget] = []
            for run in runsByID.values.sorted(by: { $0.id < $1.id }) {
                let wasActive = (run.id == currentActiveID)
                let shouldRestoreIfFailed = wasActive || (currentActiveID == nil && run.id == latestGeneration)
                run.deliverTrailingAudioOnStop = true
                if shouldRestoreIfFailed {
                    run.restoreActiveOnStopFailure = true
                }

                switch run.phase {
                case .stopped:
                    continue
                case .stopping(let existingTask):
                    let notify = !run.stopNotifierClaimed
                    if notify { run.stopNotifierClaimed = true }
                    list.append(StopTarget(
                        run: run,
                        task: existingTask,
                        stopCallback: run.stopCallback,
                        shouldNotify: notify
                    ))
                case .starting, .running, .stopFailed:
                    run.stopNotifierClaimed = true
                    let task = startStopTaskLocked(
                        for: run,
                        deliverTrailingAudio: true,
                        restoreActiveIfLatest: shouldRestoreIfFailed
                    )
                    list.append(StopTarget(
                        run: run,
                        task: task,
                        stopCallback: run.stopCallback,
                        shouldNotify: true
                    ))
                }
            }
            return list
        }

        guard !targets.isEmpty else { return }

        for target in targets {
            let err = await target.task.value
            guard target.shouldNotify else { continue }
            if let err {
                target.stopCallback?("error:\(err.localizedDescription)")
            } else {
                target.stopCallback?("stopped")
            }
        }
    }

    /// Refresh an audio-only inclusion filter in place. Never broaden it to the entire
    /// display, even if no eligible app is left or the content query fails.
    public func refreshAudioApplications() async throws {
        guard config.mode == .audioOnly, let audioApplications, consentCheck(),
              let stream = stateQueue.sync(execute: { activeRunLocked?.stream as? SCStream }) else {
            throw CancellationError()
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let (filter, _, _) = try Self.buildFilter(for: config, from: content, audioApplications: audioApplications)
        try Task.checkCancellation()
        guard consentCheck(), stateQueue.sync(execute: { activeRunLocked?.stream === stream }) else {
            throw CancellationError()
        }
        try await stream.updateContentFilter(filter)
    }

    /// Dynamically attaches or detaches system audio on a running stream without dropping capture.
    public func setAudioEnabled(_ enabled: Bool) async throws {
        enum TransitionPrep {
            case ready(RunRecord, any CaptureStreamDriver, Bool, UUID)
            case noOp
            case notStarted
            case notRunning
            case transitionBusy
        }

        let prep = stateQueue.sync { () -> TransitionPrep in
            guard let run = activeRunLocked else { return .notRunning }
            guard run.everStarted, let stream = run.stream else { return .notStarted }
            guard run.activeAudioTransitionID == nil else { return .transitionBusy }
            guard run.audioEnabled != enabled else { return .noOp }
            let transitionID = UUID()
            run.activeAudioTransitionID = transitionID
            return .ready(run, stream, run.audioOutputAttached, transitionID)
        }

        let run: RunRecord
        let stream: any CaptureStreamDriver
        let wasOutputAttached: Bool
        let transitionID: UUID
        switch prep {
        case .ready(let r, let s, let attached, let tid):
            run = r
            stream = s
            wasOutputAttached = attached
            transitionID = tid
        case .noOp:
            return
        case .notRunning:
            throw MacCaptureError.streamFailed("capture session is not running")
        case .notStarted:
            throw MacCaptureError.streamFailed("capture session is still starting")
        case .transitionBusy:
            throw MacCaptureError.streamFailed("audio configuration change already in progress")
        }

        // Release transition ownership in ONE place, strictly gated by `transitionID`.
        defer {
            stateQueue.sync {
                if run.activeAudioTransitionID == transitionID {
                    run.activeAudioTransitionID = nil
                }
            }
        }

        let newConfig = config.makeStreamConfiguration(
            audioEnabledOverride: enabled,
            contentPointSize: run.contentPointSize,
            pointPixelScale: run.pointPixelScale
        )

        var attachedByThisCall = false
        var driverAudioEnabledByThisCall = false
        var capturedBeforeTaps: Set<AudioObjectID> = []
        do {
            if enabled {
                // Drain any undrained trailing samples before resetting converter for re-enable.
                let existingCallback = stateQueue.sync { run.audioCallback }
                drainRemainingAudio(for: run, to: existingCallback)

                if !wasOutputAttached {
                    try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioOutputQueue)
                    attachedByThisCall = true
                    stateQueue.sync {
                        run.audioOutputAttached = true
                    }
                }

                let beforeTaps = tapTracker.beginOwnCapture(readTaps: tapListReader)
                capturedBeforeTaps = beforeTaps
                try await stream.updateConfiguration(newConfig)
                driverAudioEnabledByThisCall = true

                let stillActive = stateQueue.sync { () -> Bool in
                    guard activeRunID == run.id else { return false }
                    switch run.phase {
                    case .running, .stopFailed:
                        break
                    case .starting, .stopping, .stopped:
                        return false
                    }
                    if !run.audioTapRegistered {
                        tapTracker.completeOwnCapture(
                            for: run.tapSessionID,
                            before: beforeTaps,
                            readTaps: tapListReader,
                            readOwnerPID: tapOwnerPIDReader
                        )
                        run.audioTapRegistered = true
                    }
                    run.audioEnabled = true
                    run.audioOutputAttached = true
                    return true
                }

                guard stillActive else {
                    throw CancellationError()
                }
                attachedByThisCall = false
                driverAudioEnabledByThisCall = false
            } else {
                try await stream.updateConfiguration(newConfig)

                // Immediately commit `audioEnabled = false` and set `audioDraining = true` while
                // `run` remains in `runsByID`, so already-enqueued buffers for `run.id` continue
                // delivering cleanly even if a newer Run B already occupies `activeRunID`.
                let (stillActive, boundCallback) = stateQueue.sync {
                    () -> (Bool, (@Sendable (SystemAudioChunk) -> Void)?) in
                    run.audioEnabled = false
                    run.audioDraining = true
                    let active: Bool
                    if activeRunID == run.id {
                        switch run.phase {
                        case .running, .stopFailed:
                            active = true
                        case .starting, .stopping, .stopped:
                            active = false
                        }
                    } else {
                        active = false
                    }
                    return (active, run.audioCallback)
                }

                guard stillActive else {
                    drainRemainingAudio(for: run, to: boundCallback)
                    stateQueue.sync {
                        run.audioDraining = false
                        if run.audioTapRegistered {
                            run.audioTapRegistered = false
                            tapTracker.endOwnCapture(for: run.tapSessionID, readTaps: tapListReader)
                        }
                    }
                    throw CancellationError()
                }

                // Preserve `audioOutputAttached = true` if removeStreamOutput fails.
                var removeError: Error?
                if stateQueue.sync(execute: { run.audioOutputAttached }) {
                    do {
                        try stream.removeStreamOutput(self, type: .audio)
                        stateQueue.sync { run.audioOutputAttached = false }
                    } catch {
                        removeError = error
                    }
                }

                drainRemainingAudio(for: run, to: boundCallback)

                stateQueue.sync {
                    run.audioDraining = false
                    if run.audioTapRegistered {
                        run.audioTapRegistered = false
                        tapTracker.endOwnCapture(for: run.tapSessionID, readTaps: tapListReader)
                    }
                }

                if let removeError {
                    throw MacCaptureError.streamFailed(removeError.localizedDescription)
                }
            }
        } catch {
            var driverAudioStillEnabled = false
            if driverAudioEnabledByThisCall {
                let revertConfig = config.makeStreamConfiguration(
                    audioEnabledOverride: false,
                    contentPointSize: run.contentPointSize,
                    pointPixelScale: run.pointPixelScale
                )
                do {
                    try await stream.updateConfiguration(revertConfig)
                } catch {
                    driverAudioStillEnabled = true
                }
            }

            if driverAudioStillEnabled {
                stateQueue.sync {
                    guard !run.streamTerminated else { return }
                    run.audioEnabled = true
                    if !run.audioTapRegistered {
                        tapTracker.completeOwnCapture(
                            for: run.tapSessionID,
                            before: capturedBeforeTaps,
                            readTaps: tapListReader,
                            readOwnerPID: tapOwnerPIDReader
                        )
                        run.audioTapRegistered = true
                    }
                }
            } else if attachedByThisCall {
                var detachedCleanly = false
                do {
                    try stream.removeStreamOutput(self, type: .audio)
                    detachedCleanly = true
                } catch {
                    detachedCleanly = false
                }
                if detachedCleanly {
                    stateQueue.sync { run.audioOutputAttached = false }
                }
            }
            if let captureError = error as? MacCaptureError {
                throw captureError
            }
            if error is CancellationError {
                throw error
            }
            throw MacCaptureError.streamFailed(error.localizedDescription)
        }
    }

    // MARK: - SCStreamOutput

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch type {
        case .audio:
            guard let target = audioTarget(for: stream) else { return }
            let hostTimeNs = DispatchTime.now().uptimeNanoseconds
            let chunks = target.run.audioConverter.process(sampleBuffer, hostTimeNs: hostTimeNs)
            for chunk in chunks {
                target.callback(chunk)
            }

        case .screen:
            guard let callback = activeVideoCallback(for: stream) else { return }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
               let rawStatus = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: rawStatus),
               status != .complete {
                return
            }
            callback(sampleBuffer)

        default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        handleStreamDidStop(stream: stream, error: error)
    }

    internal func handleStreamDidStop(stream: AnyObject, error: Error) {
        let reason = Self.classifyStopReason(error)
        stateQueue.sync {
            guard let run = findRunLocked(for: stream) ?? findInFlightStartRunLocked(for: stream) else { return }
            run.delegateTerminated = true
            run.streamTerminated = true
            guard runsByID[run.id] != nil else {
                // Premature `stop()` already removed `run` from `runsByID`; recording
                // `delegateTerminated = true` prevents post-`startCapture()` from resurrecting it.
                return
            }
            if case .stopping = run.phase {
                // In-flight `executeStop` or delegate stop already owns draining, removal, and notification.
                return
            }
            if activeRunID == run.id {
                activeRunID = nil
            }
            let boundAudioCallback = run.audioCallback
            let boundStopCallback = run.stopCallback
            let shouldDrainAudio = run.audioEnabled || run.audioDraining || run.audioOutputAttached
            run.stopNotifierClaimed = true
            let task = Task<Error?, Never> { [self] in
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    self.audioOutputQueue.async {
                        if shouldDrainAudio {
                            let trailing = run.audioConverter.drain(
                                hostTimeNs: DispatchTime.now().uptimeNanoseconds
                            )
                            if let boundAudioCallback {
                                for chunk in trailing {
                                    boundAudioCallback(chunk)
                                }
                            }
                        }
                        self.stateQueue.sync {
                            self.finalizeStoppedLocked(run: run, detachedCleanly: true)
                        }
                        continuation.resume()
                    }
                }
                boundStopCallback?(reason)
                return nil
            }
            run.phase = .stopping(task)
        }
    }

    // MARK: - Internal Helpers & Testing Seams

    /// Synchronously feeds a synthetic `AVAudioPCMBuffer` through the active run's audio queue.
    internal func feedTestAudioBuffer(_ buffer: AVAudioPCMBuffer, hostTimeNs: UInt64) {
        audioOutputQueue.sync {
            let target = stateQueue.sync { () -> (run: RunRecord, callback: (@Sendable (SystemAudioChunk) -> Void))? in
                guard let run = activeRunLocked, run.audioEnabled, let cb = run.audioCallback else { return nil }
                return (run, cb)
            }
            guard let target else { return }
            let chunks = target.run.audioConverter.processBuffer(buffer, hostTimeNs: hostTimeNs)
            for chunk in chunks {
                target.callback(chunk)
            }
        }
    }

    /// Enqueues a synthetic `AVAudioPCMBuffer` asynchronously onto `audioOutputQueue` targeting a
    /// specific stream driver (simulating real SCStream queued audio callbacks racing with stop/disable).
    internal func enqueueTestAudioBuffer(
        for stream: any CaptureStreamDriver,
        buffer: AVAudioPCMBuffer,
        hostTimeNs: UInt64,
        beforeProcess: (@Sendable () -> Void)? = nil
    ) {
        audioOutputQueue.async { [self] in
            beforeProcess?()
            guard let target = self.audioTarget(for: stream) else { return }
            let chunks = target.run.audioConverter.processBuffer(buffer, hostTimeNs: hostTimeNs)
            for chunk in chunks {
                target.callback(chunk)
            }
        }
    }

    internal static func classifyStopReason(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           let code = SCStreamError.Code(rawValue: nsError.code) {
            switch code {
            case .userStopped:
                return "user-stopped"
            case .noDisplayList, .noWindowList, .systemStoppedStream, .attemptToStopStreamState:
                return "source-gone"
            default:
                break
            }
        }
        return "error:\(error.localizedDescription)"
    }

    /// Computes live app-level exclusions + window-level title exclusions for
    /// `SCContentFilter(display:excludingApplications:exceptingWindows:)`.
    internal static func computeDisplayFilterPlan(
        for config: MacCaptureConfig,
        applications: [DisplayFilterPlan.AppDescriptor],
        windows: [DisplayFilterPlan.WindowDescriptor]
    ) -> DisplayFilterPlan {
        let bundleSet = Set(config.excludedBundleIDs.filter { !$0.isEmpty })
        let appNameSet = Set(config.excludedAppNames.filter { !$0.isEmpty })
        let titleSubstrings = config.excludedWindowTitleSubstrings.filter { !$0.isEmpty }

        let excludedApps = applications.filter { app in
            bundleSet.contains(app.bundleID) || appNameSet.contains(app.appName)
        }
        let excludedPIDSet = Set(excludedApps.map(\.pid))

        let exceptedWindowIDs: [CGWindowID]
        if config.mode == .audioOnly || titleSubstrings.isEmpty {
            exceptedWindowIDs = []
        } else {
            exceptedWindowIDs = windows.compactMap { window in
                // NEVER place a window of an excluded application into `exceptingWindows`, because
                // SCContentFilter's `exceptingWindows:` inverts exclusion and would show it!
                let ownedByExcludedApp = excludedPIDSet.contains(window.ownerPID)
                    || bundleSet.contains(window.ownerBundleID)
                    || appNameSet.contains(window.ownerAppName)
                guard !ownedByExcludedApp else { return nil }
                let matchesTitle = titleSubstrings.contains { window.title.localizedCaseInsensitiveContains($0) }
                return matchesTitle ? window.windowID : nil
            }
        }

        return DisplayFilterPlan(
            excludedAppPIDs: excludedApps.map(\.pid),
            exceptedWindowIDs: exceptedWindowIDs
        )
    }

    // MARK: - Private State Machine Helpers (must run on `stateQueue` where noted)

    private var activeRunLocked: RunRecord? {
        activeRunID.flatMap { runsByID[$0] }
    }

    private func findRunLocked(for stream: AnyObject) -> RunRecord? {
        runsByID.values.first { ($0.stream as AnyObject?) === stream }
    }

    private func findInFlightStartRunLocked(for stream: AnyObject) -> RunRecord? {
        inFlightStartRunsByID.values.first { ($0.stream as AnyObject?) === stream }
    }

    private func isStillStartingActive(_ run: RunRecord) -> Bool {
        stateQueue.sync {
            guard activeRunID == run.id, case .starting = run.phase, !Task.isCancelled else { return false }
            return true
        }
    }

    private func audioTarget(
        for stream: AnyObject
    ) -> (run: RunRecord, callback: @Sendable (SystemAudioChunk) -> Void)? {
        stateQueue.sync {
            guard let run = findRunLocked(for: stream) else { return nil }
            let acceptsAudio: Bool
            switch run.phase {
            case .stopped:
                acceptsAudio = false
            case .stopping:
                acceptsAudio = run.audioEnabled || run.audioDraining || run.audioOutputAttached
            case .starting, .running, .stopFailed:
                acceptsAudio = run.audioEnabled || run.audioDraining
            }
            guard acceptsAudio, let cb = run.audioCallback else { return nil }
            return (run, cb)
        }
    }

    private func activeVideoCallback(for stream: AnyObject) -> (@Sendable (CMSampleBuffer) -> Void)? {
        stateQueue.sync {
            guard let run = activeRunLocked, (run.stream as AnyObject?) === stream else { return nil }
            return run.videoCallback
        }
    }

    private func drainRemainingAudio(
        for run: RunRecord,
        to callback: (@Sendable (SystemAudioChunk) -> Void)?
    ) {
        audioOutputQueue.sync {
            let trailing = run.audioConverter.drain(hostTimeNs: DispatchTime.now().uptimeNanoseconds)
            guard let callback else { return }
            for chunk in trailing {
                callback(chunk)
            }
        }
    }

    /// Transitions a run atomically to `.stopped`, releasing its tap and removing it from `runsByID`.
    private func finalizeStoppedLocked(run: RunRecord, detachedCleanly: Bool) {
        run.phase = .stopped
        run.streamTerminated = true
        run.audioDraining = false
        run.deliverTrailingAudioOnStop = false
        run.restoreActiveOnStopFailure = false
        if detachedCleanly {
            run.audioOutputAttached = false
        }
        if run.audioTapRegistered {
            run.audioTapRegistered = false
            tapTracker.endOwnCapture(for: run.tapSessionID, readTaps: tapListReader)
        }
        runsByID.removeValue(forKey: run.id)
        if activeRunID == run.id {
            activeRunID = nil
        }
    }

    /// Settles a `start()` failure. If `startCapture()` NEVER succeeded (`!run.everStarted`), the
    /// stream never ran — even if a concurrent `stop()` failed `stopCapture()` — so the run is
    /// ALWAYS cleaned up to `.stopped` and removed from `runsByID` (never trapped as active!).
    private func settleStartFailure(for run: RunRecord) async {
        enum FailureAction {
            case alreadyLiveOrGone
            case awaitStopTask(Task<Error?, Never>)
            case finalizeUnstarted((any CaptureStreamDriver)?, Bool)
        }

        let action: FailureAction = stateQueue.sync {
            guard runsByID[run.id] != nil else { return .alreadyLiveOrGone }
            if run.everStarted {
                return .alreadyLiveOrGone
            }
            // Stream never started: mark terminated so any in-flight `stop()` also treats it as stopped.
            run.streamTerminated = true
            if case .stopping(let task) = run.phase {
                return .awaitStopTask(task)
            }
            return .finalizeUnstarted(run.stream, run.audioOutputAttached)
        }

        switch action {
        case .alreadyLiveOrGone:
            return
        case .awaitStopTask(let task):
            _ = await task.value
        case .finalizeUnstarted(let stream, let audioAttached):
            var detached = !audioAttached
            if let stream, audioAttached {
                do {
                    try stream.removeStreamOutput(self, type: .audio)
                    detached = true
                } catch {
                    detached = false
                }
            }
            audioOutputQueue.sync {}
            stateQueue.sync {
                finalizeStoppedLocked(run: run, detachedCleanly: detached)
            }
        }
    }

    /// Creates a single shared `.stopping` task for `run` (must be called on `stateQueue`).
    private func startStopTaskLocked(
        for run: RunRecord,
        deliverTrailingAudio: Bool,
        restoreActiveIfLatest: Bool
    ) -> Task<Error?, Never> {
        if deliverTrailingAudio {
            run.deliverTrailingAudioOnStop = true
        }
        if restoreActiveIfLatest {
            run.restoreActiveOnStopFailure = true
        }
        if case .stopping(let existing) = run.phase {
            return existing
        }
        let task = Task<Error?, Never> { [self] in
            await self.executeStop(for: run)
        }
        run.phase = .stopping(task)
        return task
    }

    /// Executes the single serialized stop lifecycle for `run`.
    private func executeStop(for run: RunRecord) async -> Error? {
        let (stream, alreadyTerminated) = stateQueue.sync { () -> ((any CaptureStreamDriver)?, Bool) in
            (run.stream, run.streamTerminated)
        }

        var rawStopError: Error?
        if let stream, !alreadyTerminated {
            do {
                try await stream.stopCapture()
            } catch {
                rawStopError = error
            }
        }

        // Single atomic decision: check `streamTerminated`, transition to `.stopFailed` on error
        // (restoring into `activeRunID` ONLY if this is still `latestGeneration` and requested),
        // or mark `streamTerminated = true` and proceed to drain & `.stopped`.
        let failureError: Error? = stateQueue.sync {
            if let rawStopError {
                if run.streamTerminated {
                    return nil
                }
                run.phase = .stopFailed
                if run.restoreActiveOnStopFailure && activeRunID == nil && run.id == latestGeneration {
                    activeRunID = run.id
                }
                run.restoreActiveOnStopFailure = false
                run.deliverTrailingAudioOnStop = false
                run.stopNotifierClaimed = false
                return rawStopError
            } else {
                run.streamTerminated = true
                return nil
            }
        }

        if let failureError {
            return failureError
        }

        let audioAttached = stateQueue.sync { run.audioOutputAttached }

        var detachedCleanly = !audioAttached
        if let stream, audioAttached {
            do {
                try stream.removeStreamOutput(self, type: .audio)
                detachedCleanly = true
            } catch {
                detachedCleanly = false
            }
        }

        // Lock order: `audioOutputQueue -> stateQueue -> tapTracker.lock` (matching `handleStreamDidStop`).
        // Inside `audioOutputQueue.sync`:
        // - If `!deliver`, finalize immediately in the same `stateQueue.sync` so no late `stop()` can
        //   upgrade `deliverTrailingAudioOnStop` after we decide not to drain.
        // - If `deliver`, keep `run` in `.stopping` inside `runsByID` while draining and delivering
        //   `onAudioChunk`, and THEN finalize on `stateQueue` so callers observe full quiescence!
        audioOutputQueue.sync {
            let drainInfo: (shouldDeliver: Bool, callback: (@Sendable (SystemAudioChunk) -> Void)?) =
                stateQueue.sync {
                    let hasAudio = run.audioEnabled || run.audioDraining || run.audioOutputAttached || audioAttached
                    let deliver = run.deliverTrailingAudioOnStop && hasAudio
                    let cb = run.audioCallback
                    if !deliver {
                        finalizeStoppedLocked(run: run, detachedCleanly: detachedCleanly)
                    }
                    return (deliver, cb)
                }
            if drainInfo.shouldDeliver {
                let trailing = run.audioConverter.drain(hostTimeNs: DispatchTime.now().uptimeNanoseconds)
                if let callback = drainInfo.callback {
                    for chunk in trailing {
                        callback(chunk)
                    }
                }
                stateQueue.sync {
                    finalizeStoppedLocked(run: run, detachedCleanly: detachedCleanly)
                }
            }
        }
        return nil
    }

    private static func buildFilter(
        for config: MacCaptureConfig,
        from content: SCShareableContent,
        audioApplications: AudioApplications? = nil
    ) throws -> (SCContentFilter, CGSize, Double) {
        let filter: SCContentFilter
        let pointSize: CGSize

        switch config.target {
        case .window(let windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw MacCaptureError.windowNotFound(windowID)
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            pointSize = window.frame.size

        case .mainDisplay:
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                throw MacCaptureError.noDisplay
            }
            filter = try makeDisplayFilter(for: config, display: display, content: content, audioApplications: audioApplications)
            pointSize = CGSize(width: display.width, height: display.height)

        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw MacCaptureError.noDisplay
            }
            filter = try makeDisplayFilter(for: config, display: display, content: content, audioApplications: audioApplications)
            pointSize = CGSize(width: display.width, height: display.height)
        }

        var scale = 1.0
        if #available(macOS 14.0, *) {
            scale = max(1.0, Double(filter.pointPixelScale))
        }
        return (filter, pointSize, scale)
    }

    private static func makeDisplayFilter(
        for config: MacCaptureConfig,
        display: SCDisplay,
        content: SCShareableContent,
        audioApplications: AudioApplications?
    ) throws -> SCContentFilter {
        let appDescriptors = content.applications.map {
            DisplayFilterPlan.AppDescriptor(
                pid: $0.processID,
                bundleID: $0.bundleIdentifier,
                appName: $0.applicationName
            )
        }
        let windowDescriptors = content.windows.map {
            DisplayFilterPlan.WindowDescriptor(
                windowID: $0.windowID,
                ownerPID: $0.owningApplication?.processID ?? 0,
                ownerBundleID: $0.owningApplication?.bundleIdentifier ?? "",
                ownerAppName: $0.owningApplication?.applicationName ?? "",
                title: $0.title ?? ""
            )
        }
        let plan = computeDisplayFilterPlan(
            for: config,
            applications: appDescriptors,
            windows: windowDescriptors
        )

        let excludedPIDSet = Set(plan.excludedAppPIDs)
        if config.mode == .audioOnly, let audioApplications {
            let allowed = audioApplications(content).subtracting(excludedPIDSet)
            let apps = content.applications.filter { allowed.contains($0.processID) }
            guard !apps.isEmpty else { throw MacCaptureError.streamFailed("No applications to share") }
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        }
        let exceptedWindowSet = Set(plan.exceptedWindowIDs)
        let excludedApps = content.applications.filter { excludedPIDSet.contains($0.processID) }
        let exceptedWindows = content.windows.filter { exceptedWindowSet.contains($0.windowID) }

        return SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: exceptedWindows
        )
    }
}
