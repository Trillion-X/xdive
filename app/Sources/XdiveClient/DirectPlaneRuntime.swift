import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreGraphics
import Foundation
import SharedCameraBus
import XdiveCore

/// Live 60 Hz Hardware-Speed Direct Plane runtime + Dynamic `capabilities.v1` telemetry hub.
///
/// - Executes active `CompiledBinding` rules directly from `VisionMultimodalTracker`'s `.userInteractive` queue
///   into macOS `CGEvent`s (zero LLM in the loop, zero main-thread lag).
/// - Accepts frames from ANY discovered `xdive.visual-source.v1` / `SharedCameraBus` visual source
///   (Mac built-in camera, Continuity iPhone/iPad, external/room cameras per `camera-bus.json`).
/// - Wrapped unconditionally by `WindowPolicyStore`, physical-mouse yield (`600 ms`), and instant `Esc×2` stop.
/// - Publishes honest 7-state runtime telemetry (`Unavailable | Available | Enabled | Tracking | Recognizing | Acting | Interrupted`)
///   with ZERO fake decorative motion when idle.
@MainActor
public final class DirectPlaneRuntime: ObservableObject {
    public static let shared = DirectPlaneRuntime()

    @Published public private(set) var directControlEnabled: Bool = true
    @Published public private(set) var bindings: [CompiledBinding] = CompiledBindingStore.shared.current.bindings
    @Published public private(set) var handTelemetry: CapabilityTelemetryState = .available
    @Published public private(set) var faceEyesTelemetry: CapabilityTelemetryState = .available
    @Published public private(set) var handOffset: CGPoint = .zero
    @Published public private(set) var headOffset: CGPoint = .zero
    @Published public private(set) var lastLatencyMs: Double = 0
    @Published public private(set) var activeSourceLabel: String = ""
    @Published public private(set) var interruptReason: String?

    private final class HotBox: @unchecked Sendable {
        let lock = NSLock()
        let mapper = DirectPlaneMapper()
        let poster = CGEventPoster()
        var enabled: Bool = true
        var trackHands: Bool = false
        var trackFace: Bool = false
        var screenBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
        var bindings: [CompiledBinding] = CompiledBindingStore.shared.current.bindings
        var lastUITickMs: Double = 0
        var lastHandSeenMs: Double = 0
        var lastFaceSeenMs: Double = 0
        var lastActMs: Double = 0
        var lastRecognizeMs: Double = 0
        var lastEscPressMs: Double = 0
        var stopGeneration: UInt64 = 0
    }

    private let hot = HotBox()
    private var bindingObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var escMonitor: Any?
    private var wired = false

    private init() {
        refreshScreenBounds()
        bindingObserver = NotificationCenter.default.addObserver(
            forName: CompiledBindingStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reloadBindings() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshScreenBounds() }
        }
    }

    /// Connects the 60 Hz hardware-speed pipeline to `VisionMultimodalTracker.shared` and installs global `Esc×2` stop.
    public func wire(tracker: VisionMultimodalTracker = .shared) {
        guard !wired else { return }
        wired = true
        reloadBindings()
        refreshScreenBounds()

        tracker.onDynamicsFrame = { [weak self] frame in
            self?.handleDynamicsOnVisionQueue(frame)
        }

        // Hardware-level Esc×2 emergency stop across any active app.
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            let nowMs = ProcessInfo.processInfo.systemUptime * 1000.0
            guard let self else { return }
            self.hot.lock.lock()
            let isDouble = (nowMs - self.hot.lastEscPressMs) <= 450.0
            self.hot.lastEscPressMs = nowMs
            let wasEnabled = self.hot.enabled && (self.hot.trackHands || self.hot.trackFace)
            self.hot.lock.unlock()
            if isDouble && wasEnabled {
                Task { @MainActor [weak self] in
                    self?.emergencyStop()
                }
            }
        }
    }

    public func syncPerceptionFlags(handsEnabled: Bool, faceEyesEnabled: Bool, trackerStatus: VisionTrackerStatus, sourceLabel: String) {
        refreshScreenBounds()
        hot.lock.lock()
        hot.trackHands = handsEnabled
        hot.trackFace = faceEyesEnabled
        if !handsEnabled { hot.mapper.reset() }
        hot.lock.unlock()

        activeSourceLabel = sourceLabel
        switch trackerStatus {
        case .permissionDenied:
            interruptReason = "Allow Camera in System Settings"
            handTelemetry = handsEnabled ? .interrupted : .available
            faceEyesTelemetry = faceEyesEnabled ? .interrupted : .available
        case .noEligibleCamera:
            interruptReason = "No camera available"
            handTelemetry = .unavailable
            faceEyesTelemetry = .unavailable
        case .error(let msg):
            interruptReason = msg
            handTelemetry = handsEnabled ? .interrupted : .available
            faceEyesTelemetry = faceEyesEnabled ? .interrupted : .available
        case .idle:
            interruptReason = nil
            handTelemetry = handsEnabled ? .enabled : .available
            faceEyesTelemetry = faceEyesEnabled ? .enabled : .available
            handOffset = .zero
            headOffset = .zero
        case .running:
            interruptReason = nil
            if !handsEnabled {
                handTelemetry = .available
                handOffset = .zero
            } else if handTelemetry == .available || handTelemetry == .interrupted || handTelemetry == .unavailable {
                handTelemetry = .enabled
            }
            if !faceEyesEnabled {
                faceEyesTelemetry = .available
                headOffset = .zero
            } else if faceEyesTelemetry == .available || faceEyesTelemetry == .interrupted || faceEyesTelemetry == .unavailable {
                faceEyesTelemetry = .enabled
            }
        }
    }

    public func setDirectControlEnabled(_ enabled: Bool) {
        directControlEnabled = enabled
        hot.lock.lock()
        hot.enabled = enabled
        var releaseCmd: DirectPlaneCommand?
        if !enabled {
            hot.stopGeneration &+= 1
            releaseCmd = hot.mapper.releaseHeldMouseIfNeeded()
            hot.mapper.reset()
        }
        hot.lock.unlock()
        if case .mouseUp(let pt)? = releaseCmd {
            try? hot.poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
        }
    }

    public func toggleBinding(id: String) {
        guard let existing = bindings.first(where: { $0.id == id }) else { return }
        let nextEnabled = !existing.enabled
        CompiledBindingStore.shared.setEnabled(id: id, enabled: nextEnabled)
        reloadBindings()
        // Mirror to daemon HTTP so every connected peer/session receives `compiled_bindings.updated`.
        Task.detached {
            guard let url = URL(string: "http://127.0.0.1:8766/v1/settings/compiled-bindings") else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 1.5
            let body: [String: Any] = ["action": "set_enabled", "id": id, "enabled": nextEnabled]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    public func reloadBindings() {
        let latest = CompiledBindingStore.shared.current.bindings
        bindings = latest
        hot.lock.lock()
        hot.bindings = latest
        hot.lock.unlock()
    }

    public func noteGestureRecognized(modality: String) {
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000.0
        hot.lock.lock()
        hot.lastRecognizeMs = nowMs
        hot.lock.unlock()
        if modality == "hand_gesture" {
            handTelemetry = .recognizing
        } else if modality == "eye" || modality == "head" {
            faceEyesTelemetry = .recognizing
        }
    }

    public func emergencyStop() {
        directControlEnabled = false
        hot.lock.lock()
        hot.enabled = false
        hot.stopGeneration &+= 1
        let releaseCmd = hot.mapper.releaseHeldMouseIfNeeded()
        hot.mapper.reset()
        hot.lock.unlock()
        if case .mouseUp(let pt)? = releaseCmd {
            try? hot.poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
        }
        interruptReason = "Stopped by Esc×2"
        if handTelemetry.isOn { handTelemetry = .enabled }
        if faceEyesTelemetry.isOn { faceEyesTelemetry = .enabled }
    }

    private func refreshScreenBounds() {
        // Quartz global bounds of the primary display (origin top-left).
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        let safeBounds = (bounds.width >= 100 && bounds.height >= 100)
            ? bounds
            : CGRect(x: 0, y: 0, width: 1440, height: 900)
        hot.lock.lock()
        hot.screenBounds = safeBounds
        hot.lock.unlock()
    }

    /// Evaluates generic `WindowPolicyStore` at `point` so blocked apps/windows (e.g. password managers) never receive Direct Plane input.
    private nonisolated static func isPointBlockedByPolicy(_ point: CGPoint) -> (blocked: Bool, bundleID: String?) {
        let front = NSWorkspace.shared.frontmostApplication
        let frontBundle = front?.bundleIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for row in list {
            guard let boundsDict = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDict),
                  frame.contains(point),
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t else { continue }
            let appName = row[kCGWindowOwnerName as String] as? String
            let title = row[kCGWindowName as String] as? String
            let wid = (row[kCGWindowNumber as String] as? UInt64)
            let target = WindowPolicyTarget.forProcess(pid, appName: appName, windowTitle: title, windowID: wid)
            let decision = WindowPolicyStore.shared.evaluate(target: target, actorScope: "owner_ai")
            return (decision.act == .block, target.bundleID ?? frontBundle)
        }
        return (false, frontBundle)
    }

    /// Runs directly on `VisionMultimodalTracker.visionQueue` (hardware speed, zero main-thread lag, zero LLM).
    private nonisolated func handleDynamicsOnVisionQueue(_ frame: DynamicsFrame) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let nowMs = frame.timestampMs

        // Read current physical Quartz mouse location without hopping to MainActor.
        let physicalMouse = CGEvent(source: nil)?.location
        let activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        hot.lock.lock()
        let canAct = hot.enabled && hot.trackHands
        let gen = hot.stopGeneration
        let trackHands = hot.trackHands
        let trackFace = hot.trackFace
        let bounds = hot.screenBounds
        let currentBindings = hot.bindings
        if frame.hand != nil { hot.lastHandSeenMs = nowMs }
        if frame.face != nil { hot.lastFaceSeenMs = nowMs }

        var commands: [DirectPlaneCommand] = []
        if canAct {
            commands = hot.mapper.ingest(
                frame,
                bindings: currentBindings,
                screenBounds: bounds,
                activeWindowBundleID: activeBundleID,
                currentPhysicalMouse: physicalMouse
            )
        }
        hot.lock.unlock()

        // Post CGEvent commands immediately at hardware rate, enforcing stopGeneration + WindowPolicyStore.
        var didPost = false
        var blockedByPolicy = false
        for cmd in commands {
            hot.lock.lock()
            let stillValid = hot.enabled && hot.stopGeneration == gen
            hot.lock.unlock()
            guard stillValid else { break }

            let targetPoint: CGPoint
            switch cmd {
            case .movePointer(let pt), .mouseDown(let pt), .mouseDrag(let pt), .mouseUp(let pt), .click(let pt, _):
                targetPoint = pt
            }
            if case .mouseUp = cmd {
                // Always allow mouseUp so a button is never stuck down.
            } else if Self.isPointBlockedByPolicy(targetPoint).blocked {
                blockedByPolicy = true
                continue
            }

            do {
                switch cmd {
                case .movePointer(let pt):
                    try hot.poster.post(OSEvent(.mouseMove, x: pt.x, y: pt.y), to: .system)
                case .mouseDown(let pt):
                    try hot.poster.post(OSEvent(.mouseDown, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
                case .mouseDrag(let pt):
                    try hot.poster.post(OSEvent(.mouseDrag, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
                case .mouseUp(let pt):
                    try hot.poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
                case .click(let pt, let count):
                    try hot.poster.post(OSEvent(.mouseMove, x: pt.x, y: pt.y), to: .system)
                    for n in 1...max(1, count) {
                        try hot.poster.post(OSEvent(.mouseDown, x: pt.x, y: pt.y, button: .left, clickState: n), to: .system)
                        try hot.poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: n), to: .system)
                    }
                }
                didPost = true
            } catch {
                // Do NOT advance acting telemetry when posting fails.
            }
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        hot.lock.lock()
        if didPost { hot.lastActMs = nowMs }
        let shouldPublishUI = (nowMs - hot.lastUITickMs) >= 66.0 // ~15 Hz calm UI telemetry update
        if shouldPublishUI { hot.lastUITickMs = nowMs }
        let lastHandSeen = hot.lastHandSeenMs
        let lastFaceSeen = hot.lastFaceSeenMs
        let lastAct = hot.lastActMs
        let lastRec = hot.lastRecognizeMs
        hot.lock.unlock()
        guard shouldPublishUI else { return }

        let nextHandState: CapabilityTelemetryState = {
            guard trackHands else { return .available }
            if blockedByPolicy { return .interrupted }
            if (nowMs - lastAct) <= 350.0 { return .acting }
            if (nowMs - lastRec) <= 450.0 { return .recognizing }
            if (nowMs - lastHandSeen) <= 450.0 { return .tracking }
            return .enabled
        }()

        let nextFaceState: CapabilityTelemetryState = {
            guard trackFace else { return .available }
            if (nowMs - lastFaceSeen) <= 500.0 { return .tracking }
            return .enabled
        }()

        let nextHandOffset: CGPoint = {
            guard let hand = frame.hand, nextHandState.allowsLiveMotion else { return .zero }
            let dx = max(-1.0, min(1.0, (0.5 - Double(hand.indexTip.x)) * 2.0))
            let dy = max(-1.0, min(1.0, (0.5 - Double(hand.indexTip.y)) * 2.0))
            return CGPoint(x: dx, y: dy)
        }()

        let nextHeadOffset: CGPoint = {
            guard let face = frame.face, nextFaceState.allowsLiveMotion else { return .zero }
            let dx = max(-1.0, min(1.0, face.headYawRad * 2.0))
            let dy = max(-1.0, min(1.0, face.headPitchRad * 2.0))
            return CGPoint(x: dx, y: dy)
        }()

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastLatencyMs = elapsedMs
            if self.handTelemetry != .interrupted && self.handTelemetry != .unavailable {
                self.handTelemetry = nextHandState
            }
            if self.faceEyesTelemetry != .interrupted && self.faceEyesTelemetry != .unavailable {
                self.faceEyesTelemetry = nextFaceState
            }
            self.handOffset = nextHandOffset
            self.headOffset = nextHeadOffset
        }
    }

    /// Current Quartz pointer location (used as instant fallback when gaze is not calibrated).
    public static func currentQuartzPointer() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    /// Dynamic hardware-discovered display/projector names for Freedom of Perception.
    public static func connectedDisplaysSummary() -> (count: Int, label: String) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return (0, "No display") }
        if screens.count == 1 {
            return (1, screens[0].localizedName)
        }
        return (screens.count, "\(screens.count) displays")
    }

    /// Dynamic current macOS default audio output name for Freedom of Perception.
    public static func defaultAudioOutputName() -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return "Speakers" }
        var nameRef: CFString?
        var nameSize = UInt32(MemoryLayout<CFString?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let got = withUnsafeMutablePointer(to: &nameRef) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
        }
        guard got == noErr, let name = nameRef as String?, !name.isEmpty else { return "Speakers" }
        return name
    }
}
