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
    /// Open string: e.g. "camera_hands", "camera_face_eyes", "mic_voice", "silent_speech", "sound_gesture",
    /// "audio_output", "display_output", "os_input", or any custom future capability kind.
    public var kind: String
    public var label: String
    public var symbol: String
    public var tone: String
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

    public init(
        id: String,
        freedom: String,
        kind: String,
        label: String,
        symbol: String,
        tone: String = "cobalt",
        deviceID: String = "this-mac",
        signalsOut: [String] = [],
        signalsIn: [String] = [],
        telemetryState: CapabilityTelemetryState = .available,
        telemetryReason: String? = nil,
        latencyClass: String = "hardware_direct",
        activeSourceLabel: String? = nil,
        liveOffsetX: Double? = nil,
        liveOffsetY: Double? = nil,
        liveLevel: Double? = nil
    ) {
        self.id = id
        self.freedom = freedom
        self.kind = kind
        self.label = label
        self.symbol = symbol
        self.tone = tone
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
    }
}

// MARK: - Domain-Agnostic 60-120 Hz Sensor Dynamics Packet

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

    public init(
        sourceID: String,
        timestampMs: Double,
        hand: HandDynamics? = nil,
        face: FaceDynamics? = nil
    ) {
        self.sourceID = sourceID
        self.timestampMs = timestampMs
        self.hand = hand
        self.face = face
    }
}

// MARK: - Live Compiled Binding (`compiled-binding.v1`)

public struct CompiledBindingTransfer: Codable, Equatable, Sendable {
    public var gain: Double
    public var deadzone: Double
    /// Active camera frame margin (0.0...0.35) so comfortable hand range reaches all 4 screen corners.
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
    /// Open feature path: e.g. "hand.index_tip", "hand.pinch", "eye.double_blink", "hand.trajectory_impulse"
    public var sourceFeature: String
    /// Open target action: e.g. "os.pointer_move", "os.pointer_click_drag", "os.click_at_gaze", "os.click_at_pointer", "overlay.ink_stroke"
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

    public init(schema: String = CompiledBinding.schemaVersion, bindings: [CompiledBinding]) {
        self.schema = schema
        self.bindings = bindings
    }

    public static func starter() -> CompiledBindingsDocument {
        CompiledBindingsDocument(bindings: [
            CompiledBinding(
                id: "hand-point-to-pointer",
                label: "Point finger to move cursor",
                enabled: true,
                sourceFeature: "hand.index_tip",
                targetAction: "os.pointer_move",
                transfer: CompiledBindingTransfer(gain: 1.0, deadzone: 0.0015, marginInset: 0.14, mirrorX: true, minCutoffHz: 1.5, beta: 0.03, fidelity: "assisted"),
                capabilityLevel: "L1_operate"
            ),
            CompiledBinding(
                id: "hand-pinch-to-click-drag",
                label: "Pinch to click and drag",
                enabled: true,
                sourceFeature: "hand.pinch",
                targetAction: "os.pointer_click_drag",
                transfer: CompiledBindingTransfer(gain: 1.0, deadzone: 0.0, marginInset: 0.14, mirrorX: true, fidelity: "actual", anticipateAbortSafe: true),
                capabilityLevel: "L1_operate"
            ),
            CompiledBinding(
                id: "eye-double-blink-to-click",
                label: "Double blink to click",
                enabled: true,
                sourceFeature: "eye.double_blink",
                targetAction: "os.click_at_gaze",
                transfer: CompiledBindingTransfer(fidelity: "assisted"),
                capabilityLevel: "L1_operate"
            ),
        ])
    }
}

/// Thread-safe DATA store for `~/.xdive/compiled-bindings.json`.
public final class CompiledBindingStore: @unchecked Sendable {
    public static let shared = CompiledBindingStore()
    public static let didChangeNotification = Notification.Name("ai.xdive.compiledBindings.didChange")

    private let lock = NSLock()
    private let fileURL: URL
    private var cached: CompiledBindingsDocument
    private var lastModDate: Date?
    public private(set) var lastSaveError: String?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/compiled-bindings.json")
        self.cached = CompiledBindingsDocument.starter()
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
        saveLocked(CompiledBindingsDocument.starter())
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
                cached = CompiledBindingsDocument.starter()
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

// MARK: - Hardware-Speed Direct Plane Command & Pure Mapper (Zero LLM in the 60 Hz Loop)

public enum DirectPlaneCommand: Equatable, Sendable {
    case movePointer(CGPoint)
    case mouseDown(CGPoint)
    case mouseDrag(CGPoint)
    case mouseUp(CGPoint)
    case click(CGPoint, count: Int)
}

/// Pure, deterministic 60-120 Hz Hardware-Speed Direct Plane mapper.
/// Translates `DynamicsFrame` through active `CompiledBinding` rules into instant OS commands:
/// - Mirrored active-zone mapping with corner reach margin
/// - Isotropic 1-Euro velocity-adaptive smoothing (steady precision + zero-lag fast motion)
/// - 80 ms pre-pinch rollback anchor so pinching fingers never twitch the cursor off a button
/// - Yield-to-physical-mouse (600 ms) so touching a trackpad/mouse always wins immediately
public final class DirectPlaneMapper: @unchecked Sendable {
    public var prePinchRollbackMs: Double = 80.0
    public var yieldToMouseDeltaPt: Double = 14.0
    public var yieldToMouseMs: Double = 600.0
    public var dragThresholdPt: Double = 10.0

    private struct PointerSample {
        let timeMs: Double
        let point: CGPoint
    }

    private var lastSourceID: String?
    private var filtered: CGPoint?
    private var velocity: CGPoint = .zero
    private var lastFilterMs: Double?
    private var history: [PointerSample] = []

    private var isPinchDown: Bool = false
    private var pinchAnchor: CGPoint?
    private var pinchEngageRawPoint: CGPoint?
    private var isDragging: Bool = false
    private var lastPostedPointer: CGPoint?
    private var yieldUntilMs: Double = -.infinity

    public init() {}

    /// Releases any currently held pinch-drag and returns a `.mouseUp` command so emergency stops never leave the mouse stuck down.
    public func releaseHeldMouseIfNeeded() -> DirectPlaneCommand? {
        guard isPinchDown, let pt = isDragging ? (filtered ?? pinchAnchor) : pinchAnchor else {
            isPinchDown = false
            isDragging = false
            pinchAnchor = nil
            pinchEngageRawPoint = nil
            return nil
        }
        isPinchDown = false
        isDragging = false
        pinchAnchor = nil
        pinchEngageRawPoint = nil
        lastPostedPointer = pt
        return .mouseUp(pt)
    }

    public func reset() {
        lastSourceID = nil
        filtered = nil
        velocity = .zero
        lastFilterMs = nil
        history.removeAll()
        isPinchDown = false
        pinchAnchor = nil
        pinchEngageRawPoint = nil
        isDragging = false
        lastPostedPointer = nil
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
        // Vision Y is bottom-left (0=bottom, 1=top); Quartz screen Y is top-left (0=top, height=bottom).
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

    /// Evaluates one `DynamicsFrame` against active `CompiledBinding`s at hardware rate.
    public func ingest(
        _ frame: DynamicsFrame,
        bindings: [CompiledBinding],
        screenBounds: CGRect,
        activeWindowBundleID: String? = nil,
        currentPhysicalMouse: CGPoint? = nil
    ) -> [DirectPlaneCommand] {
        let t = frame.timestampMs

        // Yield cleanly whenever the person moves their real trackpad/mouse.
        if let physical = currentPhysicalMouse, let last = lastPostedPointer {
            let moved = hypot(Double(physical.x - last.x), Double(physical.y - last.y))
            if moved >= yieldToMouseDeltaPt {
                yieldUntilMs = t + yieldToMouseMs
                lastPostedPointer = physical
            }
        }
        if t < yieldUntilMs {
            if isPinchDown, let anchor = pinchAnchor {
                isPinchDown = false
                isDragging = false
                pinchAnchor = nil
                return [.mouseUp(anchor)]
            }
            return []
        }

        let matching = bindings.filter { binding in
            guard binding.enabled else { return false }
            if let filter = binding.windowBundleFilter, !filter.isEmpty {
                return activeWindowBundleID?.caseInsensitiveCompare(filter) == .orderedSame
            }
            return true
        }

        var commands: [DirectPlaneCommand] = []

        // Switching camera/visual sources resets per-source smoothing & gesture history cleanly.
        if let prevSource = lastSourceID, prevSource != frame.sourceID {
            if let up = releaseHeldMouseIfNeeded() {
                commands.append(up)
            }
            filtered = nil
            velocity = .zero
            lastFilterMs = nil
            history.removeAll()
        }
        lastSourceID = frame.sourceID

        guard let hand = frame.hand else {
            // If hand leaves camera while dragging, release cleanly so nothing gets stuck.
            if let up = releaseHeldMouseIfNeeded() {
                commands.append(up)
            }
            return commands
        }

        let moveBinding = matching.first { $0.sourceFeature == "hand.index_tip" && $0.targetAction == "os.pointer_move" }
        let pinchBinding = matching.first { $0.sourceFeature == "hand.pinch" && $0.targetAction == "os.pointer_click_drag" }

        var pointerNow: CGPoint?
        if let moveBinding {
            let raw = Self.mapNormalizedToScreen(hand.indexTip, screenBounds: screenBounds, transfer: moveBinding.transfer)
            let smooth = oneEuroFilter(raw, atMs: t, minCutoffHz: moveBinding.transfer.minCutoffHz, beta: moveBinding.transfer.beta)
            pointerNow = smooth
            history.append(PointerSample(timeMs: t, point: smooth))
            let cutoff = t - 500.0
            if let keepFrom = history.firstIndex(where: { $0.timeMs >= cutoff }), keepFrom > 0 {
                history.removeFirst(keepFrom)
            }
        }

        // Pinch-to-click / drag with 80 ms pre-pinch rollback anchor so thumb+index closing never jerks the click.
        // Drag distance is measured from the pinch-engage tip position (NOT the rolled-back anchor) so a stationary click never turns into a drag.
        if pinchBinding != nil {
            let current = pointerNow ?? currentPhysicalMouse ?? filtered
            if hand.isPinching && !isPinchDown {
                if let fallback = current {
                    let anchor = rollbackPoint(beforeMs: t - prePinchRollbackMs) ?? fallback
                    isPinchDown = true
                    isDragging = false
                    pinchAnchor = anchor
                    pinchEngageRawPoint = fallback
                    lastPostedPointer = anchor
                    commands.append(.mouseDown(anchor))
                }
            } else if hand.isPinching && isPinchDown {
                if let pt = current, let engagePt = pinchEngageRawPoint {
                    let dist = hypot(Double(pt.x - engagePt.x), Double(pt.y - engagePt.y))
                    if isDragging || dist >= dragThresholdPt {
                        isDragging = true
                        lastPostedPointer = pt
                        commands.append(.mouseDrag(pt))
                    }
                }
            } else if !hand.isPinching && isPinchDown {
                let releasePt = isDragging ? (current ?? pinchAnchor) : pinchAnchor
                isPinchDown = false
                isDragging = false
                pinchAnchor = nil
                pinchEngageRawPoint = nil
                if let releasePt {
                    lastPostedPointer = releasePt
                    commands.append(.mouseUp(releasePt))
                }
            }
        }

        // Move pointer when not holding a stationary pinch click.
        if let pt = pointerNow, !isPinchDown {
            let minDelta = (moveBinding?.transfer.deadzone ?? 0.0) * Double(max(screenBounds.width, screenBounds.height))
            let delta = lastPostedPointer.map { hypot(Double(pt.x - $0.x), Double(pt.y - $0.y)) } ?? .greatestFiniteMagnitude
            if delta >= max(0.5, minDelta) {
                lastPostedPointer = pt
                commands.append(.movePointer(pt))
            }
        }

        return commands
    }

    private func rollbackPoint(beforeMs targetMs: Double) -> CGPoint? {
        guard !history.isEmpty else { return nil }
        if let older = history.last(where: { $0.timeMs <= targetMs }) {
            return older.point
        }
        return history.first?.point
    }

    private func oneEuroFilter(_ point: CGPoint, atMs timeMs: Double, minCutoffHz: Double, beta: Double) -> CGPoint {
        guard let prev = filtered, let prevMs = lastFilterMs else {
            filtered = point
            velocity = .zero
            lastFilterMs = timeMs
            return point
        }
        let dtSec = (timeMs - prevMs) / 1000.0
        guard dtSec > 1e-6 else { return prev }
        lastFilterMs = timeMs

        let vx = Double(point.x - prev.x) / dtSec
        let vy = Double(point.y - prev.y) / dtSec
        let rawSpeed = hypot(vx, vy)
        if rawSpeed >= 1800.0 {
            filtered = point
            velocity = CGPoint(x: vx, y: vy)
            return point
        }

        func alpha(_ cutoffHz: Double) -> Double {
            let tau = 1.0 / (2.0 * Double.pi * max(1e-4, cutoffHz))
            return 1.0 / (1.0 + tau / max(1e-6, dtSec))
        }

        let aD = alpha(1.0)
        let dx = aD * vx + (1.0 - aD) * Double(velocity.x)
        let dy = aD * vy + (1.0 - aD) * Double(velocity.y)
        velocity = CGPoint(x: dx, y: dy)

        let speed = hypot(dx, dy)
        let a = alpha(minCutoffHz + beta * speed)
        let out = CGPoint(
            x: a * Double(point.x) + (1.0 - a) * Double(prev.x),
            y: a * Double(point.y) + (1.0 - a) * Double(prev.y)
        )
        filtered = out
        return out
    }
}
