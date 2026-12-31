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

    // All authorization changes, held-input accounting, and effect delivery share this lock.
    final class HotBox: @unchecked Sendable {
        struct Actuator {
            let onMain: Bool
            let handler: ActuatorHandler
            let cleanup: ActuatorHandler?
        }

        struct HeldDown {
            var action: DirectPlaneAction
            let handler: ActuatorHandler
        }

        let lock = NSLock()
        let mapper = DirectPlaneMapper()
        let clock: @Sendable () -> Double
        var actuators: [String: Actuator] = [:]
        var enabled = true
        private let keepMouseLock = NSLock()
        private var keepMouse = true
        var keepMouseEnforced: Bool {
            get { keepMouseLock.withLock { keepMouse } }
            set { keepMouseLock.withLock { keepMouse = newValue } }
        }
        var keepMouseReadGeneration: UInt64 = 0
        var inputMonitoringAvailable = false
        var physicalTakeover = false
        var trackHands = false
        var trackFace = false
        struct Display: Equatable {
            let id: CGDirectDisplayID
            let bounds: CGRect
            let backingScale: Double
        }

        var displays: [Display] = []
        var pendingFrame: (frame: DynamicsFrame, generation: UInt64, local: Bool)?
        var bindings: [CompiledBinding] = CompiledBindingStore.shared.current.bindings
        var leases: [String: CompiledLease] = [:]
        var leaseRound: UInt64?
        var leaseGeneration: UInt64 = 0
        weak var omniCapture: OmniCapture?
        var omniScope: OmniUnitClient.BindingScope?
        var omniPolicy: WindowPolicyDocument?
        var omniGrantRevision: UInt64 = 0

        var canProposeOmniLeases: Bool {
            enabled && !keepMouseEnforced && !physicalTakeover && inputMonitoringAvailable
        }
        var locallyRevoked: Set<String> = []
        var heldDowns: [String: HeldDown] = [:]
        var engagedLeases: Set<String> = []
        var awaitingFrameSinceMs: Double?
        var lastFrameMs: Double?
        var framePeriodMs: Double = 1000 / 30
        var sourceID: String?
        var lastUITickMs: Double = 0
        var lastHandSeenMs: Double = -.infinity
        var lastFaceSeenMs: Double = -.infinity
        var lastActMs: Double = -.infinity
        var lastRecognizeMs: Double = -.infinity
        var lastEscPressMs: Double = -.infinity
        var stopGeneration: UInt64 = 0
        var lastUnboundReportByKey: [String: Double] = [:]

        init(clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 }) {
            self.clock = clock
        }

        func releaseLocked(_ key: String) {
            guard var held = heldDowns.removeValue(forKey: key) else { return }
            held.action.phase = held.action.actionID == "overlay.ink_stroke" ? "cancel" : "up"
            held.action.metadata["cleanup"] = 1
            _ = try? held.handler(held.action)
        }

        func revokeLocked() {
            stopGeneration &+= 1
            omniScope = nil
            omniPolicy = nil
            locallyRevoked.formUnion(leases.keys)
            leases.removeAll()
            engagedLeases.removeAll()
            awaitingFrameSinceMs = nil
            pendingFrame = nil
            mapper.reset()
            for key in heldDowns.keys.sorted() { releaseLocked(key) }
        }

        func watchdogLocked(now: Double) {
            if let since = lastFrameMs ?? awaitingFrameSinceMs, now - since >= min(100, 2 * framePeriodMs) {
                revokeLocked()
                self.lastFrameMs = nil
                return
            }
            let expired = leases.values.filter { $0.expiresMs <= now }.map(\.leaseID)
            guard !expired.isEmpty else { return }
            stopGeneration &+= 1
            for key in expired {
                revokeLeaseLocked(key)
            }
        }

        func revokeLeaseLocked(_ key: String) {
            locallyRevoked.insert(key)
            leases.removeValue(forKey: key)
            engagedLeases.remove(key)
            mapper.discardEngagement(bindingID: key)
            releaseLocked(key)
        }

        func makeWatchdog() -> DispatchSourceTimer {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ai.xdive.direct-plane.watchdog", qos: .userInteractive))
            timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.watchdogLocked(now: self.clock()) }
            }
            return timer
        }

        func noteHardwareInput(tag: Int64, sourcePID: Int64, delta: CGPoint, button: Bool) {
            guard tag != Xdive.eventTag, sourcePID == 0,
                  button || hypot(delta.x, delta.y) >= 1 else { return }
            lock.withLock {
                guard !physicalTakeover || !leases.isEmpty || !heldDowns.isEmpty else { return }
                physicalTakeover = true
                revokeLocked()
            }
        }

        func applyLocked(_ snapshot: CompiledLeasesSnapshot) {
            let now = clock()
            guard snapshot.schema == CompiledLeasesSnapshot.schemaVersion,
                  leaseRound.map({ snapshot.round > $0 || (snapshot.round == $0 && snapshot.generation > leaseGeneration) })
                    ?? true else { return }
            watchdogLocked(now: now)
            let sameRound = snapshot.round == leaseRound
            if !sameRound {
                revokeLocked()
                locallyRevoked.removeAll()
            }
            leaseRound = snapshot.round
            leaseGeneration = snapshot.generation
            locallyRevoked.formIntersection(snapshot.leases.map(\.leaseID))
            stopGeneration &+= 1
            let valid = snapshot.leases.filter { lease in
                enabled && inputMonitoringAvailable && lease.round == snapshot.round
                    && lease.generation <= snapshot.generation && lease.expiresMs > now && lease.expiresMs - now <= 750
                    && !lease.basis.isEmpty && !lease.phases.isEmpty && !locallyRevoked.contains(lease.leaseID)
                    && !bindings.contains { $0.id == lease.leaseID }
                    && !(keepMouseEnforced && Self.movesMouse(lease.targetAction))
            }
            let next = valid.filter { lease in
                valid.lazy.filter { other in
                    other.leaseID == lease.leaseID || other.track == lease.track || other.resource == lease.resource
                        || (Self.movesMouse(lease.targetAction) && Self.movesMouse(other.targetAction))
                }.prefix(2).count == 1
            }
            let nextLeases = Dictionary(uniqueKeysWithValues: next.map { ($0.leaseID, $0) })
            // A renewal on newer evidence keeps an existing anchor. Replacement releases ownership first.
            for (key, old) in leases {
                guard let renewed = nextLeases[key], renewed.binding == old.binding,
                      renewed.actor == old.actor, renewed.track == old.track, renewed.surface == old.surface,
                      renewed.activityRef == old.activityRef, renewed.resource == old.resource,
                      renewed.grantRevision == old.grantRevision, renewed.phases == old.phases else {
                    releaseLocked(key)
                    engagedLeases.remove(key)
                    mapper.discardEngagement(bindingID: key)
                    continue
                }
            }
            leases = nextLeases
            if !leases.isEmpty, lastFrameMs == nil, awaitingFrameSinceMs == nil { awaitingFrameSinceMs = now }
        }

        static func movesMouse(_ actionID: String) -> Bool {
            actionID.hasPrefix("os.pointer_") || actionID.hasPrefix("pointer.") || actionID.hasPrefix("os.click")
        }

        /// The policy check can take time. Read the host clock again immediately before calling the actuator.
        @discardableResult
        func dispatchLocked(
            _ action: DirectPlaneAction, generation: UInt64, lease: CompiledLease?,
            frameMs: Double? = nil, policyAllows: () -> Bool
        ) -> Bool {
            guard enabled, stopGeneration == generation, let actuator = actuators[action.actionID],
                  !(keepMouseEnforced && Self.movesMouse(action.actionID)),
                  !Self.movesMouse(action.actionID) || inputMonitoringAvailable,
                  Self.validPayload(action.payload) else { return false }
            let isDown = action.phase == "down" || (action.phase == "begin" && action.actionID == "overlay.ink_stroke")
            let isUp = action.phase == "up" || action.phase == "end"
            let isBalancingRelease = isUp && heldDowns[action.bindingID]?.action.actionID == action.actionID
            if let lease {
                let wirePhase = action.actionID == "overlay.ink_stroke" && action.phase == "append" ? "move" : action.phase
                let phaseAllowed = action.phase.map(lease.phases.contains) == true
                    || wirePhase.map(lease.phases.contains) == true || isBalancingRelease
                guard inputMonitoringAvailable, leases[lease.leaseID] == lease,
                      action.bindingID == lease.leaseID, action.actionID == lease.targetAction,
                      phaseAllowed else { return false }
            } else if physicalTakeover, !isBalancingRelease, frameMs != nil || Self.movesMouse(action.actionID) {
                return false
            }

            if isDown && actuator.cleanup == nil { return false }
            if action.phase == "cancel", action.actionID == "overlay.ink_stroke" {
                releaseLocked(action.bindingID)
                return false
            }
            if isDown && (heldDowns[action.bindingID] != nil
                || Self.movesMouse(action.actionID) && heldDowns.values.contains { Self.movesMouse($0.action.actionID) }) { return false }
            if isUp || action.phase == "drag" || action.phase == "append" {
                guard heldDowns[action.bindingID]?.action.actionID == action.actionID else { return false }
            }
            guard policyAllows() else {
                releaseLocked(action.bindingID)
                return false
            }
            let now = clock()
            guard lease.map({ now < $0.expiresMs }) ?? true,
                  frameMs.map({ lastFrameMs == $0 && now >= $0 && now - $0 < min(100, framePeriodMs * 2) }) ?? true else {
                watchdogLocked(now: now)
                return false
            }
            if action.actionID == "os.click", action.phase == "commit" {
                guard heldDowns.values.allSatisfy({ !Self.movesMouse($0.action.actionID) }) else { return false }
                var down = action
                down.phase = "down"
                guard (try? actuator.handler(down)) == true else { return false }
                heldDowns[action.bindingID] = HeldDown(action: down, handler: actuator.cleanup ?? actuator.handler)
                var up = down
                up.phase = "up"
                heldDowns.removeValue(forKey: action.bindingID)
                _ = try? actuator.handler(up)
                lastActMs = clock()
                return true
            }
            if isUp {
                // Consume ownership even if the release cannot be delivered. Never replay a button-up.
                heldDowns.removeValue(forKey: action.bindingID)
            }
            guard (try? actuator.handler(action)) == true else { return false }
            if isDown || action.phase == "drag" || action.phase == "append" {
                heldDowns[action.bindingID] = HeldDown(action: action, handler: actuator.cleanup ?? actuator.handler)
            }
            lastActMs = clock()
            return true
        }

        private static func validPayload(_ payload: SignalValue) -> Bool {
            func valid(_ values: Double...) -> Bool { values.allSatisfy(\.isFinite) }
            switch payload {
            case .scalar(let x): return valid(x)
            case .vec2(let p): return valid(p.x, p.y)
            case .vec3(let x, let y, let z): return valid(x, y, z)
            case .boolean: return true
            case .impulse(let p, let v, let magnitude, let lead): return valid(p.x, p.y, v.dx, v.dy, magnitude, lead)
            case .path(let points): return points.count <= 1024 && points.allSatisfy { valid($0.x, $0.y) }
            case .discrete(let key): return key.utf8.count <= 4096
            case .stream(let id, let values): return id.utf8.count <= 4096 && values.count <= 1024 && values.allSatisfy(\.isFinite)
            }
        }
    }

    private let hot: HotBox
    private var capabilityProviders: [(id: String, provide: CapabilityProvider)] = []
    private var remoteCapabilities: [CapabilityDescriptor] = []
    private var toggleHandlers: [String: CapabilityToggleHandler] = [:]
    private var lastPublishedCapabilityFingerprint: String = ""
    private var lastPublishedFramesBucket: Int = -1
    private var capabilityPublishInFlight: Bool = false
    private var capabilityRetryTask: Task<Void, Never>?
    private var bindingObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var focusObserver: NSObjectProtocol?
    private var watchdog: DispatchSourceTimer?
    private var displayTick: DispatchSourceTimer?
    private var wired = false

    init(hot: HotBox) {
        self.hot = hot
    }

    private convenience init() {
        self.init(hot: HotBox())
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
        let hot = self.hot
        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { _ in
            hot.lock.withLock { hot.revokeLocked() }
        }
    }

    // MARK: - Open-DATA Actuator Registration

    /// The handler runs on the main actor under the final dispatch lock and must finish its effect synchronously.
    /// Cleanup, when supplied, can run on the watchdog or input thread. It must only release or cancel its own effect.
    public func registerActuator(actionID: String, cleanup: ActuatorHandler? = nil, handler: @escaping ActuatorHandler) {
        hot.lock.withLock {
            hot.actuators[actionID] = HotBox.Actuator(onMain: true, handler: handler, cleanup: cleanup)
        }
    }

    public nonisolated var keepMouseEnforced: Bool { hot.keepMouseEnforced }

    public func setKeepMouseEnforced(_ keepMouse: Bool) {
        hot.lock.withLock {
            hot.keepMouseReadGeneration &+= 1
            guard hot.keepMouseEnforced != keepMouse else { return }
            hot.keepMouseEnforced = keepMouse
            hot.revokeLocked()
        }
    }

    public func applyRemoteLeases(_ snapshot: CompiledLeasesSnapshot) {
        hot.lock.withLock { hot.applyLocked(snapshot) }
    }

    public func revokeRemoteLeases() {
        hot.lock.withLock { hot.revokeLocked() }
    }

    @discardableResult
    public func dispatchDiscreteSignal(modality: String, key: String, confidence: Double = 1.0) -> Bool {
        guard confidence.isFinite, (0...1).contains(confidence) else { return false }
        let compoundKey = "\(modality).\(key)"
        return hot.lock.withLock {
            var posted = false
            for binding in hot.bindings where binding.enabled &&
                (binding.sourceFeature == compoundKey || binding.sourceFeature == key) {
                let action = DirectPlaneAction(actionID: binding.targetAction, phase: "fire", payload: .discrete(key),
                                               bindingID: binding.id, metadata: ["confidence": confidence])
                let filter = binding.windowBundleFilter
                if hot.dispatchLocked(action, generation: hot.stopGeneration, lease: nil, policyAllows: {
                    Self.windowAllows(action, bundleFilter: filter)
                }) {
                    posted = true
                }
            }
            return posted
        }
    }

    private func registerDefaultOSActuators() {
        let poster = CGEventPoster()
        let move: ActuatorHandler = { action in
            guard case .vec2(let point) = action.payload, CGEventPoster.canPost else { return false }
            try poster.post(OSEvent(.mouseMove, x: point.x, y: point.y), to: .system)
            return true
        }
        let clickDrag: ActuatorHandler = { action in
            guard case .vec2(let point) = action.payload else { return false }
            switch action.phase {
            case "down":
                guard CGEventPoster.canPost else { return false }
                try poster.post(OSEvent(.mouseDown, x: point.x, y: point.y, button: .left, clickState: 1), to: .system)
            case "drag":
                guard CGEventPoster.canPost else { return false }
                try poster.post(OSEvent(.mouseDrag, x: point.x, y: point.y, button: .left, clickState: 1), to: .system)
            case "up":
                let clickState = action.metadata["cleanup"] == 1 ? 0 : 1
                try poster.post(OSEvent(.mouseUp, x: point.x, y: point.y, button: .left, clickState: clickState), to: .system)
            default:
                return false
            }
            return true
        }
        hot.lock.withLock {
            hot.actuators["os.pointer_move"] = HotBox.Actuator(onMain: false, handler: move, cleanup: nil)
            hot.actuators["os.pointer_click_drag"] = HotBox.Actuator(onMain: false, handler: clickDrag, cleanup: clickDrag)
            hot.actuators["os.click"] = HotBox.Actuator(onMain: false, handler: clickDrag, cleanup: clickDrag)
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
        publishLocalCapabilitiesToServiceIfChanged(local)
    }

    /// Clears the publish cache and forces an immediate republish of local capabilities to the service
    /// (e.g., right after service reconnect/startup).
    public func republishCapabilitiesToService() {
        lastPublishedCapabilityFingerprint = ""
        lastPublishedFramesBucket = -1
        refreshCapabilities()
    }

    private func publishLocalCapabilitiesToServiceIfChanged(_ local: [CapabilityDescriptor]) {
        guard !local.isEmpty, !capabilityPublishInFlight else { return }
        let frames = VisionMultimodalTracker.shared.framesProcessed
        let framesBucket = Int(frames == 0 ? 0 : (frames < 10 ? 1 : (frames / 30) + 2))
        let fp = local.map { "\($0.id)|\($0.telemetryState.rawValue)|\($0.telemetryReason ?? "")|\($0.activeSourceLabel ?? "")" }.joined(separator: ";")
        guard fp != lastPublishedCapabilityFingerprint || framesBucket != lastPublishedFramesBucket else { return }
        capabilityPublishInFlight = true
        capabilityRetryTask?.cancel()
        capabilityRetryTask = nil
        let snapshot = local
        let frameCount = frames
        Task.detached(priority: .utility) { [weak self] in
            guard let url = URL(string: "http://127.0.0.1:8765/v1/capabilities") else {
                await MainActor.run { self?.capabilityPublishInFlight = false }
                return
            }
            var allSucceeded = true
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
                do {
                    let (_, resp) = try await URLSession.shared.data(for: req)
                    guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        allSucceeded = false
                        break
                    }
                } catch {
                    allSucceeded = false
                    break
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.capabilityPublishInFlight = false
                if allSucceeded {
                    self.lastPublishedCapabilityFingerprint = fp
                    self.lastPublishedFramesBucket = framesBucket
                } else {
                    self.capabilityRetryTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        self?.refreshCapabilities()
                    }
                }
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

        let hot = self.hot
        tracker.onObservation = { packet, frame, local in
            let (capture, hands, face) = hot.lock.withLock {
                if hot.pendingFrame.map({ frame.timestampMs > $0.frame.timestampMs }) ?? true {
                    hot.pendingFrame = (frame, hot.stopGeneration, local)
                }
                return (hot.omniCapture, hot.trackHands, hot.trackFace)
            }
            guard local, let capture, hands || face else { return }
            var facts = frame
            if !hands { facts.hand = nil }
            if !face { facts.face = nil }
            // Full camera image is cleared for the local omni model only when face/eyes camera viewing is enabled;
            // a hands-only geometry session never forwards full face/room video frames.
            capture.camera(packet, dynamics: facts, cameraClearedForRecipient: face)
        }
        refreshBindingsFromService()
        refreshKeepMouseFromService()
        refreshRemoteCapabilitiesFromService()

        startWatchdog()
        startDisplayTick()
        startInputMonitor()
    }

    func attachOmniCapture(_ capture: OmniCapture) {
        hot.lock.withLock {
            hot.omniCapture?.close()
            hot.omniCapture = capture
        }
    }

    func submitOmniUnit(_ unit: OmniCapture.Unit, ownerToken: String, activity: String,
                        target: WindowPolicyTarget?, policy: WindowPolicyStore = .shared,
                        client: OmniUnitClient = .init(), isCurrent: () -> Bool) async throws -> OmniUnitClient.Receipt? {
        guard isCurrent(), policy.current == unit.policy else { return nil }
        let allowedTarget = target.flatMap { target in
            WindowPolicyEvaluator.evaluate(unit.policy, target: target, actorScope: "owner_ai").act == .allow
                ? target.windowID : nil
        }
        let context = hot.lock.withLock { () -> (UInt64, OmniUnitClient.BindingScope?)? in
            guard let round = hot.leaseRound else { return nil }
            guard hot.canProposeOmniLeases, let windowID = allowedTarget, unit.dynamics.hand != nil else {
                return (round, nil)
            }
            if let scope = hot.omniScope, hot.omniPolicy == unit.policy,
               scope.dynamics.activityRef == activity, scope.dynamics.track == unit.dynamics.sourceID,
               scope.dynamics.targetWindowID == windowID,
               scope.dynamics.surface == "display@\(unit.display.id)" {
                return (round, scope)
            }
            hot.omniGrantRevision &+= 1
            let scope = DynamicsFrame.LeaseScope(actor: "local", track: unit.dynamics.sourceID,
                activityRef: activity, surface: "display@\(unit.display.id)", grantRevision: hot.omniGrantRevision,
                targetWindowID: windowID)
            let binding = OmniUnitClient.BindingScope(dynamics: scope, sourceFeature: "hand.index_tip")
            hot.omniScope = binding
            hot.omniPolicy = unit.policy
            return (round, binding)
        }
        guard let (round, scope) = context else { return nil }
        let receipt = try await client.submit(unit.image, round: round, ownerToken: ownerToken,
                                              dynamics: unit.dynamics, target: target, ax: target == nil ? nil : unit.ax,
                                              bindingScope: scope, screenCaptureTime: unit.screenCaptureTime)
        // The POST returns a receipt. Leases are published over the session and
        // this authenticated readback covers either order of the two responses.
        if let scope, ["installed", "rest"].contains(receipt.lease.status),
           isCurrent(), policy.current == unit.policy {
            let snapshot = try await client.leaseSnapshot(ownerToken: ownerToken)
            if isCurrent(), policy.current == unit.policy {
                hot.lock.withLock {
                    guard hot.leaseRound == round, snapshot.round == round,
                          hot.omniScope == scope, hot.canProposeOmniLeases,
                          snapshot.generation >= (receipt.lease.generation ?? 0) else { return }
                    hot.applyLocked(snapshot)
                }
            }
        }
        return receipt
    }

    func submitOmniCapture(_ unit: OmniCapture.Unit, capture: OmniCapture, session: ClientSession) async {
        func current() -> Bool {
            hot.lock.withLock {
                hot.omniCapture === capture && (hot.trackHands || hot.trackFace)
                    && (hot.trackHands || unit.dynamics.hand == nil) && (hot.trackFace || unit.dynamics.face == nil)
            }
                && ClientSession.current === session && !session.stopped && session.brainVerified
                && session.connection.isOpen && session.capturer?.omniCapture === capture && session.capturer?.stopped == false
                && session.config.captureMode == .screen && session.config.targetApp == nil
                && VisionMultimodalTracker.shared.isRunning && ScreenConsent.isGiven && CGPreflightScreenCaptureAccess()
                && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        }
        guard current(), let ownerToken = session.config.ownerToken, let activity = session.sessionID else { return }
        let target: WindowPolicyTarget? = (CGEvent(source: nil)?.location).flatMap { point in
            guard unit.display.contains(point.x, point.y), let hit = Self.hit(at: point),
                  hit.target == unit.target else { return nil }
            return hit.target
        }
        _ = try? await submitOmniUnit(unit, ownerToken: ownerToken, activity: activity, target: target, isCurrent: current)
    }

    private func startWatchdog() {
        let timer = hot.makeWatchdog()
        watchdog = timer
        timer.resume()
    }

    private func startDisplayTick() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ai.xdive.direct-plane.display", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let observation = self.hot.lock.withLock {
                defer { self.hot.pendingFrame = nil }
                return self.hot.pendingFrame
            }
            if let (frame, generation, local) = observation {
                self.handleDynamicsOnDisplayTick(frame, capturedGeneration: generation, local: local)
            }
        }
        displayTick = timer
        timer.resume()
    }

    private func startInputMonitor() {
        let hot = self.hot
        let stopped: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.publishEmergencyStop() }
        }
        Thread.detachNewThread {
            let monitor = HardwareInputMonitor(hot: hot, stopped: stopped)
            monitor.run()
        }
    }

    public func syncPerceptionFlags(handsEnabled: Bool, faceEyesEnabled: Bool, trackerStatus: VisionTrackerStatus, sourceLabel: String) {
        refreshScreenBounds()
        let captureToReset = hot.lock.withLock { () -> OmniCapture? in
            let trackingChanged = hot.trackHands != handsEnabled || hot.trackFace != faceEyesEnabled
            if hot.trackHands && !handsEnabled || hot.trackFace && !faceEyesEnabled
                || (trackerStatus != .running && hot.lastFrameMs != nil) {
                hot.revokeLocked()
                hot.lastFrameMs = nil
            }
            hot.trackHands = handsEnabled
            hot.trackFace = faceEyesEnabled
            return trackingChanged || trackerStatus != .running ? hot.omniCapture : nil
        }
        captureToReset?.discardCameraEvidence()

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
        hot.lock.withLock {
            if !enabled || !hot.enabled || hot.physicalTakeover {
                hot.revokeLocked()
                hot.physicalTakeover = false
            }
            hot.enabled = enabled
        }
        directControlEnabled = enabled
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
        hot.lock.withLock {
            guard hot.bindings != latest else { return }
            hot.revokeLocked()
            hot.bindings = latest
        }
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
        hot.lock.withLock {
            hot.enabled = false
            hot.revokeLocked()
        }
        publishEmergencyStop()
    }

    /// Synchronously clears all in-memory leases and releases held downs on Stop or session disconnect from ANY thread.
    /// Pass `resetRound: true` on disconnect/reconnect so a restarted service's new round is never stranded.
    public nonisolated func revokeAllLeases(resetRound: Bool = false) {
        hot.lock.withLock {
            hot.revokeLocked()
            if resetRound {
                hot.leaseRound = nil
                hot.leaseGeneration = 0
                hot.locallyRevoked.removeAll()
            }
        }
        Task { @MainActor [weak self] in
            self?.refreshCapabilities()
        }
    }

    /// Returns true when any active binding or lease matches `modality.key` or `key` (even if policy/safety rejects dispatch).
    public func hasMatchingDiscreteSignal(modality: String, key: String) -> Bool {
        let compound = "\(modality).\(key)"
        return hot.lock.withLock {
            hot.bindings.contains { $0.enabled && ($0.sourceFeature == compound || $0.sourceFeature == key) }
                || hot.leases.values.contains { $0.sourceFeature == compound || $0.sourceFeature == key }
        }
    }

    /// Evaluates `WindowPolicyStore` directly at the exact screen coordinate `point`.
    public nonisolated static func windowPolicyAllowsPoint(_ point: CGPoint) -> Bool {
        guard let hit = Self.hit(at: point) else { return true }
        return WindowPolicyStore.shared.evaluate(target: hit.target, actorScope: "owner_ai").act != .block
    }

    private func publishEmergencyStop() {
        directControlEnabled = false
        interruptReason = "Stopped by Esc×2"
        if handTelemetry.isOn { handTelemetry = .enabled }
        if faceEyesTelemetry.isOn { faceEyesTelemetry = .enabled }
        refreshCapabilities()
    }

    private func refreshScreenBounds() {
        let displays = NSScreen.screens.compactMap { screen -> HotBox.Display? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { return nil }
            return HotBox.Display(id: id, bounds: CGDisplayBounds(id), backingScale: screen.backingScaleFactor)
        }
        hot.lock.withLock {
            if hot.displays != displays {
                hot.revokeLocked()
                hot.displays = displays
            }
        }
    }

    private struct Hit: Equatable {
        let id: UInt64
        let target: WindowPolicyTarget

        static func == (lhs: Hit, rhs: Hit) -> Bool {
            lhs.id == rhs.id && lhs.target.bundleID == rhs.target.bundleID
        }
    }

    private nonisolated static func hit(at point: CGPoint) -> Hit? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        for row in list {
            guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: bounds)?.contains(point) == true,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let id = row[kCGWindowNumber as String] as? UInt64 else { continue }
            let target = WindowPolicyTarget.forProcess(pid, appName: row[kCGWindowOwnerName as String] as? String,
                                                      windowTitle: row[kCGWindowName as String] as? String, windowID: id)
            return Hit(id: id, target: target)
        }
        return nil
    }

    private nonisolated static func windowAllows(
        _ action: DirectPlaneAction, bundleFilter: String?, expectedHit: Hit? = nil
    ) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication
        let hit: Hit?
        if case .vec2(let point) = action.payload {
            hit = Self.hit(at: point)
        } else {
            hit = nil
        }
        if let expectedHit, hit != expectedHit { return false }
        // A fresh OS click needs a concrete hit at its own coordinates.
        if ["down", "commit"].contains(action.phase ?? ""), HotBox.movesMouse(action.actionID), hit == nil { return false }
        guard let target = hit?.target ?? front.map({
            WindowPolicyTarget.forProcess($0.processIdentifier, appName: $0.localizedName)
        }) else { return false }
        if let bundleFilter, !bundleFilter.isEmpty,
           target.bundleID?.caseInsensitiveCompare(bundleFilter) != .orderedSame { return false }
        return WindowPolicyStore.shared.evaluate(target: target).act == .allow
    }

    private final class HardwareInputMonitor: @unchecked Sendable {
        let hot: HotBox
        let stopped: @Sendable () -> Void
        var tap: CFMachPort?

        init(hot: HotBox, stopped: @escaping @Sendable () -> Void) {
            self.hot = hot
            self.stopped = stopped
        }

        func run() {
            let events: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
            let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                              eventsOfInterest: mask, callback: { _, type, event, context in
                if let context { Unmanaged<HardwareInputMonitor>.fromOpaque(context).takeUnretainedValue().receive(type, event) }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
                let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
            self.tap = tap
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            hot.lock.withLock { hot.inputMonitoringAvailable = CGEvent.tapIsEnabled(tap: tap) }
            CFRunLoopRun()
            hot.lock.withLock {
                hot.inputMonitoringAvailable = false
                hot.revokeLocked()
            }
        }

        private func receive(_ type: CGEventType, _ event: CGEvent) {
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                hot.lock.withLock {
                    hot.inputMonitoringAvailable = false
                    hot.physicalTakeover = true
                    hot.revokeLocked()
                }
                if let tap, CGPreflightListenEventAccess() {
                    CGEvent.tapEnable(tap: tap, enable: true)
                    hot.lock.withLock { hot.inputMonitoringAvailable = CGEvent.tapIsEnabled(tap: tap) }
                }
                return
            }
            let tag = event.getIntegerValueField(.eventSourceUserData)
            let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
            if type == .keyDown {
                guard tag != Xdive.eventTag, pid == 0, event.getIntegerValueField(.keyboardEventKeycode) == 53,
                      event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
                let stop = hot.lock.withLock {
                    let now = hot.clock()
                    defer { hot.lastEscPressMs = now }
                    guard now - hot.lastEscPressMs <= 450, hot.enabled else { return false }
                    hot.enabled = false
                    hot.revokeLocked()
                    return true
                }
                if stop { stopped() }
                return
            }
            let delta = CGPoint(x: event.getDoubleValueField(.mouseEventDeltaX), y: event.getDoubleValueField(.mouseEventDeltaY))
            let button = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp].contains(type)
            hot.noteHardwareInput(tag: tag, sourcePID: pid, delta: delta, button: button)
        }
    }

    /// Consume the latest observation once. Ticks without new evidence produce no movement.
    private nonisolated func handleDynamicsOnDisplayTick(_ observation: DynamicsFrame, capturedGeneration: UInt64, local: Bool) {
        var frame = observation
        let startNs = DispatchTime.now().uptimeNanoseconds
        let nowMs = frame.timestampMs
        let physicalMouse = CGEvent(source: nil)?.location
        let activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        hot.lock.lock()
        let hostNow = hot.clock()
        hot.watchdogLocked(now: hostNow)
        guard capturedGeneration == hot.stopGeneration,
              nowMs.isFinite, nowMs >= 0, nowMs <= hostNow, hostNow - nowMs < 100,
              hot.lastFrameMs.map({ nowMs > $0 }) ?? true else {
            hot.lock.unlock()
            return
        }
        if let source = hot.sourceID, source != frame.sourceID {
            hot.revokeLocked()
            hot.lastFrameMs = nil
            hot.framePeriodMs = 1000 / 30
        }
        hot.sourceID = frame.sourceID
        if let previous = hot.lastFrameMs {
            let interval = nowMs - previous
            hot.framePeriodMs = 0.8 * hot.framePeriodMs + 0.2 * min(50, max(8, interval))
        }
        hot.lastFrameMs = nowMs
        hot.awaitingFrameSinceMs = nil
        let trackHands = hot.trackHands
        let trackFace = hot.trackFace
        let gen = hot.stopGeneration
        if frame.hand != nil { hot.lastHandSeenMs = nowMs }
        if frame.face != nil { hot.lastFaceSeenMs = nowMs }

        var evaluation = DirectPlaneEvaluation(actions: [])
        var matchingLeases: [String: CompiledLease] = [:]
        if local, trackHands, let scope = hot.omniScope, hot.canProposeOmniLeases, ScreenConsent.isGiven,
           hot.leases.values.contains(where: { $0.matches(scope.dynamics) }), scope.dynamics.track == frame.sourceID,
           hot.omniPolicy == WindowPolicyStore.shared.current,
           let physicalMouse, Self.hit(at: physicalMouse)?.id == scope.dynamics.targetWindowID {
            frame.leaseScope = scope.dynamics
        }
        if hot.enabled, trackHands || trackFace,
           let physicalMouse, let bounds = hot.displays.first(where: { $0.bounds.contains(physicalMouse) })?.bounds {
            let signals = frame.allSignals()
            matchingLeases = hot.leases.filter { _, lease in
                lease.matches(frame.leaseScope) && signals[lease.sourceFeature] != nil && frame.engaged
            }
            let explicit = hot.physicalTakeover ? [] : hot.bindings
            let explicitClaimsTrack = explicit.contains {
                $0.enabled && signals[$0.sourceFeature] != nil
                    && ($0.windowBundleFilter == nil || $0.windowBundleFilter == activeBundleID)
            }
            if explicitClaimsTrack { matchingLeases.removeAll() }
            let interrupted = hot.engagedLeases.subtracting(matchingLeases.keys)
            if !interrupted.isEmpty {
                for key in interrupted { hot.revokeLeaseLocked(key) }
            }
            hot.engagedLeases.formUnion(matchingLeases.keys)
            for key in hot.heldDowns.keys.sorted() where hot.leases[key] == nil {
                if !frame.engaged || !explicit.contains(where: { $0.id == key && signals[$0.sourceFeature] != nil }) {
                    hot.releaseLocked(key)
                }
            }
            let currentBindings = explicit + matchingLeases.values.sorted { $0.leaseID < $1.leaseID }.map(\.binding)
            evaluation = hot.mapper.evaluate(
                frame, bindings: currentBindings, screenBounds: bounds,
                activeWindowBundleID: activeBundleID, currentPhysicalMouse: physicalMouse,
                inferredLeaseIDs: Set(matchingLeases.keys)
            )
        }
        var unboundToReport: [String] = []
        for feature in hot.physicalTakeover ? [] : evaluation.unboundActiveFeatures {
            let dedupKey = "\(activeBundleID ?? "*")|\(feature)"
            if let prev = hot.lastUnboundReportByKey[dedupKey], nowMs - prev < 2500 { continue }
            hot.lastUnboundReportByKey[dedupKey] = nowMs
            unboundToReport.append(feature)
        }
        var blockedByPolicy = false
        for var action in evaluation.actions {
            let lease = matchingLeases[action.bindingID]
            let filter = lease?.windowBundleFilter
                ?? hot.bindings.first { $0.id == action.bindingID }?.windowBundleFilter
            if action.actionID == "overlay.ink_stroke", action.phase == "move" {
                action.phase = "append"
            }
            let omniScope = lease.flatMap { $0.matches(hot.omniScope?.dynamics) ? hot.omniScope : nil }
            let expectedHit: Hit?
            if case .vec2(let point) = action.payload,
               omniScope != nil || (HotBox.movesMouse(action.actionID) && ["down", "commit"].contains(action.phase ?? "")) {
                guard let target = Self.hit(at: point),
                      lease == nil || frame.leaseScope?.targetWindowID == target.id else {
                    if omniScope != nil, let lease { hot.revokeLeaseLocked(lease.leaseID) }
                    continue
                }
                expectedHit = target
            } else {
                expectedHit = nil
            }
            let scopeAllows = { [hot] in
                guard let omniScope else { return true }
                return hot.omniScope == omniScope && hot.canProposeOmniLeases && ScreenConsent.isGiven
                    && hot.omniPolicy == WindowPolicyStore.shared.current
            }
            if hot.actuators[action.actionID]?.onMain == true {
                let pending = action
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hot.lock.withLock {
                        _ = self.hot.dispatchLocked(pending, generation: gen, lease: lease, frameMs: nowMs) {
                            scopeAllows() && Self.windowAllows(pending, bundleFilter: filter, expectedHit: expectedHit)
                        }
                    }
                }
            } else {
                let posted = hot.dispatchLocked(action, generation: gen, lease: lease, frameMs: nowMs) {
                    scopeAllows() && Self.windowAllows(action, bundleFilter: filter, expectedHit: expectedHit)
                }
                if !posted, hot.actuators[action.actionID] != nil { blockedByPolicy = true }
            }
        }
        hot.lock.unlock()

        if !unboundToReport.isEmpty {
            Self.forwardUnboundSignalsToFastIntelligence(features: unboundToReport, sourceID: frame.sourceID,
                                                        activeBundleID: activeBundleID, timestampMs: nowMs)
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        hot.lock.lock()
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
            guard let self, self.hot.lock.withLock({ self.hot.stopGeneration == gen }) else { return }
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

    /// Refresh on connection and whenever the service reports a change to the owner's operating mode.
    public func refreshKeepMouseFromService() {
        let generation = hot.lock.withLock {
            hot.keepMouseReadGeneration &+= 1
            return hot.keepMouseReadGeneration
        }
        Task { @MainActor [weak self] in
            guard let self, let url = URL(string: "http://127.0.0.1:8765/v1/settings?key=keep_mouse") else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.5
            var keepMouse = true
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let setting = try? JSONDecoder().decode([String: JSONValue].self, from: data),
               let value = setting["value"]?.bool {
                keepMouse = value
            }
            self.hot.lock.withLock {
                guard self.hot.keepMouseReadGeneration == generation, self.hot.keepMouseEnforced != keepMouse else { return }
                self.hot.keepMouseEnforced = keepMouse
                self.hot.revokeLocked()
            }
        }
    }

    /// Hydrates user-saved `compiled-binding.v1` bindings from the live service (`GET /v1/settings/compiled-bindings`)
    /// when local bundle/disk bindings are empty, so Direct Plane is never silently unbound at startup.
    public func refreshBindingsFromService() {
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

    /// Pulls any externally registered `capabilities.v1` descriptors from the live service (`GET /v1/capabilities`)
    /// so future plugins, devices, or sensors render automatically in `LiveCapabilitiesStripView` with zero Swift edits.
    public func refreshRemoteCapabilitiesFromService() {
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
