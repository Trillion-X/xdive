import AppKit
import AVFoundation
import Combine
import CoreAudio
import CoreGraphics
import Foundation
import SharedCameraBus
import XdiveCore

/// Live 60 Hz Hardware-Speed Direct Plane runtime + Open-DATA Actuator & Dynamic Capability Registry (`capabilities.v1`).
///
/// - Evaluates ANY open-DATA `CompiledBinding` via `DirectPlaneMapper` (zero hardcoded feature/action pairs).
/// - Dispatches open-DATA `DirectPlaneAction`s through a dynamically registered `[String: ActuatorHandler]` table.
/// - Forwards active unbound signals to Fast Intelligence (`POST /v1/intentions`) for automatic reversible binding compilation.
/// - Dynamically assembles `capabilities: [CapabilityDescriptor]` from open registered providers + remote `/v1/capabilities`
///   so `LiveCapabilitiesStripView` renders 100% from DATA with ZERO hardcoded capability IDs or labels!
@MainActor
public final class DirectPlaneRuntime: ObservableObject {
    public static let shared = DirectPlaneRuntime()

    public typealias ActuatorHandler = @Sendable (DirectPlaneAction) throws -> Bool
    public typealias CapabilityProvider = @MainActor () -> [CapabilityDescriptor]
    public typealias CapabilityToggleHandler = @MainActor (_ capabilityID: String, _ wantOn: Bool) -> Void

    @Published public private(set) var directControlEnabled: Bool = true
    @Published public private(set) var bindings: [CompiledBinding] = CompiledBindingStore.shared.current.bindings
    @Published public private(set) var capabilities: [CapabilityDescriptor] = []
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
        var actuators: [String: ActuatorHandler] = [:]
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
        var lastUnboundReportByKey: [String: Double] = [:]
    }

    private let hot = HotBox()
    private var capabilityProviders: [(id: String, provide: CapabilityProvider)] = []
    private var remoteCapabilities: [CapabilityDescriptor] = []
    private var toggleHandlers: [String: CapabilityToggleHandler] = [:]
    private var lastPublishedCapabilityFingerprint: String = ""
    private var lastPublishedFramesBucket: Int = -1
    private var bindingObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var escMonitor: Any?
    private var wired = false

    private init() {
        refreshScreenBounds()
        registerDefaultOSActuators()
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
            Task { @MainActor [weak self] in
                self?.refreshScreenBounds()
                self?.refreshCapabilities()
            }
        }
    }

    // MARK: - Open-DATA Actuator Registration

    public func registerActuator(actionID: String, handler: @escaping ActuatorHandler) {
        hot.lock.lock()
        hot.actuators[actionID] = handler
        hot.lock.unlock()
    }

    /// Evaluates ANY discrete gesture/signal (`<modality>.<key>` or `<key>`) against active open-DATA `CompiledBinding`s
    /// and dispatches through the open `[String: ActuatorHandler]` table (zero hardcoded gesture-to-action switches).
    @discardableResult
    public func dispatchDiscreteSignal(modality: String, key: String, confidence: Double = 1.0) -> Bool {
        let activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let compoundKey = "\(modality).\(key)"
        hot.lock.lock()
        let enabled = hot.enabled
        let matched = hot.bindings.filter { binding in
            guard binding.enabled else { return false }
            if let filter = binding.windowBundleFilter, !filter.isEmpty,
               filter.caseInsensitiveCompare(activeBundleID ?? "") != .orderedSame {
                return false
            }
            return binding.sourceFeature == compoundKey || binding.sourceFeature == key
        }
        let actuators = hot.actuators
        hot.lock.unlock()
        guard enabled, !matched.isEmpty else { return false }

        var dispatched = false
        for binding in matched {
            guard let handler = actuators[binding.targetAction] else { continue }
            let action = DirectPlaneAction(
                actionID: binding.targetAction,
                phase: "fire",
                payload: .discrete(key),
                bindingID: binding.id,
                metadata: ["confidence": confidence]
            )
            if (try? handler(action)) == true {
                dispatched = true
            }
        }
        if dispatched {
            let nowMs = ProcessInfo.processInfo.systemUptime * 1000.0
            hot.lock.lock()
            hot.lastActMs = nowMs
            hot.lock.unlock()
        }
        return dispatched
    }

    private func registerDefaultOSActuators() {
        let poster = hot.poster
        registerActuator(actionID: "os.pointer_move") { action in
            guard case .vec2(let pt) = action.payload else { return false }
            if Self.isPointBlockedByPolicy(pt).blocked { return false }
            try poster.post(OSEvent(.mouseMove, x: pt.x, y: pt.y), to: .system)
            return true
        }
        registerActuator(actionID: "os.pointer_click_drag") { action in
            guard case .vec2(let pt) = action.payload else { return false }
            if action.phase != "up", Self.isPointBlockedByPolicy(pt).blocked { return false }
            switch action.phase {
            case "down":
                try poster.post(OSEvent(.mouseDown, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
            case "drag":
                try poster.post(OSEvent(.mouseDrag, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
            case "up":
                try poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: 1), to: .system)
            default:
                return false
            }
            return true
        }
        registerActuator(actionID: "os.click") { action in
            guard case .vec2(let pt) = action.payload else { return false }
            if Self.isPointBlockedByPolicy(pt).blocked { return false }
            let count = max(1, Int(action.metadata["count"] ?? 1))
            try poster.post(OSEvent(.mouseMove, x: pt.x, y: pt.y), to: .system)
            for n in 1...count {
                try poster.post(OSEvent(.mouseDown, x: pt.x, y: pt.y, button: .left, clickState: n), to: .system)
                try poster.post(OSEvent(.mouseUp, x: pt.x, y: pt.y, button: .left, clickState: n), to: .system)
            }
            return true
        }
    }

    // MARK: - Open-DATA Dynamic Capability Registry (`capabilities.v1`)

    public func registerCapabilityProvider(id: String, provide: @escaping CapabilityProvider) {
        if let idx = capabilityProviders.firstIndex(where: { $0.id == id }) {
            capabilityProviders[idx] = (id, provide)
        } else {
            capabilityProviders.append((id, provide))
        }
        refreshCapabilities()
    }

    public func registerToggleHandler(capabilityID: String, handler: @escaping CapabilityToggleHandler) {
        toggleHandlers[capabilityID] = handler
    }

    public func applyRemoteCapabilities(_ descriptors: [CapabilityDescriptor]) {
        remoteCapabilities = descriptors
        refreshCapabilities()
    }

    public func refreshCapabilities() {
        var local: [CapabilityDescriptor] = []
        var merged: [CapabilityDescriptor] = []
        var seen = Set<String>()
        for entry in capabilityProviders {
            for cap in entry.provide() where seen.insert(cap.id).inserted {
                local.append(cap)
                merged.append(cap)
            }
        }
        for cap in remoteCapabilities where seen.insert(cap.id).inserted {
            merged.append(cap)
        }
        capabilities = merged
        publishLocalCapabilitiesToDaemonIfChanged(local)
    }

    private func publishLocalCapabilitiesToDaemonIfChanged(_ local: [CapabilityDescriptor]) {
        guard !local.isEmpty else { return }
        let frames = VisionMultimodalTracker.shared.framesProcessed
        let framesBucket = Int(frames == 0 ? 0 : (frames < 10 ? 1 : (frames / 30) + 2))
        let fp = local.map { "\($0.id)|\($0.telemetryState.rawValue)|\($0.telemetryReason ?? "")|\($0.activeSourceLabel ?? "")" }.joined(separator: ";")
        guard fp != lastPublishedCapabilityFingerprint || framesBucket != lastPublishedFramesBucket else { return }
        lastPublishedCapabilityFingerprint = fp
        lastPublishedFramesBucket = framesBucket
        let snapshot = local
        let frameCount = frames
        Task.detached(priority: .utility) {
            guard let url = URL(string: "http://127.0.0.1:8765/v1/capabilities") else { return }
            for cap in snapshot {
                var descriptor: [String: Any] = [
                    "schema": "capabilities.v1",
                    "capability_id": cap.id,
                    "freedom": cap.freedom,
                    "kind": cap.kind,
                    "label": cap.label,
                    "device_id": cap.deviceID,
                    "signals_out": cap.signalsOut,
                    "signals_in": cap.signalsIn,
                    "telemetry_state": cap.telemetryState.rawValue,
                    "latency_class": cap.latencyClass,
                    "symbol": cap.symbol,
                    "tone": cap.tone,
                    "frames_processed": frameCount,
                ]
                if let reason = cap.telemetryReason, !reason.isEmpty {
                    descriptor["telemetry_reason"] = reason
                }
                if let src = cap.activeSourceLabel, !src.isEmpty {
                    descriptor["active_source_label"] = src
                }
                let payload: [String: Any] = [
                    "action": "upsert",
                    "capability_id": cap.id,
                    "descriptor": descriptor,
                ]
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.timeoutInterval = 1.5
                req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    public func toggleCapability(id: String) {
        guard let cap = capabilities.first(where: { $0.id == id }),
              let handler = toggleHandlers[id] else { return }
        handler(id, !cap.telemetryState.isOn)
        refreshCapabilities()
    }

    public var anyToggleableExpressionOn: Bool {
        capabilities.contains { $0.freedom == "expression" && $0.telemetryState.isOn && toggleHandlers[$0.id] != nil }
    }

    public func setAllExpressionCapabilitiesEnabled(_ enabled: Bool) {
        let targets = capabilities.filter { $0.freedom == "expression" && toggleHandlers[$0.id] != nil }
        for cap in targets {
            if enabled {
                if cap.telemetryState != .unavailable && !cap.telemetryState.isOn {
                    toggleHandlers[cap.id]?(cap.id, true)
                }
            } else if cap.telemetryState.isOn {
                toggleHandlers[cap.id]?(cap.id, false)
            }
        }
        refreshCapabilities()
    }

    // MARK: - Wiring & Emergency Stop

    public func wire(tracker: VisionMultimodalTracker = .shared) {
        guard !wired else { return }
        wired = true
        reloadBindings()
        refreshScreenBounds()

        tracker.onDynamicsFrame = { [weak self] frame in
            self?.handleDynamicsOnVisionQueue(frame)
        }
        refreshBindingsFromDaemon()
        refreshRemoteCapabilitiesFromDaemon()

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
        var releaseActions: [DirectPlaneAction] = []
        if !handsEnabled {
            releaseActions = hot.mapper.releaseHeldActionsIfNeeded()
            hot.mapper.reset()
        }
        let actuators = hot.actuators
        hot.lock.unlock()
        for act in releaseActions {
            _ = try? actuators[act.actionID]?(act)
        }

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
            let cameraAuth = AVCaptureDevice.authorizationStatus(for: .video)
            if (handsEnabled || faceEyesEnabled) && cameraAuth != .authorized {
                interruptReason = "Allow Camera in System Settings"
                handTelemetry = handsEnabled ? .interrupted : .available
                faceEyesTelemetry = faceEyesEnabled ? .interrupted : .available
            } else {
                interruptReason = nil
                handTelemetry = .available
                faceEyesTelemetry = .available
            }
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
        refreshCapabilities()
    }

    public func setDirectControlEnabled(_ enabled: Bool) {
        directControlEnabled = enabled
        hot.lock.lock()
        hot.enabled = enabled
        var releaseActions: [DirectPlaneAction] = []
        if !enabled {
            hot.stopGeneration &+= 1
            releaseActions = hot.mapper.releaseHeldActionsIfNeeded()
            hot.mapper.reset()
        }
        let actuators = hot.actuators
        hot.lock.unlock()
        for act in releaseActions {
            _ = try? actuators[act.actionID]?(act)
        }
        refreshCapabilities()
    }

    public func toggleBinding(id: String) {
        guard let existing = bindings.first(where: { $0.id == id }) else { return }
        let nextEnabled = !existing.enabled
        CompiledBindingStore.shared.setEnabled(id: id, enabled: nextEnabled)
        reloadBindings()
        Task.detached {
            guard let url = URL(string: "http://127.0.0.1:8765/v1/settings/compiled-bindings") else { return }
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
        refreshCapabilities()
    }

    public func emergencyStop() {
        directControlEnabled = false
        hot.lock.lock()
        hot.enabled = false
        hot.stopGeneration &+= 1
        let releaseActions = hot.mapper.releaseHeldActionsIfNeeded()
        hot.mapper.reset()
        let actuators = hot.actuators
        hot.lock.unlock()
        for act in releaseActions {
            _ = try? actuators[act.actionID]?(act)
        }
        interruptReason = "Stopped by Esc×2"
        if handTelemetry.isOn { handTelemetry = .enabled }
        if faceEyesTelemetry.isOn { faceEyesTelemetry = .enabled }
        refreshCapabilities()
    }

    private func refreshScreenBounds() {
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        let safeBounds = (bounds.width >= 100 && bounds.height >= 100)
            ? bounds
            : CGRect(x: 0, y: 0, width: 1440, height: 900)
        hot.lock.lock()
        hot.screenBounds = safeBounds
        hot.lock.unlock()
    }

    private nonisolated static func isPointBlockedByPolicy(_ point: CGPoint) -> (blocked: Bool, bundleID: String?) {
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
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

        let physicalMouse = CGEvent(source: nil)?.location
        let activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        hot.lock.lock()
        let canAct = hot.enabled && (hot.trackHands || hot.trackFace)
        let gen = hot.stopGeneration
        let trackHands = hot.trackHands
        let trackFace = hot.trackFace
        let bounds = hot.screenBounds
        let currentBindings = hot.bindings
        let actuators = hot.actuators
        if frame.hand != nil { hot.lastHandSeenMs = nowMs }
        if frame.face != nil { hot.lastFaceSeenMs = nowMs }

        var evaluation = DirectPlaneEvaluation(actions: [])
        if canAct {
            evaluation = hot.mapper.evaluate(
                frame,
                bindings: currentBindings,
                screenBounds: bounds,
                activeWindowBundleID: activeBundleID,
                currentPhysicalMouse: physicalMouse
            )
        }
        var unboundToReport: [String] = []
        for feature in evaluation.unboundActiveFeatures {
            let dedupKey = "\(activeBundleID ?? "*")|\(feature)"
            if let prev = hot.lastUnboundReportByKey[dedupKey], (nowMs - prev) < 2500.0 {
                continue
            }
            hot.lastUnboundReportByKey[dedupKey] = nowMs
            unboundToReport.append(feature)
        }
        hot.lock.unlock()

        if !unboundToReport.isEmpty {
            Self.forwardUnboundSignalsToFastIntelligence(
                features: unboundToReport,
                sourceID: frame.sourceID,
                activeBundleID: activeBundleID,
                timestampMs: nowMs
            )
        }

        // Dispatch open-DATA actions dynamically to registered actuators.
        var didPost = false
        var blockedByPolicy = false
        for action in evaluation.actions {
            hot.lock.lock()
            let stillValid = hot.enabled && hot.stopGeneration == gen
            hot.lock.unlock()
            guard stillValid else { break }

            guard let handler = actuators[action.actionID] else { continue }
            do {
                if try handler(action) {
                    didPost = true
                } else {
                    blockedByPolicy = true
                }
            } catch {
                // Never advance acting telemetry when actuator execution fails.
            }
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        hot.lock.lock()
        if didPost { hot.lastActMs = nowMs }
        let shouldPublishUI = (nowMs - hot.lastUITickMs) >= 66.0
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
            self.refreshCapabilities()
        }
    }

    /// Hydrates starter or user-saved `compiled-binding.v1` bindings from the live daemon (`GET /v1/settings/compiled-bindings`)
    /// when local bundle/disk bindings are empty, so Direct Plane is never silently unbound at startup.
    public func refreshBindingsFromDaemon() {
        Task.detached(priority: .utility) { [weak self] in
            guard let url = URL(string: "http://127.0.0.1:8765/v1/settings/compiled-bindings") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 2.0
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let doc = try? JSONDecoder().decode(CompiledBindingsDocument.self, from: data),
                  !doc.bindings.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.bindings.isEmpty {
                    CompiledBindingStore.shared.applyRemote(doc)
                    self.reloadBindings()
                }
            }
        }
    }

    /// Pulls any externally registered `capabilities.v1` descriptors from the live daemon (`GET /v1/capabilities`)
    /// so future plugins, devices, or sensors render automatically in `LiveCapabilitiesStripView` with zero Swift edits.
    public func refreshRemoteCapabilitiesFromDaemon() {
        Task.detached(priority: .utility) { [weak self] in
            guard let url = URL(string: "http://127.0.0.1:8765/v1/capabilities") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 1.5
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["capabilities"] as? [[String: Any]] else { return }
            let parsed: [CapabilityDescriptor] = rows.compactMap { row in
                guard let id = row["capability_id"] as? String, !id.isEmpty,
                      let freedom = row["freedom"] as? String,
                      let kind = row["kind"] as? String,
                      let label = row["label"] as? String else { return nil }
                let rawState = (row["telemetry_state"] as? String) ?? "available"
                let state = CapabilityTelemetryState(rawValue: rawState) ?? .available
                return CapabilityDescriptor(
                    id: id,
                    freedom: freedom,
                    kind: kind,
                    label: label,
                    symbol: (row["symbol"] as? String) ?? "sparkle",
                    tone: (row["tone"] as? String) ?? "slate",
                    signalsOut: (row["signals_out"] as? [String]) ?? [],
                    signalsIn: (row["signals_in"] as? [String]) ?? [],
                    telemetryState: state,
                    telemetryReason: row["telemetry_reason"] as? String,
                    latencyClass: (row["latency_class"] as? String) ?? "fast_intelligence",
                    activeSourceLabel: (row["active_source_label"] as? String) ?? (row["device_id"] as? String)
                )
            }
            await MainActor.run { [weak self] in
                self?.applyRemoteCapabilities(parsed)
            }
        }
    }

    private nonisolated static func forwardUnboundSignalsToFastIntelligence(
        features: [String],
        sourceID: String,
        activeBundleID: String?,
        timestampMs: Double
    ) {
        Task.detached(priority: .utility) {
            guard let url = URL(string: "http://127.0.0.1:8765/v1/intentions") else { return }
            let intentionID = "direct-plane:unbound"
            func postJSON(_ payload: [String: Any]) async {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.timeoutInterval = 1.5
                req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
                _ = try? await URLSession.shared.data(for: req)
            }
            await postJSON([
                "action": "upsert",
                "intention_id": intentionID,
                "context": [
                    "status": "evolving",
                    "locus": [
                        "bundle_id": activeBundleID ?? "",
                        "source_id": sourceID,
                    ],
                ],
            ])
            await postJSON([
                "action": "append_fragment",
                "intention_id": intentionID,
                "fragment": [
                    "id": "frag:\(UUID().uuidString)",
                    "capability_id": sourceID.isEmpty ? "direct-plane" : sourceID,
                    "modality": "unbound_direct_signal",
                    "at_ms": UInt64(max(0, timestampMs)),
                    "committed": false,
                    "features": features,
                    "text": "unbound_signals:\(features.joined(separator: ","))",
                ],
            ])
        }
    }

    public static func currentQuartzPointer() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    public static func connectedDisplaysSummary() -> (count: Int, label: String) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return (0, "No display") }
        if screens.count == 1 {
            return (1, screens[0].localizedName)
        }
        return (screens.count, "\(screens.count) displays")
    }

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
