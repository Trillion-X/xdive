import CoreGraphics
import Foundation

/// Open-DATA kinematic, ink, scroll, and perception transfer primitives for the 60-120 Hz Hardware-Speed Direct Plane.
///
/// Zero closed input enums (`DirectTransferInput` deleted) and zero closed action enums (`DirectTransferAction` deleted):
/// every transfer reads open `featureKey: String` values from `DynamicsFrame.allSignals()` and emits open `DirectPlaneAction`.

public struct InkStrokePoint: Equatable, Sendable {
    /// Quartz point in the destination's coordinate space.
    public let position: CGPoint
    public let timestampMs: Double
}

private let maximumSampleGapMs = 80.0

private func smoothingAlpha(cutoffHz: Double, elapsedSeconds: Double) -> Double {
    elapsedSeconds / (elapsedSeconds + 1 / (2 * Double.pi * cutoffHz))
}

private func unitInterval(_ value: Double) -> Double {
    min(1, max(0, value))
}

private extension CGPoint {
    var transferIsFinite: Bool { x.isFinite && y.isFinite }
    var transferLength: Double { hypot(Double(x), Double(y)) }

    func displacement(from other: CGPoint) -> CGPoint {
        CGPoint(x: x - other.x, y: y - other.y)
    }

    func dot(_ other: CGPoint) -> Double {
        Double(x * other.x + y * other.y)
    }

    func blended(toward other: CGPoint, fraction: Double) -> CGPoint {
        CGPoint(x: x + (other.x - x) * fraction, y: y + (other.y - y) * fraction)
    }
}

private extension CGRect {
    var isUsableTransferBounds: Bool {
        origin.transferIsFinite && width.isFinite && height.isFinite &&
            maxX.isFinite && maxY.isFinite && width > 0 && height > 0
    }
}

// MARK: - 1. Anticipatory Continuous Impulse Detector (Open Feature Keys + Fidelity Spectrum)

public struct AnticipatoryImpulseDetector: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case preparing
        case accelerating
        case peakContact
        case cooldown
    }

    public struct Prediction: Equatable, Sendable {
        public let vector: CGVector
        /// Time until threshold crossing under the latest measured acceleration.
        public let estimatedLeadMs: Double?
    }

    private struct Sample: Sendable {
        let timeMs: Double
        let origin: CGPoint
        let tip: CGPoint
        let velocity: CGPoint

        var speed: Double { velocity.transferLength }
    }

    public private(set) var phase: Phase = .idle
    public private(set) var prediction: Prediction?
    public let fidelityValue: Double
    public let anticipateAbortSafe: Bool
    public let positionFeatureKey: String
    public let tipFeatureKey: String
    public let velocityFeatureKey: String

    private let preparationSpeed: Double
    private let contactSpeed: Double
    private let restSpeed: Double
    private let cooldownMs: Double
    private let abortDecelerationRatio: Double
    private let accelerationThreshold: Double

    private var sourceID: String?
    private var lastFrameMs: Double?
    private var previous: Sample?
    private var preparationDirection: CGPoint?
    private var firstLeadEstimateMs: Double?
    private var contactMs: Double?
    private var needsRest = false

    public init(
        positionFeatureKey: String,
        tipFeatureKey: String? = nil,
        velocityFeatureKey: String? = nil,
        fidelityValue: Double = 0.0,
        anticipateAbortSafe: Bool = true,
        preparationSpeed: Double = 0.55,
        contactSpeed: Double = 1.85,
        restSpeed: Double = 0.35,
        cooldownMs: Double = 140.0,
        abortDecelerationRatio: Double = 0.85,
        accelerationThreshold: Double = 4.0
    ) {
        self.positionFeatureKey = positionFeatureKey
        self.tipFeatureKey = tipFeatureKey ?? positionFeatureKey
        self.velocityFeatureKey = velocityFeatureKey ?? "\(positionFeatureKey).velocity"
        self.fidelityValue = unitInterval(fidelityValue.isFinite ? fidelityValue : 0)
        self.anticipateAbortSafe = anticipateAbortSafe
        self.preparationSpeed = max(0.05, preparationSpeed)
        self.contactSpeed = max(self.preparationSpeed + 0.1, contactSpeed)
        self.restSpeed = max(0.05, min(restSpeed, self.preparationSpeed * 0.9))
        self.cooldownMs = max(0, cooldownMs)
        self.abortDecelerationRatio = unitInterval(abortDecelerationRatio)
        self.accelerationThreshold = max(0.1, accelerationThreshold)
    }

    public mutating func reset() {
        phase = .idle
        prediction = nil
        sourceID = nil
        lastFrameMs = nil
        previous = nil
        preparationDirection = nil
        firstLeadEstimateMs = nil
        contactMs = nil
        needsRest = false
    }

    /// Evaluates continuous 60-120 Hz kinematics from ANY open feature keys in `frame.allSignals()`
    /// and emits an open-DATA `DirectPlaneAction` with `payload: .impulse(...)` at contact (zero false commit on abort).
    public mutating func ingest(
        _ frame: DynamicsFrame,
        targetActionID: String,
        bindingID: String = "",
        intendedTarget: CGPoint? = nil
    ) -> [DirectPlaneAction] {
        let now = frame.timestampMs
        guard now.isFinite else { return [] }
        if sourceID != nil, sourceID != frame.sourceID {
            reset()
        }
        if let lastFrameMs, now <= lastFrameMs { return [] }
        sourceID = frame.sourceID
        let gap = lastFrameMs.map { now - $0 }
        lastFrameMs = now

        let signals = frame.allSignals()
        guard case .vec2(let originPt)? = signals[positionFeatureKey], originPt.transferIsFinite else {
            interruptTracking()
            return []
        }
        let tipPt: CGPoint = {
            if case .vec2(let t)? = signals[tipFeatureKey], t.transferIsFinite { return t }
            return originPt
        }()

        if let gap, gap > maximumSampleGapMs {
            interruptTracking()
        }

        let velocity: CGPoint
        if case .vec2(let explicitVel)? = signals[velocityFeatureKey], explicitVel.transferIsFinite, explicitVel.transferLength > 0 {
            velocity = explicitVel
        } else if let previous {
            let elapsed = (now - previous.timeMs) / 1000
            if elapsed > 0 {
                let delta = originPt.displacement(from: previous.origin)
                velocity = CGPoint(x: delta.x / elapsed, y: delta.y / elapsed)
            } else {
                velocity = .zero
            }
        } else {
            velocity = .zero
        }
        guard velocity.transferIsFinite else {
            interruptTracking()
            return []
        }

        let sample = Sample(timeMs: now, origin: originPt, tip: tipPt, velocity: velocity)
        let speed = sample.speed
        let previousSample = previous
        previous = sample

        if phase == .peakContact {
            phase = .cooldown
        }

        if phase == .cooldown {
            let elapsed = contactMs.map { now - $0 } ?? cooldownMs
            if elapsed >= cooldownMs && speed <= restSpeed {
                returnToIdle()
            }
            return []
        }

        if needsRest {
            if speed <= restSpeed { needsRest = false }
            return []
        }

        let acceleration: Double
        if let previousSample {
            let elapsed = (now - previousSample.timeMs) / 1000
            acceleration = elapsed > 0 ? (speed - previousSample.speed) / elapsed : 0
        } else {
            acceleration = 0
        }

        switch phase {
        case .idle:
            if speed >= preparationSpeed {
                phase = .preparing
                preparationDirection = CGPoint(x: velocity.x / speed, y: velocity.y / speed)
                prediction = nil
                firstLeadEstimateMs = nil
            }
            return []

        case .preparing:
            if speed < restSpeed {
                returnToIdle()
                return []
            }
            guard let previousSample else { return [] }
            let reversed = preparationDirection.map { velocity.dot($0) < 0 } ?? false
            let acceleratingForward = speed >= contactSpeed ||
                (reversed && speed >= preparationSpeed) ||
                (acceleration >= accelerationThreshold && speed > previousSample.speed)
            if acceleratingForward {
                phase = .accelerating
                updatePrediction(for: sample, acceleration: acceleration, target: intendedTarget)
                return checkContact(sample: sample, previous: previousSample, targetActionID: targetActionID, bindingID: bindingID, target: intendedTarget)
            }
            if speed < previousSample.speed * abortDecelerationRatio {
                returnToIdle()
                needsRest = true
            }
            return []

        case .accelerating:
            guard let previousSample else {
                returnToIdle()
                return []
            }
            let reversed = velocity.dot(previousSample.velocity) <= 0
            if speed < restSpeed {
                returnToIdle()
                needsRest = true
                return []
            }
            if reversed {
                if speed >= preparationSpeed {
                    preparationDirection = CGPoint(x: -velocity.x / speed, y: -velocity.y / speed)
                    firstLeadEstimateMs = nil
                    updatePrediction(for: sample, acceleration: acceleration, target: intendedTarget)
                    return checkContact(sample: sample, previous: previousSample, targetActionID: targetActionID, bindingID: bindingID, target: intendedTarget)
                }
                returnToIdle()
                needsRest = true
                return []
            }
            if anticipateAbortSafe && speed < contactSpeed && speed < previousSample.speed * abortDecelerationRatio {
                returnToIdle()
                needsRest = true
                return []
            }
            updatePrediction(for: sample, acceleration: acceleration, target: intendedTarget)
            return checkContact(sample: sample, previous: previousSample, targetActionID: targetActionID, bindingID: bindingID, target: intendedTarget)

        case .peakContact, .cooldown:
            return []
        }
    }

    private mutating func updatePrediction(for sample: Sample, acceleration: Double, target: CGPoint?) {
        let vector = outputVector(for: sample, target: target)
        let leadMs: Double?
        if sample.speed >= contactSpeed {
            leadMs = 0
        } else if acceleration > 0 {
            leadMs = ((contactSpeed - sample.speed) / acceleration) * 1000
            if firstLeadEstimateMs == nil { firstLeadEstimateMs = sample.timeMs }
        } else {
            leadMs = nil
        }
        prediction = Prediction(vector: vector, estimatedLeadMs: leadMs)
    }

    private mutating func checkContact(
        sample: Sample,
        previous: Sample,
        targetActionID: String,
        bindingID: String,
        target: CGPoint?
    ) -> [DirectPlaneAction] {
        guard sample.speed >= contactSpeed else { return [] }
        if anticipateAbortSafe && sample.speed < previous.speed * abortDecelerationRatio {
            returnToIdle()
            needsRest = true
            return []
        }
        let vector = outputVector(for: sample, target: target)
        let lead = firstLeadEstimateMs.map { max(0, sample.timeMs - $0) } ?? 0
        phase = .peakContact
        contactMs = sample.timeMs
        prediction = Prediction(vector: vector, estimatedLeadMs: 0)
        return [
            DirectPlaneAction(
                actionID: targetActionID,
                phase: "trigger",
                payload: .impulse(origin: sample.origin, vector: vector, magnitude: sample.speed, leadMs: lead),
                bindingID: bindingID
            )
        ]
    }

    private mutating func returnToIdle() {
        phase = .idle
        prediction = nil
        preparationDirection = nil
        firstLeadEstimateMs = nil
        contactMs = nil
    }

    private mutating func interruptTracking() {
        previous = nil
        if contactMs != nil {
            phase = .cooldown
        } else if phase != .idle {
            returnToIdle()
            needsRest = true
        }
    }

    private func outputVector(for sample: Sample, target: CGPoint?) -> CGVector {
        let measured = CGVector(dx: sample.velocity.x, dy: sample.velocity.y)
        guard fidelityValue > 0, let target, target.transferIsFinite else { return measured }
        let intended = target.displacement(from: sample.tip)
        guard intended.transferLength > 0, intended.transferLength.isFinite else { return measured }

        let actualAngle = atan2(Double(measured.dy), Double(measured.dx))
        let intendedAngle = atan2(Double(intended.y), Double(intended.x))
        let turn = intendedAngle - actualAngle
        let angle = actualAngle + fidelityValue * atan2(sin(turn), cos(turn))
        return CGVector(dx: sample.speed * cos(angle), dy: sample.speed * sin(angle))
    }
}

// MARK: - 2. Continuous Reversible Ink Transfer (Open Feature Key -> Open DirectPlaneAction)

public struct ContinuousInkTransfer: Sendable {
    private struct Stroke: Sendable {
        let routeID: String
        let id: UInt64
    }

    private struct Sample: Sendable {
        let time: Double
        let raw: CGPoint
        let filtered: CGPoint
        let derivative: CGPoint
    }

    private let undoLimit: Int
    private let transfer: CompiledBindingTransfer
    private var completed: [Stroke] = []
    private var active: Stroke?
    private var lastSample: Sample?
    private var lastFrameTime: Double?
    private var nextID: UInt64 = 1
    private var sourceID: String?
    private var lastFeatureKey: String?
    private var lastBounds: CGRect?

    public init(transfer: CompiledBindingTransfer = .init(), undoLimit: Int = 64) {
        self.transfer = transfer
        self.undoLimit = max(0, undoLimit)
    }

    /// Streams smoothed points from ANY 2D feature key in `frame.allSignals()` into ANY `targetActionID` / `routeID`.
    public mutating func ingest(
        _ frame: DynamicsFrame,
        featureKey: String,
        targetActionID: String,
        bindingID: String = "",
        engaged: Bool,
        routeID: String,
        screenBounds: CGRect,
        isScreenSpace: Bool = false
    ) -> [DirectPlaneAction] {
        var actions: [DirectPlaneAction] = []
        let time = frame.timestampMs
        guard time.isFinite else { return [] }
        if sourceID == frame.sourceID, let lastFrameTime, time <= lastFrameTime { return [] }

        let gap = lastFrameTime.map { time - $0 }
        let inputChanged = sourceID != nil && (
            sourceID != frame.sourceID || lastFeatureKey != featureKey || lastBounds != screenBounds
        )
        let routeChanged = active.map { $0.routeID != routeID } ?? false
        if inputChanged || routeChanged || (gap.map { $0 > maximumSampleGapMs } ?? false) {
            if let closed = finishActiveStroke(targetActionID: targetActionID, bindingID: bindingID) {
                actions.append(closed)
            }
            lastSample = nil
        }

        sourceID = frame.sourceID
        lastFeatureKey = featureKey
        lastBounds = screenBounds
        lastFrameTime = time

        guard engaged, let rawPoint = rawPosition(from: frame, featureKey: featureKey, in: screenBounds, isScreenSpace: isScreenSpace) else {
            if let closed = finishActiveStroke(targetActionID: targetActionID, bindingID: bindingID) {
                actions.append(closed)
            }
            lastSample = nil
            return actions
        }

        let smoothed = smooth(rawPoint, at: time)
        if let active {
            actions.append(DirectPlaneAction(
                actionID: targetActionID,
                phase: "append",
                payload: .vec2(smoothed),
                bindingID: bindingID,
                routeID: active.routeID,
                metadata: ["stroke_id": Double(active.id), "timestamp_ms": time]
            ))
        } else {
            let stroke = Stroke(routeID: routeID, id: nextID)
            nextID &+= 1
            active = stroke
            actions.append(DirectPlaneAction(
                actionID: targetActionID,
                phase: "begin",
                payload: .vec2(smoothed),
                bindingID: bindingID,
                routeID: stroke.routeID,
                metadata: ["stroke_id": Double(stroke.id), "timestamp_ms": time]
            ))
        }
        return actions
    }

    public mutating func cancelActiveStroke(targetActionID: String, bindingID: String = "") -> DirectPlaneAction? {
        guard let stroke = active else { return nil }
        active = nil
        lastSample = nil
        return DirectPlaneAction(
            actionID: targetActionID,
            phase: "remove",
            payload: .discrete("cancel"),
            bindingID: bindingID,
            routeID: stroke.routeID,
            metadata: ["stroke_id": Double(stroke.id)]
        )
    }

    public mutating func undo(targetActionID: String, bindingID: String = "") -> DirectPlaneAction? {
        if let cancelled = cancelActiveStroke(targetActionID: targetActionID, bindingID: bindingID) {
            return cancelled
        }
        guard let stroke = completed.popLast() else { return nil }
        return DirectPlaneAction(
            actionID: targetActionID,
            phase: "remove",
            payload: .discrete("undo"),
            bindingID: bindingID,
            routeID: stroke.routeID,
            metadata: ["stroke_id": Double(stroke.id)]
        )
    }

    public var undoCount: Int { completed.count + (active == nil ? 0 : 1) }

    public mutating func reset() {
        completed.removeAll()
        active = nil
        lastSample = nil
        lastFrameTime = nil
        sourceID = nil
        lastFeatureKey = nil
        lastBounds = nil
    }

    private mutating func finishActiveStroke(targetActionID: String, bindingID: String) -> DirectPlaneAction? {
        guard let stroke = active else { return nil }
        active = nil
        if undoLimit > 0 {
            completed.append(stroke)
            if completed.count > undoLimit {
                completed.removeFirst(completed.count - undoLimit)
            }
        }
        return DirectPlaneAction(
            actionID: targetActionID,
            phase: "end",
            payload: .discrete("end"),
            bindingID: bindingID,
            routeID: stroke.routeID,
            metadata: ["stroke_id": Double(stroke.id)]
        )
    }

    private func rawPosition(from frame: DynamicsFrame, featureKey: String, in bounds: CGRect, isScreenSpace: Bool) -> CGPoint? {
        guard bounds.isUsableTransferBounds,
              case .vec2(let pt)? = frame.allSignals()[featureKey],
              pt.transferIsFinite else { return nil }
        if isScreenSpace {
            return CGPoint(
                x: min(bounds.maxX, max(bounds.minX, pt.x)),
                y: min(bounds.maxY, max(bounds.minY, pt.y))
            )
        }
        return DirectPlaneMapper.mapNormalizedToScreen(pt, screenBounds: bounds, transfer: transfer)
    }

    private mutating func smooth(_ raw: CGPoint, at time: Double) -> CGPoint {
        guard let previous = lastSample else {
            lastSample = Sample(time: time, raw: raw, filtered: raw, derivative: .zero)
            return raw
        }
        let elapsed = (time - previous.time) / 1000
        guard elapsed > 0 else { return previous.filtered }
        let delta = raw.displacement(from: previous.raw)
        let instantaneous = CGPoint(x: delta.x / elapsed, y: delta.y / elapsed)
        let derivative = previous.derivative.blended(
            toward: instantaneous,
            fraction: smoothingAlpha(cutoffHz: 1, elapsedSeconds: elapsed)
        )
        let cutoff = max(0.01, transfer.minCutoffHz) + max(0, transfer.beta) * derivative.transferLength
        let filtered = previous.filtered.blended(
            toward: raw,
            fraction: smoothingAlpha(cutoffHz: cutoff, elapsedSeconds: elapsed)
        )
        lastSample = Sample(time: time, raw: raw, filtered: filtered, derivative: derivative)
        return filtered
    }
}

// MARK: - 3. Continuous Scroll & Perception Level Transfer (Open Feature Keys -> Open DirectPlaneAction)

public struct ContinuousScrollAndPerceptionTransfer: Sendable {
    public struct Levels: Equatable, Sendable {
        public let volume: Double
        public let balance: Double
        public let scale: Double
        public let isolation: Double

        public init(volume: Double, balance: Double, scale: Double, isolation: Double) {
            self.volume = volume.isFinite ? unitInterval(volume) : 0
            self.balance = balance.isFinite ? min(1, max(-1, balance)) : 0
            self.scale = scale.isFinite && scale > 0 ? scale : 1
            self.isolation = isolation.isFinite ? unitInterval(isolation) : 0
        }
    }

    public struct Routes: Equatable, Sendable {
        public let audio: String?
        public let display: String?

        public init(audio: String? = nil, display: String? = nil) {
            self.audio = audio
            self.display = display
        }
    }

    public private(set) var levels: Levels
    private let scrollPointsPerUnit: Double
    private let scrollDeadzone: Double
    private var routes = Routes()
    private var sourceID: String?
    private var lastTime: Double?
    private var lastFeatureKey: String?
    private var lastPositionY: CGFloat?
    private var lastBounds: CGRect?
    private var filteredVelocity = 0.0
    private var accumulatedScroll = 0.0
    private var tickElapsed = 0.0
    private var levelElapsed = 0.0

    public init(
        initialLevels: Levels = Levels(volume: 0.7, balance: 0, scale: 1, isolation: 0),
        scrollPointsPerUnit: Double = 420,
        scrollDeadzone: Double = 0.08
    ) {
        self.levels = initialLevels
        self.scrollPointsPerUnit = max(1, scrollPointsPerUnit)
        self.scrollDeadzone = max(0, scrollDeadzone)
    }

    public mutating func reset() {
        sourceID = nil
        lastTime = nil
        lastFeatureKey = nil
        lastPositionY = nil
        lastBounds = nil
        filteredVelocity = 0
        accumulatedScroll = 0
        tickElapsed = 0
        levelElapsed = 0
    }

    /// Evaluates continuous scroll from ANY velocity/position feature key AND smooth perception level controls.
    /// Emits open-DATA `DirectPlaneAction`s with caller-supplied DATA `targetActionID`s (zero hardcoded strings!).
    public mutating func ingest(
        _ frame: DynamicsFrame,
        scrollFeatureKey: String? = nil,
        scrollIsScreenSpace: Bool = false,
        scrollTargetActionID: String = "os.scroll",
        scrollEngaged: Bool = false,
        screenBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900),
        targetLevels: Levels? = nil,
        routes: Routes? = nil,
        audioTargetActionID: String = "perception.audio_level",
        displayTargetActionID: String = "perception.display_route",
        bindingID: String = ""
    ) -> [DirectPlaneAction] {
        let now = frame.timestampMs
        guard now.isFinite else { return [] }
        if sourceID != nil, sourceID != frame.sourceID {
            clearScrollState()
            lastTime = nil
        }
        if let lastTime, now <= lastTime { return [] }

        let gapMs = lastTime.map { now - $0 }
        sourceID = frame.sourceID
        lastTime = now

        var actions: [DirectPlaneAction] = []
        let elapsedSeconds = gapMs.map { $0 <= maximumSampleGapMs ? $0 / 1000 : 0 } ?? 0

        if let scrollFeatureKey, scrollEngaged {
            if let scroll = stepScroll(
                frame: frame,
                featureKey: scrollFeatureKey,
                isScreenSpace: scrollIsScreenSpace,
                screenBounds: screenBounds,
                elapsedSeconds: elapsedSeconds,
                targetActionID: scrollTargetActionID,
                bindingID: bindingID
            ) {
                actions.append(scroll)
            }
        } else {
            clearScrollState()
        }

        let previousRoutes = self.routes
        if let routes { self.routes = routes }

        let audioChanged = self.routes.audio != previousRoutes.audio && self.routes.audio != nil
        let displayChanged = self.routes.display != previousRoutes.display && self.routes.display != nil
        let previousLevels = levels

        if let targetLevels {
            let alpha = elapsedSeconds > 0 ? smoothingAlpha(cutoffHz: 10, elapsedSeconds: elapsedSeconds) : 1
            levels = Levels(
                volume: levels.volume + (targetLevels.volume - levels.volume) * alpha,
                balance: levels.balance + (targetLevels.balance - levels.balance) * alpha,
                scale: levels.scale + (targetLevels.scale - levels.scale) * alpha,
                isolation: levels.isolation + (targetLevels.isolation - levels.isolation) * alpha
            )
        }

        let audioMoved = abs(levels.volume - previousLevels.volume) > 0.001 || abs(levels.balance - previousLevels.balance) > 0.001
        let displayMoved = abs(levels.scale - previousLevels.scale) > 0.001 || abs(levels.isolation - previousLevels.isolation) > 0.001
        let routeSwitched = audioChanged || displayChanged
        levelElapsed += elapsedSeconds
        let emitLevels = routeSwitched || levelElapsed >= (1.0 / 60.0) - 0.0005

        if emitLevels {
            if let audioRoute = self.routes.audio, audioChanged || audioMoved {
                actions.append(DirectPlaneAction(
                    actionID: audioTargetActionID,
                    phase: "state",
                    payload: .stream(id: audioRoute, values: [levels.volume, levels.balance]),
                    bindingID: bindingID,
                    routeID: audioRoute,
                    metadata: ["volume": levels.volume, "balance": levels.balance]
                ))
            }
            if let displayRoute = self.routes.display, displayChanged || displayMoved {
                actions.append(DirectPlaneAction(
                    actionID: displayTargetActionID,
                    phase: "state",
                    payload: .stream(id: displayRoute, values: [levels.scale, levels.isolation]),
                    bindingID: bindingID,
                    routeID: displayRoute,
                    metadata: ["scale": levels.scale, "isolation": levels.isolation]
                ))
            }
            if routeSwitched || audioMoved || displayMoved {
                levelElapsed = 0
            }
        }

        return actions
    }

    private mutating func stepScroll(
        frame: DynamicsFrame,
        featureKey: String,
        isScreenSpace: Bool,
        screenBounds: CGRect,
        elapsedSeconds: Double,
        targetActionID: String,
        bindingID: String
    ) -> DirectPlaneAction? {
        if lastFeatureKey != featureKey || lastBounds != screenBounds || elapsedSeconds == 0 {
            clearScrollState()
        }
        lastFeatureKey = featureKey
        lastBounds = screenBounds

        let signals = frame.allSignals()
        let rawVelocity: Double?
        switch signals[featureKey] {
        case .scalar(let s) where s.isFinite:
            rawVelocity = s
        case .vec2(let pt) where pt.transferIsFinite:
            if isScreenSpace {
                guard screenBounds.isUsableTransferBounds else {
                    clearScrollState()
                    return nil
                }
                let previous = lastPositionY
                lastPositionY = pt.y
                if let previous, elapsedSeconds > 0 {
                    rawVelocity = Double(previous - pt.y) / Double(screenBounds.height) / elapsedSeconds
                } else {
                    rawVelocity = nil
                }
            } else {
                // Normalized velocity vector directly (e.g. hand.velocity) or position delta
                rawVelocity = Double(pt.y)
            }
        default:
            clearScrollState()
            return nil
        }

        guard let rawVelocity, rawVelocity.isFinite else { return nil }
        guard elapsedSeconds > 0 else { return nil }

        let alpha = smoothingAlpha(cutoffHz: 12, elapsedSeconds: elapsedSeconds)
        filteredVelocity += (rawVelocity - filteredVelocity) * alpha
        if abs(filteredVelocity) < scrollDeadzone {
            filteredVelocity = 0
            accumulatedScroll = 0
            return nil
        }

        let trimmed = filteredVelocity > 0 ? filteredVelocity - scrollDeadzone : filteredVelocity + scrollDeadzone
        accumulatedScroll += trimmed * scrollPointsPerUnit * elapsedSeconds
        tickElapsed += elapsedSeconds
        guard tickElapsed >= (1.0 / 60.0) - 0.0005, abs(accumulatedScroll) >= 0.01 else { return nil }

        let delta = accumulatedScroll
        accumulatedScroll = 0
        tickElapsed = 0
        return DirectPlaneAction(
            actionID: targetActionID,
            phase: "trigger",
            payload: .scalar(delta),
            bindingID: bindingID,
            metadata: ["delta_y": delta]
        )
    }

    private mutating func clearScrollState() {
        lastFeatureKey = nil
        lastPositionY = nil
        lastBounds = nil
        filteredVelocity = 0
        accumulatedScroll = 0
        tickElapsed = 0
    }
}
