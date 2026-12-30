// Single shared OBS-safe zero-copy AVCaptureSession camera bus.
// One AVCaptureSession fans out retained CVPixelBuffer frames to every active visual modality
// (hands, eye gaze, blinks, face blendshapes, head pose, silent-speech lip reading) with:
// - Strict DATA-driven camera exclusions (OBS Virtual, Sony, Cam Link, Elgato, Canon EOS, Blackmagic, NDI)
// - Demand-gated lifecycle: starts when subscriberCount 0 -> 1, stops & releases camera when 1 -> 0
// - Active/idle FPS stepping and single-threaded Metal-safe perception dispatch queue
// - Zero closed enums (all modality IDs, provider IDs, and device exclusions are open String DATA)

import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Open-DATA Camera Bus Config (`trillion.camera-bus.v1`)

public struct CameraResolutionConfig: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int = 640, height: Int = 480) {
        self.width = max(160, width)
        self.height = max(120, height)
    }
}

public struct CameraBusConfig: Codable, Equatable, Sendable {
    public var preferredDeviceUID: String?
    public var fallbackToBuiltin: Bool
    public var excludeDevicePatterns: [String]
    public var resolution: CameraResolutionConfig
    public var pixelFormat: String
    public var fpsActive: Double
    public var fpsIdle: Double
    public var idleAfterMs: Double
    public var stopCameraWhenZeroSubscribers: Bool
    public var releaseTimeoutMs: Double

    public static let defaultExcludePatterns: [String] = [
        "OBS Virtual",
        "Cam Link",
        "Elgato",
        "Sony",
        "Canon EOS",
        "Blackmagic",
        "NDI",
        "Virtual Camera",
        "Snap Camera",
        "mmhmm",
    ]

    public static let `default` = CameraBusConfig()

    private enum CodingKeys: String, CodingKey {
        case preferredDeviceUID = "preferred_device_uid"
        case fallbackToBuiltin = "fallback_to_builtin"
        case excludeDevicePatterns = "exclude_device_patterns"
        case resolution
        case pixelFormat = "pixel_format"
        case fpsActive = "fps_active"
        case fpsIdle = "fps_idle"
        case idleAfterMs = "idle_after_ms"
        case stopCameraWhenZeroSubscribers = "stop_camera_when_zero_subscribers"
        case releaseTimeoutMs = "release_timeout_ms"
    }

    public init(
        preferredDeviceUID: String? = nil,
        fallbackToBuiltin: Bool = true,
        excludeDevicePatterns: [String] = CameraBusConfig.defaultExcludePatterns,
        resolution: CameraResolutionConfig = CameraResolutionConfig(width: 640, height: 480),
        pixelFormat: String = "420v",
        fpsActive: Double = 60.0,
        fpsIdle: Double = 15.0,
        idleAfterMs: Double = 8000.0,
        stopCameraWhenZeroSubscribers: Bool = true,
        releaseTimeoutMs: Double = 150.0
    ) {
        self.preferredDeviceUID = preferredDeviceUID
        self.fallbackToBuiltin = fallbackToBuiltin
        self.excludeDevicePatterns = excludeDevicePatterns
        self.resolution = resolution
        self.pixelFormat = pixelFormat
        self.fpsActive = max(1.0, fpsActive)
        self.fpsIdle = max(1.0, min(fpsIdle, fpsActive))
        self.idleAfterMs = max(500.0, idleAfterMs)
        self.stopCameraWhenZeroSubscribers = stopCameraWhenZeroSubscribers
        self.releaseTimeoutMs = max(10.0, releaseTimeoutMs)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = CameraBusConfig.default
        self.preferredDeviceUID = try c.decodeIfPresent(String.self, forKey: .preferredDeviceUID)
        self.fallbackToBuiltin = try c.decodeIfPresent(Bool.self, forKey: .fallbackToBuiltin) ?? def.fallbackToBuiltin
        self.excludeDevicePatterns = try c.decodeIfPresent([String].self, forKey: .excludeDevicePatterns) ?? def.excludeDevicePatterns
        self.resolution = try c.decodeIfPresent(CameraResolutionConfig.self, forKey: .resolution) ?? def.resolution
        self.pixelFormat = try c.decodeIfPresent(String.self, forKey: .pixelFormat) ?? def.pixelFormat
        self.fpsActive = max(1.0, try c.decodeIfPresent(Double.self, forKey: .fpsActive) ?? def.fpsActive)
        self.fpsIdle = max(1.0, min(try c.decodeIfPresent(Double.self, forKey: .fpsIdle) ?? def.fpsIdle, self.fpsActive))
        self.idleAfterMs = max(500.0, try c.decodeIfPresent(Double.self, forKey: .idleAfterMs) ?? def.idleAfterMs)
        self.stopCameraWhenZeroSubscribers = try c.decodeIfPresent(Bool.self, forKey: .stopCameraWhenZeroSubscribers) ?? def.stopCameraWhenZeroSubscribers
        self.releaseTimeoutMs = max(10.0, try c.decodeIfPresent(Double.self, forKey: .releaseTimeoutMs) ?? def.releaseTimeoutMs)
    }

    /// Decode either a full `trillion.camera-bus.v1` document (with nested `"camera_bus"`)
    /// or a standalone `CameraBusConfig` JSON object.
    public static func load(from data: Data) throws -> CameraBusConfig {
        struct Wrapper: Decodable {
            let cameraBus: CameraBusConfig?
            private enum CodingKeys: String, CodingKey {
                case cameraBus = "camera_bus"
            }
        }
        let decoder = JSONDecoder()
        if let wrapped = try? decoder.decode(Wrapper.self, from: data), let nested = wrapped.cameraBus {
            return nested
        }
        return try decoder.decode(CameraBusConfig.self, from: data)
    }

    public static func load(fromFile url: URL) -> CameraBusConfig {
        guard let data = try? Data(contentsOf: url), let cfg = try? load(from: data) else {
            return .default
        }
        return cfg
    }
}

// MARK: - Device Descriptor & OBS/Sony-Safe Selection

public struct CameraDeviceDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { uniqueID }
    public let uniqueID: String
    public let localizedName: String
    public let modelID: String
    public let isBuiltIn: Bool
    public let isExternal: Bool

    public init(
        uniqueID: String,
        localizedName: String,
        modelID: String = "",
        isBuiltIn: Bool = false,
        isExternal: Bool = false
    ) {
        self.uniqueID = uniqueID
        self.localizedName = localizedName
        self.modelID = modelID
        self.isBuiltIn = isBuiltIn
        self.isExternal = isExternal
    }
}

public enum CameraDeviceSelector {
    /// Returns true when the camera matches ANY DATA exclusion pattern (case-insensitive substring
    /// or simple `*` wildcard against localizedName, modelID, or uniqueID).
    public static func isExcluded(
        _ device: CameraDeviceDescriptor,
        patterns: [String]
    ) -> Bool {
        let haystacks = [
            device.localizedName.lowercased(),
            device.modelID.lowercased(),
            device.uniqueID.lowercased(),
        ]
        for rawPattern in patterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { continue }
            if trimmed.contains("*") {
                let parts = trimmed.split(separator: "*", omittingEmptySubsequences: true).map(String.init)
                for h in haystacks {
                    if wildcardMatches(h, parts: parts) {
                        return true
                    }
                }
            } else {
                for h in haystacks where h.contains(trimmed) {
                    return true
                }
            }
        }
        return false
    }

    /// Returns all cameras eligible for visual perception (strictly excluding OBS/Sony/virtual stream cams).
    public static func eligibleDevices(
        from devices: [CameraDeviceDescriptor],
        config: CameraBusConfig
    ) -> [CameraDeviceDescriptor] {
        devices.filter { !isExcluded($0, patterns: config.excludeDevicePatterns) }
    }

    /// Deterministic OBS-safe device selection:
    /// 1. Explicit `preferredDeviceUID` ONLY IF it is NOT excluded.
    /// 2. Built-in camera (e.g. FaceTime HD / MacBook Pro Camera) when `fallbackToBuiltin == true`.
    /// 3. First remaining non-excluded camera.
    /// Never returns an excluded device (OBS Virtual, Sony, Cam Link, Elgato, etc.).
    public static func select(
        from devices: [CameraDeviceDescriptor],
        config: CameraBusConfig
    ) -> CameraDeviceDescriptor? {
        let eligible = eligibleDevices(from: devices, config: config)
        guard !eligible.isEmpty else { return nil }

        if let preferred = config.preferredDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty,
           let match = eligible.first(where: { $0.uniqueID == preferred }) {
            return match
        }

        if config.fallbackToBuiltin {
            if let builtIn = eligible.first(where: { $0.isBuiltIn }) {
                return builtIn
            }
            if let namedBuiltIn = eligible.first(where: {
                let lower = $0.localizedName.lowercased()
                return lower.contains("facetime") || lower.contains("macbook") || lower.contains("built-in") || lower.contains("desk view") == false && lower.contains("studio display")
            }) {
                return namedBuiltIn
            }
        }

        return eligible.first
    }

    private static func wildcardMatches(_ haystack: String, parts: [String]) -> Bool {
        guard !parts.isEmpty else { return true }
        var searchStart = haystack.startIndex
        for part in parts {
            guard let range = haystack.range(of: part, range: searchStart..<haystack.endIndex) else {
                return false
            }
            searchStart = range.upperBound
        }
        return true
    }

    /// Enumerate live macOS `AVCaptureDevice` cameras without opening any stream.
    public static func discoverSystemDevices() -> [CameraDeviceDescriptor] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) {
            deviceTypes.append(.external)
            deviceTypes.append(.continuityCamera)
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.map { dev in
            let isBuiltIn = dev.deviceType == .builtInWideAngleCamera
            let isExternal: Bool
            if #available(macOS 14.0, *) {
                isExternal = dev.deviceType == .external || dev.deviceType == .continuityCamera
            } else {
                isExternal = !isBuiltIn
            }
            return CameraDeviceDescriptor(
                uniqueID: dev.uniqueID,
                localizedName: dev.localizedName,
                modelID: dev.modelID,
                isBuiltIn: isBuiltIn,
                isExternal: isExternal
            )
        }
    }
}

// MARK: - Zero-Copy Frame Packet

/// Retained zero-copy frame delivered to every subscribed perception consumer.
/// `CVPixelBuffer` is reference-counted by CoreVideo — fanning out one packet to N subscribers
/// copies ZERO pixel bytes.
public final class CameraFramePacket: @unchecked Sendable {
    public let sequence: UInt64
    public let acquisitionMs: Double
    public let arrivalMs: Double
    public var timestampMs: Double { acquisitionMs }
    public let width: Int
    public let height: Int
    public let deviceUID: String
    public let pixelBuffer: CVPixelBuffer

    public init(
        sequence: UInt64,
        timestampMs: Double,
        deviceUID: String,
        pixelBuffer: CVPixelBuffer,
        arrivalMs: Double = ProcessInfo.processInfo.systemUptime * 1000
    ) {
        self.sequence = sequence
        self.acquisitionMs = timestampMs
        self.arrivalMs = arrivalMs
        self.width = CVPixelBufferGetWidth(pixelBuffer)
        self.height = CVPixelBufferGetHeight(pixelBuffer)
        self.deviceUID = deviceUID
        self.pixelBuffer = pixelBuffer
    }
}

/// Validates the shared host timeline for every sample, including throttled samples.
public struct CameraHostTimeline: Sendable {
    private var lastAcquisitionMs: Double?
    private var lastArrivalMs: Double?
    private var lastDeliveredMs = -Double.infinity
    private var acquisitionFloorMs = 0.0

    public init() {}

    public mutating func rebase(afterMs: Double = 0) {
        // Keep the last delivered time as a floor across device, format and wake boundaries.
        acquisitionFloorMs = max(acquisitionFloorMs, lastAcquisitionMs?.nextUp ?? 0, lastDeliveredMs, afterMs)
        lastAcquisitionMs = nil
        lastArrivalMs = nil
        lastDeliveredMs = -Double.infinity
    }

    public mutating func accept(acquisitionMs: Double, arrivalMs: Double, fps: Double) -> Bool {
        guard acquisitionMs.isFinite, arrivalMs.isFinite, acquisitionMs >= 0,
              acquisitionMs >= acquisitionFloorMs, arrivalMs >= acquisitionMs,
              arrivalMs - acquisitionMs <= 5_000,
              lastAcquisitionMs.map({ acquisitionMs > $0 }) ?? true,
              lastArrivalMs.map({ arrivalMs >= $0 }) ?? true else { return false }

        let interrupted = lastAcquisitionMs.map { acquisitionMs - $0 > 5_000 } ?? false
            || lastArrivalMs.map { arrivalMs - $0 > 5_000 } ?? false
        lastAcquisitionMs = acquisitionMs
        lastArrivalMs = arrivalMs
        if interrupted {
            lastDeliveredMs = -Double.infinity
            return false
        }
        guard acquisitionMs - lastDeliveredMs + 0.5 >= 1000 / max(1, fps) else { return false }
        lastDeliveredMs = acquisitionMs
        return true
    }
}

// MARK: - Capture Backend Abstraction (Real AVCaptureSession + Deterministic Test Mock)

public enum CameraBusError: Error, Equatable, Sendable {
    case noEligibleCamera(excludedCount: Int)
    case deviceUnavailable(uid: String)
    case configurationFailed(reason: String)
}

public protocol CameraCaptureBackend: AnyObject {
    var isRunning: Bool { get }
    var activeDeviceUID: String? { get }
    var currentFPS: Double { get }
    var activeSessionCount: Int { get }

    func availableDevices() -> [CameraDeviceDescriptor]
    func start(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void
    ) throws
    func startTimed(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double, Double) -> Void
    ) throws
    func setTargetFPS(_ fps: Double)
    func stopAndRelease()
}

public extension CameraCaptureBackend {
    func startTimed(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double, Double) -> Void
    ) throws {
        try start(device: device, config: config) { buffer, acquisitionMs in
            onFrame(buffer, acquisitionMs, ProcessInfo.processInfo.systemUptime * 1000)
        }
    }
}

/// Real macOS zero-copy `AVCaptureSession` backend (NV12 `420v`, drops late frames, releases device on stop).
public final class AVCaptureSessionBackend: NSObject, CameraCaptureBackend, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let sampleQueue = DispatchQueue(label: "trillion.camera-bus.sample-buffer", qos: .userInteractive)
    private var session: AVCaptureSession?
    private let sampleLock = NSLock()
    private var sampleOutput: AVCaptureOutput?
    private var onFrame: (@Sendable (CVPixelBuffer, Double, Double) -> Void)?
    private var timeline = CameraHostTimeline()
    private var lastFormat: CMFormatDescription?
    private var targetFPS: Double = 30.0
    private var wakeObserver: NSObjectProtocol?

    public private(set) var activeDeviceUID: String?
    public var currentFPS: Double { sampleLock.withLock { targetFPS } }
    public var isRunning: Bool { session?.isRunning ?? false }
    public var activeSessionCount: Int { session != nil ? 1 : 0 }

    public override init() {
        super.init()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sampleLock.withLock {
                self.timeline.rebase(afterMs: ProcessInfo.processInfo.systemUptime * 1000)
            }
        }
    }

    deinit {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    public func availableDevices() -> [CameraDeviceDescriptor] {
        CameraDeviceSelector.discoverSystemDevices()
    }

    public func start(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void
    ) throws {
        try startTimed(device: device, config: config) { buffer, acquisitionMs, _ in
            onFrame(buffer, acquisitionMs)
        }
    }

    public func startTimed(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double, Double) -> Void
    ) throws {
        stopAndRelease()
        guard let avDevice = AVCaptureDevice(uniqueID: device.uniqueID) else {
            throw CameraBusError.deviceUnavailable(uid: device.uniqueID)
        }
        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()
        if config.resolution.width <= 640 && config.resolution.height <= 480,
           captureSession.canSetSessionPreset(.vga640x480) {
            captureSession.sessionPreset = .vga640x480
        } else if captureSession.canSetSessionPreset(.medium) {
            captureSession.sessionPreset = .medium
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: avDevice)
        } catch {
            captureSession.commitConfiguration()
            throw CameraBusError.configurationFailed(reason: error.localizedDescription)
        }
        guard captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            throw CameraBusError.configurationFailed(reason: "cannot add camera input")
        }
        captureSession.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard captureSession.canAddOutput(output) else {
            captureSession.commitConfiguration()
            throw CameraBusError.configurationFailed(reason: "cannot add video data output")
        }
        captureSession.addOutput(output)
        captureSession.commitConfiguration()

        sampleLock.withLock {
            self.targetFPS = config.fpsActive
            self.onFrame = onFrame
            sampleOutput = output
            lastFormat = nil
            timeline.rebase(afterMs: ProcessInfo.processInfo.systemUptime * 1000)
            self.session = captureSession
        }
        activeDeviceUID = device.uniqueID
        captureSession.startRunning()
    }

    public func setTargetFPS(_ fps: Double) {
        sampleLock.withLock { targetFPS = max(1.0, fps) }
    }

    public func stopAndRelease() {
        let captureSession = sampleLock.withLock {
            sampleOutput = nil
            onFrame = nil
            defer { session = nil }
            return session
        }
        activeDeviceUID = nil
        guard let captureSession else { return }
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        captureSession.beginConfiguration()
        for input in captureSession.inputs {
            captureSession.removeInput(input)
        }
        for output in captureSession.outputs {
            if let videoOut = output as? AVCaptureVideoDataOutput {
                videoOut.setSampleBufferDelegate(nil, queue: nil)
            }
            captureSession.removeOutput(output)
        }
        captureSession.commitConfiguration()
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let arrivalMs = ProcessInfo.processInfo.systemUptime * 1000
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric, pts.value >= 0 else { return }
        sampleLock.lock()
        guard output === sampleOutput, let handler = onFrame, let captureClock = session?.synchronizationClock else {
            sampleLock.unlock()
            return
        }
        let hostPTS = CMSyncConvertTime(pts, from: captureClock, to: CMClockGetHostTimeClock())
        guard hostPTS.isNumeric, hostPTS.value >= 0 else {
            sampleLock.unlock()
            return
        }
        let acquisitionMs = CMTimeGetSeconds(hostPTS) * 1000
        if let lastFormat, !CMFormatDescriptionEqual(lastFormat, otherFormatDescription: format) {
            timeline.rebase()
        }
        lastFormat = format
        let accepted = timeline.accept(acquisitionMs: acquisitionMs, arrivalMs: arrivalMs, fps: targetFPS)
        sampleLock.unlock()
        if accepted { handler(pixelBuffer, acquisitionMs, arrivalMs) }
    }
}

// MARK: - Subscription Token & Single Shared Camera Bus

public struct CameraSubscriptionToken: Hashable, Sendable {
    public let id: UUID
    public let consumerId: String

    public init(id: UUID = UUID(), consumerId: String) {
        self.id = id
        self.consumerId = consumerId
    }
}

public struct CameraBusSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let activeSessionCount: Int
    public let activeDeviceUID: String?
    public let subscriberCount: Int
    public let activeModalities: Set<String>
    public let currentFPS: Double
    public let framesDelivered: UInt64
    public let isIdleMode: Bool
}

/// ONE shared camera bus per process.
/// Fan-outs zero-copy `CameraFramePacket` references to hands, eye gaze, blink, face, head, and lip consumers
/// through ONE `AVCaptureSession`, enforces DATA OBS/Sony exclusions, and releases the camera cleanly on 0 subscribers.
public final class SharedCameraBus: @unchecked Sendable {
    private struct Subscriber {
        let token: CameraSubscriptionToken
        let modalities: Set<String>
        let handler: @Sendable (CameraFramePacket) -> Void
    }

    private let stateQueue = DispatchQueue(label: "trillion.camera-bus.state", qos: .userInitiated)
    /// Single-threaded Metal-safe perception worker (matches paarth-r/jarvis pattern to prevent concurrent GPU races).
    public let perceptionQueue = DispatchQueue(label: "trillion.camera-bus.perception-metal-safe", qos: .userInteractive)

    private let backend: CameraCaptureBackend
    private var config: CameraBusConfig
    private var subscribers: [UUID: Subscriber] = [:]
    private var sequenceCounter: UInt64 = 0
    private var captureGeneration: UInt64 = 0
    private var lastActivityMs: Double = 0
    private var isIdleMode: Bool = false

    public init(
        config: CameraBusConfig = .default,
        backend: CameraCaptureBackend = AVCaptureSessionBackend()
    ) {
        self.config = config
        self.backend = backend
    }

    public func currentConfig() -> CameraBusConfig {
        stateQueue.sync { config }
    }

    public func snapshot() -> CameraBusSnapshot {
        stateQueue.sync {
            let mods = subscribers.values.reduce(into: Set<String>()) { $0.formUnion($1.modalities) }
            return CameraBusSnapshot(
                isRunning: backend.isRunning,
                activeSessionCount: backend.activeSessionCount,
                activeDeviceUID: backend.activeDeviceUID,
                subscriberCount: subscribers.count,
                activeModalities: mods,
                currentFPS: backend.currentFPS,
                framesDelivered: sequenceCounter,
                isIdleMode: isIdleMode
            )
        }
    }

    public func updateConfig(_ newConfig: CameraBusConfig) throws {
        try stateQueue.sync {
            let prevPreferred = config.preferredDeviceUID
            let prevExcludes = config.excludeDevicePatterns
            let formatChanged = config.resolution != newConfig.resolution || config.pixelFormat != newConfig.pixelFormat
            config = newConfig
            if backend.isRunning && (formatChanged || prevPreferred != newConfig.preferredDeviceUID || prevExcludes != newConfig.excludeDevicePatterns) {
                captureGeneration &+= 1
                backend.stopAndRelease()
                if !subscribers.isEmpty {
                    try startLocked()
                }
            }
        }
    }

    public func listEligibleDevices() -> [CameraDeviceDescriptor] {
        stateQueue.sync {
            CameraDeviceSelector.eligibleDevices(from: backend.availableDevices(), config: config)
        }
    }

    public func listAllDevicesWithSafety() -> [(device: CameraDeviceDescriptor, excluded: Bool)] {
        stateQueue.sync {
            backend.availableDevices().map { dev in
                (dev, CameraDeviceSelector.isExcluded(dev, patterns: config.excludeDevicePatterns))
            }
        }
    }

    /// Subscribe a consumer (e.g. `eye_gaze`, `hand_tracker`, `blink_fsm`, `silent_lip_reader`) to the ONE shared stream.
    /// Starts the camera automatically on 0 -> 1 subscriber; never opens a second `AVCaptureSession`.
    @discardableResult
    public func subscribe(
        consumerId: String,
        modalities: Set<String>,
        handler: @escaping @Sendable (CameraFramePacket) -> Void
    ) throws -> CameraSubscriptionToken {
        try stateQueue.sync {
            let token = CameraSubscriptionToken(consumerId: consumerId)
            subscribers[token.id] = Subscriber(token: token, modalities: modalities, handler: handler)
            isIdleMode = false
            lastActivityMs = ProcessInfo.processInfo.systemUptime * 1000
            if !backend.isRunning {
                do {
                    try startLocked()
                } catch {
                    subscribers.removeValue(forKey: token.id)
                    throw error
                }
            } else {
                backend.setTargetFPS(config.fpsActive)
            }
            return token
        }
    }

    /// Unsubscribe one consumer. When the last consumer unsubscribes and
    /// `stopCameraWhenZeroSubscribers == true`, stops & releases the camera immediately (green LED off).
    public func unsubscribe(_ token: CameraSubscriptionToken) {
        stateQueue.sync {
            subscribers.removeValue(forKey: token.id)
            if subscribers.isEmpty && config.stopCameraWhenZeroSubscribers {
                captureGeneration &+= 1
                backend.stopAndRelease()
                isIdleMode = false
            }
        }
    }

    /// Notify bus of visual/user activity (switches FPS back from `fpsIdle` to `fpsActive`).
    public func noteActivity(atMs nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000) {
        stateQueue.sync {
            lastActivityMs = nowMs
            if isIdleMode && backend.isRunning {
                isIdleMode = false
                backend.setTargetFPS(config.fpsActive)
            }
        }
    }

    /// Step idle FPS governor based on elapsed ms since last activity.
    public func evaluateIdleState(nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000) {
        stateQueue.sync {
            guard backend.isRunning, !subscribers.isEmpty else { return }
            if !isIdleMode && (nowMs - lastActivityMs) >= config.idleAfterMs {
                isIdleMode = true
                backend.setTargetFPS(config.fpsIdle)
            }
        }
    }

    /// Force-stop all subscribers and release camera immediately (e.g. kill switch or app quit).
    public func stopAll() {
        stateQueue.sync {
            subscribers.removeAll()
            captureGeneration &+= 1
            backend.stopAndRelease()
            isIdleMode = false
        }
    }

    private func startLocked() throws {
        let devices = backend.availableDevices()
        guard let chosen = CameraDeviceSelector.select(from: devices, config: config) else {
            let excludedCount = devices.filter { CameraDeviceSelector.isExcluded($0, patterns: config.excludeDevicePatterns) }.count
            throw CameraBusError.noEligibleCamera(excludedCount: excludedCount)
        }
        captureGeneration &+= 1
        let generation = captureGeneration
        try backend.startTimed(device: chosen, config: config) { [weak self] pixelBuffer, acquisitionMs, arrivalMs in
            guard let self else { return }
            let captured = CameraFramePacket(sequence: 0, timestampMs: acquisitionMs,
                                             deviceUID: chosen.uniqueID, pixelBuffer: pixelBuffer,
                                             arrivalMs: arrivalMs)
            // Camera stop waits for AVFoundation. Never synchronously wait on the queue that stops it.
            self.stateQueue.async {
                guard self.captureGeneration == generation, !self.subscribers.isEmpty else { return }
                self.sequenceCounter &+= 1
                let packet = CameraFramePacket(sequence: self.sequenceCounter, timestampMs: captured.acquisitionMs,
                                               deviceUID: captured.deviceUID, pixelBuffer: captured.pixelBuffer,
                                               arrivalMs: captured.arrivalMs)
                let pairs = self.subscribers.map { ($0.key, $0.value.handler) }
                self.perceptionQueue.async {
                    for (subID, handler) in pairs {
                        let stillLive = self.stateQueue.sync {
                            self.captureGeneration == generation && self.subscribers[subID] != nil
                        }
                        if stillLive { handler(packet) }
                    }
                }
            }
        }
    }
}
