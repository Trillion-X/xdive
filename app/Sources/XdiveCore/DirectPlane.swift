import CoreGraphics
import Foundation

// MARK: - 7 Honest Live Telemetry States (ZERO decorative fake motion)

/// Honest runtime telemetry state for any discovered capability (Expression, Perception, Action, Participation).
/// UI tiles MUST stay completely still in `.enabled` and animate ONLY in `.tracking`, `.recognizing`, or `.acting`.
public enum CapabilityTelemetryState: String, Codable, Sendable, CaseIterable, Equatable {
    case unavailable
    case available
    case enabled
    case tracking
    case recognizing
    case acting
    case interrupted

    public var label: String {
        switch self {
        case .unavailable: return "Unavailable"
        case .available: return "Off"
        case .enabled: return "Ready"
        case .tracking: return "Tracking"
        case .recognizing: return "Recognizing"
        case .acting: return "Acting"
        case .interrupted: return "Interrupted"
        }
    }

    public var isOn: Bool {
        switch self {
        case .enabled, .tracking, .recognizing, .acting: return true
        case .unavailable, .available, .interrupted: return false
        }
    }

    public var allowsLiveMotion: Bool {
        switch self {
        case .tracking, .recognizing, .acting: return true
        case .unavailable, .available, .enabled, .interrupted: return false
        }
    }
}

// MARK: - Dynamic Open-DATA Capability Descriptor (`capabilities.v1`)

/// Open-DATA capability descriptor covering all 4 Freedoms (`expression`, `perception`, `action`, `participation`).
/// Zero closed 7-sense enums: any current or future sensor, visual source, output, or device registers dynamically.
public struct CapabilityDescriptor: Codable, Equatable, Sendable, Identifiable {
    public static let schemaVersion = "capabilities.v1"

    public var id: String
    /// Open string: "expression" | "perception" | "action" | "participation"
    public var freedom: String
    /// Open string describing capability kind (never a closed enum).
    public var kind: String
    public var label: String
    public var symbol: String
    public var tone: String
    public var inactiveSymbolTone: String?
    public var deviceID: String
    public var signalsOut: [String]
    public var signalsIn: [String]
    public var telemetryState: CapabilityTelemetryState
    public var telemetryReason: String?
    /// "hardware_direct" | "fast_intelligence"
    public var latencyClass: String
    public var activeSourceLabel: String?
    /// Optional real live normalized telemetry offsets (-1...1) for honest live micro-motion ONLY when tracking/acting.
    public var liveOffsetX: Double?
    public var liveOffsetY: Double?
    public var liveLevel: Double?
    /// True when this capability supports live visual-source / compiled-binding inspection in UI.
    public var supportsBindingsInspector: Bool

    public init(
        id: String,
        freedom: String,
        kind: String,
        label: String,
        symbol: String,
        tone: String = "cobalt",
        inactiveSymbolTone: String? = nil,
        deviceID: String = "this-mac",
        signalsOut: [String] = [],
        signalsIn: [String] = [],
        telemetryState: CapabilityTelemetryState = .available,
        telemetryReason: String? = nil,
        latencyClass: String = "hardware_direct",
        activeSourceLabel: String? = nil,
        liveOffsetX: Double? = nil,
        liveOffsetY: Double? = nil,
        liveLevel: Double? = nil,
        supportsBindingsInspector: Bool = false
    ) {
        self.id = id
        self.freedom = freedom
        self.kind = kind
        self.label = label
        self.symbol = symbol
        self.tone = tone
        self.inactiveSymbolTone = inactiveSymbolTone
        self.deviceID = deviceID
        self.signalsOut = signalsOut
        self.signalsIn = signalsIn
        self.telemetryState = telemetryState
        self.telemetryReason = telemetryReason
        self.latencyClass = latencyClass
        self.activeSourceLabel = activeSourceLabel
        self.liveOffsetX = liveOffsetX
        self.liveOffsetY = liveOffsetY
        self.liveLevel = liveLevel
        self.supportsBindingsInspector = supportsBindingsInspector
    }
}

// MARK: - Domain-Agnostic 60-120 Hz Sensor Dynamics & Open Signal Value Bag

/// Open-DATA continuous or discrete signal value emitted by ANY current or future sensor, gesture, or input stream.
public enum SignalValue: Equatable, Sendable {
    case scalar(Double)
    case vec2(CGPoint)
    case vec3(Double, Double, Double)
    case boolean(Bool)
    case impulse(origin: CGPoint, vector: CGVector, magnitude: Double, leadMs: Double = 0)
    case path([CGPoint])
    case discrete(String)
    case stream(id: String, values: [Double])
}

public struct HandDynamics: Equatable, Sendable {
    /// Vision normalized coordinates (origin bottom-left, 0...1).
    public var indexTip: CGPoint
    public var thumbTip: CGPoint
    public var wrist: CGPoint
    /// Normalized velocity (units per second).
    public var velocity: CGPoint
    public var pinchDistance: Double
    public var isPinching: Bool
    public var extendedFingers: Int
    public var wristAngleRad: Double

    public init(
        indexTip: CGPoint,
        thumbTip: CGPoint,
        wrist: CGPoint,
        velocity: CGPoint = .zero,
        pinchDistance: Double,
        isPinching: Bool,
        extendedFingers: Int = 1,
        wristAngleRad: Double = 0
    ) {
        self.indexTip = indexTip
        self.thumbTip = thumbTip
        self.wrist = wrist
        self.velocity = velocity
        self.pinchDistance = pinchDistance
        self.isPinching = isPinching
        self.extendedFingers = extendedFingers
        self.wristAngleRad = wristAngleRad
    }
}

public struct FaceDynamics: Equatable, Sendable {
    public var gazeScreenPoint: CGPoint?
    public var leftEAR: Double
    public var rightEAR: Double
    public var headYawRad: Double
    public var headPitchRad: Double
    public var blinkLevel: Double

    public init(
        gazeScreenPoint: CGPoint? = nil,
        leftEAR: Double = 0.3,
        rightEAR: Double = 0.3,
        headYawRad: Double = 0,
        headPitchRad: Double = 0,
        blinkLevel: Double = 0
    ) {
        self.gazeScreenPoint = gazeScreenPoint
        self.leftEAR = leftEAR
        self.rightEAR = rightEAR
        self.headYawRad = headYawRad
        self.headPitchRad = headPitchRad
        self.blinkLevel = blinkLevel
    }
}

public struct DynamicsFrame: Equatable, Sendable {
    public var sourceID: String
    public var timestampMs: Double
    public var hand: HandDynamics?
    public var face: FaceDynamics?
    /// Arbitrary open-DATA signals from custom gestures, GesturePool, IMUs, MIDI, wearables, or future sensors.
    public var customSignals: [String: SignalValue]

    public init(
        sourceID: String,
        timestampMs: Double,
        hand: HandDynamics? = nil,
        face: FaceDynamics? = nil,
        customSignals: [String: SignalValue] = [:]
    ) {
        self.sourceID = sourceID
        self.timestampMs = timestampMs
        self.hand = hand
        self.face = face
        self.customSignals = customSignals
    }

    /// Projects all live sensor streams in this frame into ONE open-DATA `[featureKey: SignalValue]` map
    /// so `DirectPlaneMapper` and transfers evaluate ANY binding generically with zero hardcoded feature names.
    public func allSignals() -> [String: SignalValue] {
        var map = customSignals
        if let hand {
            map["hand.index_tip"] = .vec2(hand.indexTip)
            map["hand.thumb_tip"] = .vec2(hand.thumbTip)
            map["hand.wrist"] = .vec2(hand.wrist)
            map["hand.velocity"] = .vec2(hand.velocity)
            map["hand.pinch"] = .boolean(hand.isPinching)
            map["hand.pinch_distance"] = .scalar(hand.pinchDistance)
            map["hand.extended_fingers"] = .scalar(Double(hand.extendedFingers))
            map["hand.wrist_angle"] = .scalar(hand.wristAngleRad)
        }
        if let face {
            if let gaze = face.gazeScreenPoint {
                map["eye.gaze"] = .vec2(gaze)
            }
            map["eye.left_ear"] = .scalar(face.leftEAR)
            map["eye.right_ear"] = .scalar(face.rightEAR)
            map["eye.blink_level"] = .scalar(face.blinkLevel)
            map["head.yaw"] = .scalar(face.headYawRad)
            map["head.pitch"] = .scalar(face.headPitchRad)
        }
        return map
    }
}

// MARK: - Live Compiled Binding (`compiled-binding.v1`)

public struct CompiledBindingTransfer: Codable, Equatable, Sendable {
    public var gain: Double
    public var deadzone: Double
    /// Active normalized frame margin (0.0...0.35) so comfortable range reaches all 4 screen corners.
    public var marginInset: Double
    public var mirrorX: Bool
    public var minCutoffHz: Double
    public var beta: Double
    /// "actual" | "assisted" | "intended"
    public var fidelity: String
    public var anticipateAbortSafe: Bool

    public init(
        gain: Double = 1.0,
        deadzone: Double = 0.002,
        marginInset: Double = 0.14,
        mirrorX: Bool = true,
        minCutoffHz: Double = 1.4,
        beta: Double = 0.025,
        fidelity: String = "assisted",
        anticipateAbortSafe: Bool = true
    ) {
        self.gain = gain
        self.deadzone = deadzone
        self.marginInset = marginInset
        self.mirrorX = mirrorX
        self.minCutoffHz = minCutoffHz
        self.beta = beta
        self.fidelity = fidelity
        self.anticipateAbortSafe = anticipateAbortSafe
    }
}

/// Hot-swappable real-time DATA binding executed at hardware speed (zero LLM in the loop).
public struct CompiledBinding: Codable, Equatable, Sendable, Identifiable {
    public static let schemaVersion = "compiled-binding.v1"

    public var id: String
    public var label: String
    public var enabled: Bool
    /// Open feature key looked up dynamically in `DynamicsFrame.allSignals()`.
    public var sourceFeature: String
    /// Open target actuator/tool ID dispatched dynamically via open-DATA actuator registry.
    public var targetAction: String
    /// Optional bundle ID scope (nil = universal across every unmodified app).
    public var windowBundleFilter: String?
    public var transfer: CompiledBindingTransfer
    /// "L1_operate" | "L2_augment" | "L3_compose"
    public var capabilityLevel: String

    public init(
        id: String,
        label: String,
        enabled: Bool = true,
        sourceFeature: String,
        targetAction: String,
        windowBundleFilter: String? = nil,
        transfer: CompiledBindingTransfer = CompiledBindingTransfer(),
        capabilityLevel: String = "L1_operate"
    ) {
        self.id = id
        self.label = label
        self.enabled = enabled
        self.sourceFeature = sourceFeature
        self.targetAction = targetAction
        self.windowBundleFilter = windowBundleFilter
        self.transfer = transfer
        self.capabilityLevel = capabilityLevel
    }
}

public struct CompiledBindingsDocument: Codable, Equatable, Sendable {
    public var schema: String
    public var bindings: [CompiledBinding]

    public init(schema: String = CompiledBinding.schemaVersion, bindings: [CompiledBinding] = []) {
        self.schema = schema
        self.bindings = bindings
    }

    /// Loads starter bindings strictly from runtime/bundled DATA (`compiled-bindings.json`); never hardcodes bindings in Swift.
    public static func loadFromData(candidateURLs: [URL] = defaultStarterURLs()) -> CompiledBindingsDocument {
        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONDecoder().decode(CompiledBindingsDocument.self, from: data) {
                return doc
            }
        }
        return CompiledBindingsDocument(bindings: [])
    }

    public static func defaultStarterURLs() -> [URL] {
        var urls: [URL] = []
        if let res = Bundle.main.resourceURL {
            urls.append(res.appendingPathComponent("brain/crates/xdive-daemon/read-data/compiled-bindings.json"))
            urls.append(res.appendingPathComponent("compiled-bindings.json"))
        }
        if let envPath = ProcessInfo.processInfo.environment["XDIVE_COMPILED_BINDINGS_STARTER"], !envPath.isEmpty {
            urls.append(URL(fileURLWithPath: envPath))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        urls.append(cwd.appendingPathComponent("crates/xdive-daemon/read-data/compiled-bindings.json"))
        urls.append(cwd.deletingLastPathComponent().appendingPathComponent("crates/xdive-daemon/read-data/compiled-bindings.json"))
        return urls
    }
}

/// Thread-safe DATA store for `~/.xdive/compiled-bindings.json`.
public final class CompiledBindingStore: @unchecked Sendable {
    public static let shared = CompiledBindingStore()
    public static let didChangeNotification = Notification.Name("ai.xdive.compiledBindings.didChange")

    private let lock = NSLock()
    private let fileURL: URL
    private let starterURLs: [URL]
    private var cached: CompiledBindingsDocument
    private var lastModDate: Date?
    public private(set) var lastSaveError: String?

    public init(fileURL: URL? = nil, starterURLs: [URL]? = nil) {
        self.fileURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/compiled-bindings.json")
        self.starterURLs = starterURLs ?? CompiledBindingsDocument.defaultStarterURLs()
        self.cached = CompiledBindingsDocument.loadFromData(candidateURLs: self.starterURLs)
        reloadIfNeededLocked()
    }

    public var current: CompiledBindingsDocument {
        lock.lock()
        defer { lock.unlock() }
        reloadIfNeededLocked()
        return cached
    }

    public func upsert(_ binding: CompiledBinding) {
        lock.lock()
        reloadIfNeededLocked()
        var doc = cached
        if let idx = doc.bindings.firstIndex(where: { $0.id == binding.id }) {
            doc.bindings[idx] = binding
        } else {
            doc.bindings.append(binding)
        }
        saveLocked(doc)
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    public func setEnabled(id: String, enabled: Bool) {
        lock.lock()
        reloadIfNeededLocked()
        var doc = cached
        if let idx = doc.bindings.firstIndex(where: { $0.id == id }) {
            doc.bindings[idx].enabled = enabled
            saveLocked(doc)
        }
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    public func remove(id: String) {
        lock.lock()
        reloadIfNeededLocked()
        var doc = cached
        doc.bindings.removeAll { $0.id == id }
        saveLocked(doc)
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    public func reset() {
        lock.lock()
        saveLocked(CompiledBindingsDocument.loadFromData(candidateURLs: starterURLs))
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    public func applyRemote(_ doc: CompiledBindingsDocument) {
        lock.lock()
        cached = doc
        lastModDate = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func reloadIfNeededLocked() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mod = attrs?[.modificationDate] as? Date
        if let mod, mod == lastModDate { return }
        guard let data = try? Data(contentsOf: fileURL),
              let doc = try? JSONDecoder().decode(CompiledBindingsDocument.self, from: data) else {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                cached = CompiledBindingsDocument.loadFromData(candidateURLs: starterURLs)
            }
            lastModDate = mod
            return
        }
        cached = doc
        lastModDate = mod
    }

    private func saveLocked(_ doc: CompiledBindingsDocument) {
        cached = doc
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(doc) else { return }
        let tmp = dir.appendingPathComponent(".compiled-bindings.\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
            lastModDate = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
            lastSaveError = nil
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            lastSaveError = error.localizedDescription
        }
    }
}

// MARK: - Open-DATA Hardware-Speed Direct Plane Action & Pure Mapper (Zero Closed Enums, Zero Hardcoded Features)

/// Single open-DATA action emitted by `DirectPlaneMapper` and all Direct Plane transfers.
/// Replaces closed command/action enums: ANY `actionID` dispatches to registered actuators/tools dynamically.
public struct DirectPlaneAction: Equatable, Sendable {
    public var actionID: String
    /// Open lifecycle phase (e.g. "move", "down", "drag", "up", "begin", "append", "end", "remove", "trigger", "state").
    public var phase: String?
    public var payload: SignalValue
    public var bindingID: String
    public var routeID: String?
    public var metadata: [String: Double]

    public init(
        actionID: String,
        phase: String? = nil,
        payload: SignalValue,
        bindingID: String = "",
        routeID: String? = nil,
        metadata: [String: Double] = [:]
    ) {
        self.actionID = actionID
        self.phase = phase
        self.payload = payload
        self.bindingID = bindingID
        self.routeID = routeID
        self.metadata = metadata
    }
}

public struct DirectPlaneEvaluation: Equatable, Sendable {
    public var actions: [DirectPlaneAction]
    /// Active non-trivial signal keys in the frame that had no matching enabled `CompiledBinding`
    /// (forwarded to Fast Intelligence / `activity-field.v1` for automatic live binding compilation).
    public var unboundActiveFeatures: [String]

    public init(actions: [DirectPlaneAction], unboundActiveFeatures: [String] = []) {
        self.actions = actions
        self.unboundActiveFeatures = unboundActiveFeatures
    }
}

/// Pure, deterministic 60-120 Hz Hardware-Speed Direct Plane mapper.
/// Evaluates ANY open-DATA `CompiledBinding` against `DynamicsFrame.allSignals()` with ZERO hardcoded feature or target names:
/// - Normalized 2D spatial signals -> corner-margin + isotropic 1-Euro smoothing
/// - Boolean engage/release signals with `anticipateAbortSafe` -> 80 ms pre-engage rollback anchor + separate engage-point drag threshold
/// - Scalar, 3D, impulse, path, discrete, and stream signals -> gain/deadzone transfer -> open `DirectPlaneAction`
/// - Yield-to-physical-mouse (`600 ms`) + source-switch cleanup + emergency release of all held bindings
public final class DirectPlaneMapper: @unchecked Sendable {
    public var preEngageRollbackMs: Double = 80.0
    public var yieldToMouseDeltaPt: Double = 14.0
    public var yieldToMouseMs: Double = 600.0
    public var dragThresholdPt: Double = 10.0

    private struct SpatialSample {
        let timeMs: Double
        let point: CGPoint
    }

    private struct FilterState {
        var filtered: CGPoint
        var velocity: CGPoint
        var lastTimeMs: Double
    }

    private struct HeldEngageState {
        var actionID: String
        var bindingID: String
        var anchor: CGPoint
        var engageRawPoint: CGPoint
        var isDragging: Bool
    }

    private var lastSourceID: String?
    private var filtersByBinding: [String: FilterState] = [:]
    private var spatialHistory: [SpatialSample] = []
    private var heldByBinding: [String: HeldEngageState] = [:]
    private var lastSpatialPoint: CGPoint?
    private var lastEmittedSpatialByBinding: [String: CGPoint] = [:]
    private var lastPhysicalCheckPoint: CGPoint?
    private var yieldUntilMs: Double = -.infinity

    public init() {}

    /// Releases every currently held engage/drag binding cleanly so emergency stops never leave anything pressed.
    public func releaseHeldActionsIfNeeded() -> [DirectPlaneAction] {
        guard !heldByBinding.isEmpty else { return [] }
        let actions = heldByBinding.values
            .sorted { $0.bindingID < $1.bindingID }
            .map { held in
                let pt = held.isDragging ? (lastSpatialPoint ?? held.anchor) : held.anchor
                lastPhysicalCheckPoint = pt
                return DirectPlaneAction(
                    actionID: held.actionID,
                    phase: "up",
                    payload: .vec2(pt),
                    bindingID: held.bindingID
                )
            }
        heldByBinding.removeAll()
        return actions
    }

    public func reset() {
        lastSourceID = nil
        filtersByBinding.removeAll()
        spatialHistory.removeAll()
        heldByBinding.removeAll()
        lastSpatialPoint = nil
        lastEmittedSpatialByBinding.removeAll()
        lastPhysicalCheckPoint = nil
        yieldUntilMs = -.infinity
    }

    /// Maps a normalized Vision point (origin bottom-left, 0...1) into Quartz screen coordinates (origin top-left).
    public static func mapNormalizedToScreen(
        _ normalized: CGPoint,
        screenBounds: CGRect,
        transfer: CompiledBindingTransfer
    ) -> CGPoint {
        let margin = min(0.35, max(0.0, transfer.marginInset))
        let span = max(0.1, 1.0 - 2.0 * margin)
        let rawX = transfer.mirrorX ? (1.0 - Double(normalized.x)) : Double(normalized.x)
        let rawY = 1.0 - Double(normalized.y)
        let nx = min(1.0, max(0.0, (rawX - margin) / span))
        let ny = min(1.0, max(0.0, (rawY - margin) / span))
        let gx = 0.5 + (nx - 0.5) * transfer.gain
        let gy = 0.5 + (ny - 0.5) * transfer.gain
        let clampedX = min(1.0, max(0.0, gx))
        let clampedY = min(1.0, max(0.0, gy))
        return CGPoint(
            x: screenBounds.minX + clampedX * screenBounds.width,
            y: screenBounds.minY + clampedY * screenBounds.height
        )
    }

    /// Evaluates one `DynamicsFrame` generically against ANY open-DATA `CompiledBinding`s.
    public func evaluate(
        _ frame: DynamicsFrame,
        bindings: [CompiledBinding],
        screenBounds: CGRect,
        activeWindowBundleID: String? = nil,
        currentPhysicalMouse: CGPoint? = nil
    ) -> DirectPlaneEvaluation {
        let t = frame.timestampMs

        // Yield cleanly whenever the person moves their physical trackpad/mouse.
        if let physical = currentPhysicalMouse, let last = lastPhysicalCheckPoint {
            let moved = hypot(Double(physical.x - last.x), Double(physical.y - last.y))
            if moved >= yieldToMouseDeltaPt {
                yieldUntilMs = t + yieldToMouseMs
                lastPhysicalCheckPoint = physical
            }
        }
        if t < yieldUntilMs {
            return DirectPlaneEvaluation(actions: releaseHeldActionsIfNeeded())
        }

        let matching = bindings.filter { binding in
            guard binding.enabled else { return false }
            if let filter = binding.windowBundleFilter, !filter.isEmpty {
                return activeWindowBundleID?.caseInsensitiveCompare(filter) == .orderedSame
            }
            return true
        }

        var actions: [DirectPlaneAction] = []

        // Switching sensor/camera sources resets per-source smoothing & releases held state cleanly.
        if let prevSource = lastSourceID, prevSource != frame.sourceID {
            actions.append(contentsOf: releaseHeldActionsIfNeeded())
            filtersByBinding.removeAll()
            spatialHistory.removeAll()
            lastSpatialPoint = nil
            lastEmittedSpatialByBinding.removeAll()
        }
        lastSourceID = frame.sourceID

        let signals = frame.allSignals()
        if signals.isEmpty {
            actions.append(contentsOf: releaseHeldActionsIfNeeded())
            return DirectPlaneEvaluation(actions: actions)
        }

        var boundFeatures = Set<String>()
        var pendingSpatialMoves: [(binding: CompiledBinding, point: CGPoint)] = []
        var activeEngageBindingIDs = Set<String>()

        // Pass 1: spatial 2D signals (generic smoothing + history for any 2D sourceFeature -> any targetAction).
        for binding in matching {
            guard case .vec2(let rawVec)? = signals[binding.sourceFeature] else { continue }
            boundFeatures.insert(binding.sourceFeature)
            let mapped = Self.mapNormalizedToScreen(rawVec, screenBounds: screenBounds, transfer: binding.transfer)
            let smooth = oneEuroFilter(
                bindingID: binding.id,
                point: mapped,
                atMs: t,
                minCutoffHz: binding.transfer.minCutoffHz,
                beta: binding.transfer.beta
            )
            lastSpatialPoint = smooth
            spatialHistory.append(SpatialSample(timeMs: t, point: smooth))
            let cutoff = t - 500.0
            if let keepFrom = spatialHistory.firstIndex(where: { $0.timeMs >= cutoff }), keepFrom > 0 {
                spatialHistory.removeFirst(keepFrom)
            }
            pendingSpatialMoves.append((binding, smooth))
        }

        // Pass 2: boolean engage/release, scalar, vec3, impulse, path, discrete, stream signals.
        for binding in matching {
            guard let signal = signals[binding.sourceFeature] else { continue }
            switch signal {
            case .vec2:
                break // handled in Pass 1
            case .boolean(let engaged):
                boundFeatures.insert(binding.sourceFeature)
                if binding.transfer.anticipateAbortSafe {
                    activeEngageBindingIDs.insert(binding.id)
                    let current = lastSpatialPoint ?? currentPhysicalMouse
                    if engaged, heldByBinding[binding.id] == nil {
                        if let fallback = current {
                            let anchor = rollbackPoint(beforeMs: t - preEngageRollbackMs) ?? fallback
                            heldByBinding[binding.id] = HeldEngageState(
                                actionID: binding.targetAction,
                                bindingID: binding.id,
                                anchor: anchor,
                                engageRawPoint: fallback,
                                isDragging: false
                            )
                            lastPhysicalCheckPoint = anchor
                            actions.append(DirectPlaneAction(
                                actionID: binding.targetAction,
                                phase: "down",
                                payload: .vec2(anchor),
                                bindingID: binding.id
                            ))
                        }
                    } else if engaged, var held = heldByBinding[binding.id] {
                        if let pt = current {
                            let dist = hypot(Double(pt.x - held.engageRawPoint.x), Double(pt.y - held.engageRawPoint.y))
                            if held.isDragging || dist >= dragThresholdPt {
                                held.isDragging = true
                                heldByBinding[binding.id] = held
                                lastPhysicalCheckPoint = pt
                                actions.append(DirectPlaneAction(
                                    actionID: binding.targetAction,
                                    phase: "drag",
                                    payload: .vec2(pt),
                                    bindingID: binding.id
                                ))
                            }
                        }
                    } else if !engaged, let held = heldByBinding.removeValue(forKey: binding.id) {
                        let releasePt = held.isDragging ? (current ?? held.anchor) : held.anchor
                        lastPhysicalCheckPoint = releasePt
                        actions.append(DirectPlaneAction(
                            actionID: binding.targetAction,
                            phase: "up",
                            payload: .vec2(releasePt),
                            bindingID: binding.id
                        ))
                    }
                } else {
                    actions.append(DirectPlaneAction(
                        actionID: binding.targetAction,
                        phase: "state",
                        payload: .boolean(engaged),
                        bindingID: binding.id
                    ))
                }
            case .scalar(let v):
                boundFeatures.insert(binding.sourceFeature)
                let scaled = v * binding.transfer.gain
                if abs(scaled) >= binding.transfer.deadzone {
                    actions.append(DirectPlaneAction(
                        actionID: binding.targetAction,
                        phase: "trigger",
                        payload: .scalar(scaled),
                        bindingID: binding.id
                    ))
                }
            case .vec3(let x, let y, let z):
                boundFeatures.insert(binding.sourceFeature)
                let g = binding.transfer.gain
                actions.append(DirectPlaneAction(
                    actionID: binding.targetAction,
                    phase: "trigger",
                    payload: .vec3(x * g, y * g, z * g),
                    bindingID: binding.id
                ))
            case .impulse(let origin, let vector, let magnitude, let leadMs):
                boundFeatures.insert(binding.sourceFeature)
                let g = binding.transfer.gain
                if magnitude >= binding.transfer.deadzone {
                    actions.append(DirectPlaneAction(
                        actionID: binding.targetAction,
                        phase: "trigger",
                        payload: .impulse(origin: origin, vector: CGVector(dx: vector.dx * g, dy: vector.dy * g), magnitude: magnitude * g, leadMs: leadMs),
                        bindingID: binding.id
                    ))
                }
            case .path(let pts):
                boundFeatures.insert(binding.sourceFeature)
                if !pts.isEmpty {
                    actions.append(DirectPlaneAction(
                        actionID: binding.targetAction,
                        phase: "trigger",
                        payload: .path(pts),
                        bindingID: binding.id
                    ))
                }
            case .discrete(let token):
                boundFeatures.insert(binding.sourceFeature)
                actions.append(DirectPlaneAction(
                    actionID: binding.targetAction,
                    phase: "trigger",
                    payload: .discrete(token),
                    bindingID: binding.id
                ))
            case .stream(let id, let values):
                boundFeatures.insert(binding.sourceFeature)
                actions.append(DirectPlaneAction(
                    actionID: binding.targetAction,
                    phase: "stream",
                    payload: .stream(id: id, values: values.map { $0 * binding.transfer.gain }),
                    bindingID: binding.id
                ))
            }
        }

        // Release any held engage binding whose signal stream disappeared (e.g. sensor lost tracking).
        for heldID in Array(heldByBinding.keys) where !activeEngageBindingIDs.contains(heldID) {
            if let held = heldByBinding.removeValue(forKey: heldID) {
                let pt = held.isDragging ? (lastSpatialPoint ?? held.anchor) : held.anchor
                lastPhysicalCheckPoint = pt
                actions.append(DirectPlaneAction(
                    actionID: held.actionID,
                    phase: "up",
                    payload: .vec2(pt),
                    bindingID: held.bindingID
                ))
            }
        }

        // Emit spatial moves when no stationary engage hold is pinning the anchor.
        if heldByBinding.isEmpty {
            for (binding, pt) in pendingSpatialMoves {
                let minDelta = binding.transfer.deadzone * Double(max(screenBounds.width, screenBounds.height))
                let delta = lastEmittedSpatialByBinding[binding.id].map { hypot(Double(pt.x - $0.x), Double(pt.y - $0.y)) } ?? .greatestFiniteMagnitude
                if delta >= max(0.5, minDelta) {
                    lastEmittedSpatialByBinding[binding.id] = pt
                    lastPhysicalCheckPoint = pt
                    actions.append(DirectPlaneAction(
                        actionID: binding.targetAction,
                        phase: "move",
                        payload: .vec2(pt),
                        bindingID: binding.id
                    ))
                }
            }
        }

        // Collect active unbound signals for Fast Intelligence (`activity-field.v1`) auto-binding compilation.
        var unbound: [String] = []
        for (key, value) in signals where !boundFeatures.contains(key) {
            switch value {
            case .discrete, .impulse, .path:
                unbound.append(key)
            case .boolean(true) where frame.customSignals[key] != nil:
                unbound.append(key)
            case .scalar(let v) where frame.customSignals[key] != nil && abs(v) > 0.05:
                unbound.append(key)
            case .vec2 where frame.customSignals[key] != nil,
                 .vec3 where frame.customSignals[key] != nil,
                 .stream where frame.customSignals[key] != nil:
                unbound.append(key)
            default:
                break
            }
        }
        unbound.sort()

        return DirectPlaneEvaluation(actions: actions, unboundActiveFeatures: unbound)
    }

    private func rollbackPoint(beforeMs targetMs: Double) -> CGPoint? {
        guard !spatialHistory.isEmpty else { return nil }
        if let older = spatialHistory.last(where: { $0.timeMs <= targetMs }) {
            return older.point
        }
        return spatialHistory.first?.point
    }

    private func oneEuroFilter(bindingID: String, point: CGPoint, atMs timeMs: Double, minCutoffHz: Double, beta: Double) -> CGPoint {
        guard var state = filtersByBinding[bindingID] else {
            filtersByBinding[bindingID] = FilterState(filtered: point, velocity: .zero, lastTimeMs: timeMs)
            return point
        }
        let dtSec = (timeMs - state.lastTimeMs) / 1000.0
        guard dtSec > 1e-6 else { return state.filtered }
        state.lastTimeMs = timeMs

        let vx = Double(point.x - state.filtered.x) / dtSec
        let vy = Double(point.y - state.filtered.y) / dtSec
        let rawSpeed = hypot(vx, vy)
        if rawSpeed >= 1800.0 {
            state.filtered = point
            state.velocity = CGPoint(x: vx, y: vy)
            filtersByBinding[bindingID] = state
            return point
        }

        func alpha(_ cutoffHz: Double) -> Double {
            let tau = 1.0 / (2.0 * Double.pi * max(1e-4, cutoffHz))
            return 1.0 / (1.0 + tau / max(1e-6, dtSec))
        }

        let aD = alpha(1.0)
        let dx = aD * vx + (1.0 - aD) * Double(state.velocity.x)
        let dy = aD * vy + (1.0 - aD) * Double(state.velocity.y)
        state.velocity = CGPoint(x: dx, y: dy)

        let speed = hypot(dx, dy)
        let a = alpha(minCutoffHz + beta * speed)
        let out = CGPoint(
            x: a * Double(point.x) + (1.0 - a) * Double(state.filtered.x),
            y: a * Double(point.y) + (1.0 - a) * Double(state.filtered.y)
        )
        state.filtered = out
        filtersByBinding[bindingID] = state
        return out
    }
}
