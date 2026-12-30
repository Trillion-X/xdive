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
    /// Trusted local identity for matching inferred authority to an observation.
    public struct LeaseScope: Equatable, Sendable {
        public var actor: String
        public var track: String
        public var activityRef: String
        public var surface: String
        public var grantRevision: UInt64
        public var targetWindowID: UInt64?

        public init(actor: String, track: String, activityRef: String, surface: String, grantRevision: UInt64,
                    targetWindowID: UInt64? = nil) {
            self.actor = actor
            self.track = track
            self.activityRef = activityRef
            self.surface = surface
            self.grantRevision = grantRevision
            self.targetWindowID = targetWindowID
        }
    }

    public var leaseScope: LeaseScope?
    public var normalizedHandSpan: Double?
    public var engaged: Bool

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
        customSignals: [String: SignalValue] = [:],
        leaseScope: LeaseScope? = nil,
        normalizedHandSpan: Double? = nil,
        engaged: Bool = true
    ) {
        self.sourceID = sourceID
        self.timestampMs = timestampMs
        self.hand = hand
        self.face = face
        self.customSignals = customSignals
        self.leaseScope = leaseScope
        self.normalizedHandSpan = normalizedHandSpan
        self.engaged = engaged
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
    public var mappingMode: String
    public var acceleration: Double
    public var stillnessRadiusPt: Double
    public var maxStepPt: Double

    public init(
        gain: Double = 1.0,
        deadzone: Double = 0.002,
        marginInset: Double = 0.14,
        mirrorX: Bool = true,
        minCutoffHz: Double = 1.4,
        beta: Double = 0.025,
        fidelity: String = "assisted",
        anticipateAbortSafe: Bool = true,
        mappingMode: String = "relative",
        acceleration: Double = 2.2,
        stillnessRadiusPt: Double = 3.5,
        maxStepPt: Double = 140
    ) {
        self.gain = gain
        self.deadzone = deadzone
        self.marginInset = marginInset
        self.mirrorX = mirrorX
        self.minCutoffHz = minCutoffHz
        self.beta = beta
        self.fidelity = fidelity
        self.anticipateAbortSafe = anticipateAbortSafe
        self.mappingMode = mappingMode
        self.acceleration = acceleration
        self.stillnessRadiusPt = stillnessRadiusPt
        self.maxStepPt = maxStepPt
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        gain = try fields.decodeIfPresent(Double.self, forKey: .gain) ?? gain
        deadzone = try fields.decodeIfPresent(Double.self, forKey: .deadzone) ?? deadzone
        marginInset = try fields.decodeIfPresent(Double.self, forKey: .marginInset) ?? marginInset
        mirrorX = try fields.decodeIfPresent(Bool.self, forKey: .mirrorX) ?? mirrorX
        minCutoffHz = try fields.decodeIfPresent(Double.self, forKey: .minCutoffHz) ?? minCutoffHz
        beta = try fields.decodeIfPresent(Double.self, forKey: .beta) ?? beta
        fidelity = try fields.decodeIfPresent(String.self, forKey: .fidelity) ?? fidelity
        anticipateAbortSafe = try fields.decodeIfPresent(Bool.self, forKey: .anticipateAbortSafe) ?? anticipateAbortSafe
        mappingMode = try fields.decodeIfPresent(String.self, forKey: .mappingMode) ?? mappingMode
        acceleration = try fields.decodeIfPresent(Double.self, forKey: .acceleration) ?? acceleration
        stillnessRadiusPt = try fields.decodeIfPresent(Double.self, forKey: .stillnessRadiusPt) ?? stillnessRadiusPt
        maxStepPt = try fields.decodeIfPresent(Double.self, forKey: .maxStepPt) ?? maxStepPt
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

/// Service-granted authority. Never part of CompiledBindingsDocument or CompiledBindingStore.
public struct CompiledLease: Decodable, Equatable, Sendable {
    public let leaseID: String
    public let round: UInt64
    public let generation: UInt64
    public let actor: String
    public let track: String
    public let activityRef: String
    public let surface: String
    public let grantRevision: UInt64
    public let resource: String
    public let expiresMs: Double
    public let sourceFeature: String
    public let targetAction: String
    public let phases: [String]
    public let basis: [String]
    public let transfer: CompiledBindingTransfer
    public let windowBundleFilter: String?

    private enum CodingKeys: String, CodingKey {
        case leaseID = "lease_id"
        case round, generation, actor, track, surface, resource, phases, basis, transfer
        case activityRef = "activity_ref"
        case grantRevision = "grant_revision"
        case expiresMs = "expires_ms"
        case sourceFeature = "source_feature"
        case targetAction = "target_action"
        case windowBundleFilter = "window_bundle_filter"
    }

    public init(
        leaseID: String, round: UInt64, generation: UInt64, actor: String, track: String,
        activityRef: String, surface: String, grantRevision: UInt64, resource: String,
        expiresMs: Double, sourceFeature: String, targetAction: String, phases: [String],
        basis: [String], transfer: CompiledBindingTransfer = .init(), windowBundleFilter: String? = nil
    ) {
        self.leaseID = leaseID
        self.round = round
        self.generation = generation
        self.actor = actor
        self.track = track
        self.activityRef = activityRef
        self.surface = surface
        self.grantRevision = grantRevision
        self.resource = resource
        self.expiresMs = expiresMs
        self.sourceFeature = sourceFeature
        self.targetAction = targetAction
        self.phases = phases
        self.basis = basis
        self.transfer = transfer
        self.windowBundleFilter = windowBundleFilter
    }

    public func matches(_ scope: DynamicsFrame.LeaseScope?) -> Bool {
        guard let scope else { return false }
        return actor == scope.actor && track == scope.track && activityRef == scope.activityRef
            && surface == scope.surface && grantRevision == scope.grantRevision
    }

    public var binding: CompiledBinding {
        CompiledBinding(id: leaseID, label: targetAction, sourceFeature: sourceFeature, targetAction: targetAction,
                        windowBundleFilter: windowBundleFilter, transfer: transfer)
    }
}

public struct CompiledLeasesSnapshot: Decodable, Equatable, Sendable {
    public static let schemaVersion = "compiled_leases.v1"

    public let schema: String
    public let round: UInt64
    public let generation: UInt64
    public let leases: [CompiledLease]

    public init(schema: String = schemaVersion, round: UInt64, generation: UInt64, leases: [CompiledLease]) {
        self.schema = schema
        self.round = round
        self.generation = generation
        self.leases = leases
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

    public static func defaultStarterURLs() -> [URL] { [] }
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
        do {
            try data.write(to: fileURL, options: .atomic)
            lastModDate = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
            lastSaveError = nil
        } catch {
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

/// Pure, capture-time motor and open-data mapper. The runtime serializes effect ownership.
public final class DirectPlaneMapper: @unchecked Sendable {
    public var dragThresholdPt: Double = 10

    private struct SpatialSample {
        let timeMs: Double
        let point: CGPoint
        let stable: Bool
    }

    private struct Motor {
        var raw: CGPoint
        var filtered: CGPoint
        var cursor: CGPoint
        var rest: CGPoint
        var restSinceMs: Double
        var timeMs: Double
        var handSpan: Double
        var velocity: CGPoint = .zero
        var variance: Double = 0
        var locked = false
        var history: [SpatialSample] = []
    }

    private struct Held {
        var action: DirectPlaneAction
        let anchor: CGPoint
        let engagement: CGPoint
        var dragging = false
    }

    private var sourceID: String?
    private var scope: DynamicsFrame.LeaseScope?
    private var screen: CGRect?
    private var lastFrameMs: Double?
    private var motors: [String: Motor] = [:]
    private var held: [String: Held] = [:]
    private var neutral: Set<String> = []

    public init() {}

    public func releaseHeldActionsIfNeeded() -> [DirectPlaneAction] {
        let actions = held.keys.sorted().compactMap { release($0) }
        return actions
    }

    public func reset() {
        sourceID = nil
        scope = nil
        screen = nil
        lastFrameMs = nil
        motors.removeAll()
        held.removeAll()
        neutral.removeAll()
    }

    public func discardEngagement(bindingID: String) {
        motors.removeValue(forKey: bindingID)
        held.removeValue(forKey: bindingID)
        neutral.remove(bindingID)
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

    public func evaluate(
        _ frame: DynamicsFrame,
        bindings: [CompiledBinding],
        screenBounds: CGRect,
        activeWindowBundleID: String? = nil,
        currentPhysicalMouse: CGPoint? = nil,
        inferredLeaseIDs: Set<String> = []
    ) -> DirectPlaneEvaluation {
        let now = frame.timestampMs
        guard now.isFinite, now >= 0, !screenBounds.isEmpty,
              screenBounds.width.isFinite, screenBounds.height.isFinite else {
            return DirectPlaneEvaluation(actions: [])
        }

        var actions: [DirectPlaneAction] = []
        if sourceID != frame.sourceID || scope != frame.leaseScope || screen != screenBounds
            || lastFrameMs.map({ now - $0 > 100 }) == true || !frame.engaged {
            actions = releaseHeldActionsIfNeeded()
            reset()
        }
        guard frame.engaged, lastFrameMs.map({ now > $0 }) ?? true else {
            return DirectPlaneEvaluation(actions: actions)
        }
        sourceID = frame.sourceID
        scope = frame.leaseScope
        screen = screenBounds
        lastFrameMs = now

        let matching = bindings.filter { binding in
            guard binding.enabled else { return false }
            guard let filter = binding.windowBundleFilter, !filter.isEmpty else { return true }
            return activeWindowBundleID?.caseInsensitiveCompare(filter) == .orderedSame
        }
        let signals = frame.allSignals()
        let spatialIDs = Set(matching.compactMap { binding -> String? in
            guard case .vec2? = signals[binding.sourceFeature] else { return nil }
            return binding.id
        })
        motors = motors.filter { key, motor in
            spatialIDs.contains(key) || (inferredLeaseIDs.contains(key) && now - motor.timeMs <= 100
                && matching.contains { $0.id == key && signals[$0.sourceFeature] != nil })
        }
        let signalIDs = Set(matching.filter { signals[$0.sourceFeature] != nil }.map(\.id))
        neutral.formIntersection(signalIDs)
        for key in held.keys.sorted() where !signalIDs.contains(key) {
            if var up = release(key) {
                if up.actionID == "overlay.ink_stroke" { up.phase = "cancel" }
                actions.append(up)
            }
        }

        var boundFeatures = Set<String>()
        var moves: [DirectPlaneAction] = []
        for binding in matching {
            guard case .vec2(let point)? = signals[binding.sourceFeature] else { continue }
            boundFeatures.insert(binding.sourceFeature)
            if let move = spatial(point, frame: frame, binding: binding, bounds: screenBounds,
                                  visibleCursor: currentPhysicalMouse) {
                moves.append(move)
            }
        }

        for binding in matching {
            guard let signal = signals[binding.sourceFeature] else { continue }
            switch signal {
            case .vec2:
                break
            case .boolean(let engaged):
                boundFeatures.insert(binding.sourceFeature)
                if !binding.transfer.anticipateAbortSafe {
                    actions.append(DirectPlaneAction(actionID: binding.targetAction, phase: "state",
                                                     payload: .boolean(engaged), bindingID: binding.id))
                    continue
                }
                guard engaged else {
                    neutral.insert(binding.id)
                    if let up = release(binding.id) { actions.append(up) }
                    continue
                }
                let aim = aimMotor(for: binding, matching: matching, inferred: inferredLeaseIDs.contains(binding.id))
                if var hold = held[binding.id] {
                    guard let point = aim?.cursor else {
                        if let up = release(binding.id) { actions.append(up) }
                        continue
                    }
                    let delta = CGPoint(x: point.x - hold.engagement.x, y: point.y - hold.engagement.y)
                    if hold.dragging || hypot(delta.x, delta.y) >= dragThresholdPt {
                        hold.dragging = true
                        let dest = Self.clamp(CGPoint(x: hold.anchor.x + delta.x, y: hold.anchor.y + delta.y), to: screenBounds)
                        guard hold.action.payload != .vec2(dest) else { continue }
                        hold.action.phase = "drag"
                        hold.action.payload = .vec2(dest)
                        held[binding.id] = hold
                        actions.append(hold.action)
                    }
                    continue
                }
                guard neutral.remove(binding.id) != nil, let engagement = aim?.cursor else { continue }
                let isInk = binding.targetAction == "overlay.ink_stroke"
                let stable = aim?.history.last { $0.timeMs <= now - 80 && $0.stable }
                guard let anchor = isInk ? engagement : stable?.point else { continue }
                let isCommit = binding.targetAction == "os.click"
                let action = DirectPlaneAction(actionID: binding.targetAction, phase: isCommit ? "commit" : "down",
                                               payload: .vec2(anchor), bindingID: binding.id)
                if !isCommit { held[binding.id] = Held(action: action, anchor: anchor, engagement: engagement) }
                actions.append(action)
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

        if held.isEmpty, !actions.contains(where: { $0.phase == "up" }) {
            actions.append(contentsOf: moves)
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

    private func release(_ key: String) -> DirectPlaneAction? {
        guard var action = held.removeValue(forKey: key)?.action else { return nil }
        action.phase = "up"
        return action
    }

    private func aimMotor(for binding: CompiledBinding, matching: [CompiledBinding], inferred: Bool) -> Motor? {
        if inferred { return motors[binding.id] }
        let isInk = binding.targetAction == "overlay.ink_stroke"
        let candidates = matching.compactMap { spatial -> Motor? in
            let target = isInk ? binding.targetAction : "os.pointer_move"
            return spatial.targetAction == target ? motors[spatial.id] : nil
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private func spatial(
        _ input: CGPoint, frame: DynamicsFrame, binding: CompiledBinding, bounds: CGRect, visibleCursor: CGPoint?
    ) -> DirectPlaneAction? {
        let transfer = binding.transfer
        let mode = transfer.mappingMode
        let now = frame.timestampMs
        guard input.x.isFinite, input.y.isFinite, transfer.gain.isFinite, transfer.gain > 0,
              transfer.acceleration.isFinite, transfer.stillnessRadiusPt.isFinite, transfer.maxStepPt.isFinite,
              transfer.minCutoffHz.isFinite, transfer.beta.isFinite, ["relative", "absolute", "screen"].contains(mode),
              mode == "screen" || (0...1).contains(input.x) && (0...1).contains(input.y) else {
            motors.removeValue(forKey: binding.id)
            return nil
        }
        let relative = mode == "relative"
        let raw = mode == "screen" ? input : CGPoint(x: transfer.mirrorX ? 1 - input.x : input.x, y: 1 - input.y)
        let maxStep = max(0.5, min(140, transfer.maxStepPt))
        guard var motor = motors[binding.id], now - motor.timeMs <= 100 else {
            let observedSpan = frame.hand.map { hypot($0.indexTip.x - $0.wrist.x, $0.indexTip.y - $0.wrist.y) }
            let handSpan = frame.normalizedHandSpan ?? observedSpan ?? 0.20
            let span = handSpan.isFinite && handSpan >= 0.05 && handSpan <= 0.65 ? handSpan : 0.20
            guard let cursor = visibleCursor, cursor.x.isFinite, cursor.y.isFinite, bounds.contains(cursor) else { return nil }
            motors[binding.id] = Motor(raw: raw, filtered: raw, cursor: cursor, rest: raw,
                                       restSinceMs: now, timeMs: now, handSpan: span,
                                       history: [SpatialSample(timeMs: now, point: cursor, stable: true)])
            if binding.targetAction == "overlay.ink_stroke" {
                return DirectPlaneAction(actionID: binding.targetAction, phase: "begin", payload: .vec2(cursor),
                                         bindingID: binding.id)
            }
            return nil
        }

        let dt = (now - motor.timeMs) / 1000
        guard dt > 0 else { return nil }
        let span = mode == "screen" ? Double(min(bounds.width, bounds.height)) : motor.handSpan
        let rawDX = (raw.x - motor.raw.x) / span
        let rawDY = (raw.y - motor.raw.y) / span
        // Reject isolated tracking jumps before any velocity calculation enters the filter.
        guard hypot(rawDX, rawDY) <= min(0.42, max(0.09, 8 * dt)) else { return nil }

        let precision = 0.35 * Double(bounds.width)
        let distance = hypot(raw.x - motor.rest.x, raw.y - motor.rest.y) / span
        let floor = max(0.5, transfer.stillnessRadiusPt) / precision
        let sigma = max(floor / 2, sqrt(motor.variance / 2))
        let still = distance <= 2 * sigma
        let wasLocked = motor.locked
        if wasLocked {
            motor.locked = distance <= 4 * sigma
        } else if still {
            motor.variance = 0.9 * motor.variance + 0.1 * distance * distance
            motor.locked = now - motor.restSinceMs >= 80
        } else {
            motor.rest = raw
            motor.restSinceMs = now
        }

        let previous = motor.cursor
        motor.raw = raw
        motor.timeMs = now
        if motor.locked || wasLocked || still {
            // Clearing position and velocity residue prevents post-lock drift or a jump at unlock.
            motor.filtered = raw
            motor.velocity = .zero
            if wasLocked && !motor.locked {
                motor.rest = raw
                motor.restSinceMs = now
            }
        } else {
            func alpha(_ hz: Double) -> Double {
                let weight = 2 * Double.pi * max(0.05, hz) * dt
                return weight / (1 + weight)
            }
            let derivative = alpha(1)
            motor.velocity.x += derivative * (rawDX / dt - motor.velocity.x)
            motor.velocity.y += derivative * (rawDY / dt - motor.velocity.y)
            let speed = hypot(motor.velocity.x, motor.velocity.y)
            let cutoff: Double = transfer.minCutoffHz + max(0, transfer.beta) * Double(speed) * 100
            let a = alpha(cutoff)
            let delta = CGPoint(x: a * (raw.x - motor.filtered.x), y: a * (raw.y - motor.filtered.y))
            motor.filtered.x += delta.x
            motor.filtered.y += delta.y
            let next: CGPoint
            if relative {
                let ramp: Double = min(1, max(0, (Double(speed) - 0.12) / 0.65))
                let acceleration = binding.targetAction == "overlay.ink_stroke"
                    ? min(0.10, max(0, transfer.acceleration)) : max(0, transfer.acceleration)
                let eased: Double = ramp * ramp * (3 - 2 * ramp)
                let gain: Double = precision * (1 + 6 * acceleration * eased)
                let scale = gain * min(8, transfer.gain) / span
                next = CGPoint(x: previous.x + scale * delta.x, y: previous.y + scale * delta.y)
            } else if mode == "absolute" {
                let filtered = motor.filtered
                let normalized = CGPoint(x: transfer.mirrorX ? 1 - filtered.x : filtered.x, y: 1 - filtered.y)
                next = Self.mapNormalizedToScreen(normalized, screenBounds: bounds, transfer: transfer)
            } else {
                next = motor.filtered
            }
            let x = next.x - previous.x
            let y = next.y - previous.y
            let scale = min(1, maxStep / max(maxStep, hypot(x, y)))
            motor.cursor = Self.clamp(CGPoint(x: previous.x + scale * x, y: previous.y + scale * y), to: bounds)
        }

        motor.history.removeAll { now - $0.timeMs > 500 }
        if motor.history.count >= 128 { motor.history.removeFirst(motor.history.count - 127) }
        motor.history.append(SpatialSample(timeMs: now, point: motor.cursor, stable: still || motor.locked))
        motors[binding.id] = motor
        guard motor.cursor != previous else { return nil }
        return DirectPlaneAction(actionID: binding.targetAction, phase: "move",
                                 payload: .vec2(motor.cursor), bindingID: binding.id)
    }

    private static func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(x: min(bounds.maxX.nextDown, max(bounds.minX, point.x)),
                y: min(bounds.maxY.nextDown, max(bounds.minY, point.y)))
    }
}
