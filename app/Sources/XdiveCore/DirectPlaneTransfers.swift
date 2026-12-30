import CoreGraphics
import Foundation

public enum DirectTransferInput: Equatable, Sendable {
    case hand
    case gaze
}

public struct InkStrokePoint: Equatable, Sendable {
    /// Quartz point in the destination's coordinate space.
    public let position: CGPoint
    public let timestampMs: Double
}

public enum DirectTransferAction: Equatable, Sendable {
    /// Origin and velocity use Vision coordinates. Magnitude is speed in normalized units per second.
    /// Lead is the elapsed time since the first pre-contact threshold estimate, or zero if unavailable.
    case impulseVector(origin: CGPoint, vector: CGVector, magnitude: Double, leadMs: Double)
    case beginInk(routeID: String, strokeID: UInt64, point: InkStrokePoint)
    case appendInk(routeID: String, strokeID: UInt64, point: InkStrokePoint)
    case endInk(routeID: String, strokeID: UInt64)
    case removeInk(routeID: String, strokeID: UInt64)
    /// Positive deltas scroll upward. Deltas are in points and may be fractional.
    case scroll(deltaY: Double)
    case audioLevel(routeID: String, volume: Double, balance: Double)
    case displayRoute(routeID: String, scale: Double, isolation: Double)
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

public struct AnticipatoryImpulseDetector: Sendable {
    public static let sourceFeature = "hand.trajectory_impulse"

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
        let wrist: CGPoint
        let tip: CGPoint
        let velocity: CGPoint

        var speed: Double { velocity.transferLength }
    }

    public private(set) var phase: Phase = .idle
    public private(set) var prediction: Prediction?
    public let fidelityValue: Double
    public let anticipateAbortSafe: Bool

    private let preparationSpeed: Double
    private let contactSpeed: Double
    private var sourceID: String?
    private var previous: Sample?
    private var lastFrameTime: Double?
    private var phasePeakSpeed = 0.0
    private var preparation: Sample?
    private var firstPredictionMs: Double?
    private var contactMs: Double?
    private var needsRest = false

    /// Speed thresholds are in normalized Vision units per second.
    public init(
        fidelityValue: Double = 0,
        anticipateAbortSafe: Bool = true,
        preparationSpeed: Double = 0.25,
        contactSpeed: Double = 2.0
    ) {
        self.fidelityValue = fidelityValue.isFinite ? unitInterval(fidelityValue) : 0
        self.anticipateAbortSafe = anticipateAbortSafe
        self.preparationSpeed = preparationSpeed.isFinite && preparationSpeed > 0 && preparationSpeed < Double.greatestFiniteMagnitude / 2
            ? preparationSpeed : 0.25
        self.contactSpeed = contactSpeed.isFinite && contactSpeed > self.preparationSpeed
            ? contactSpeed : max(2, self.preparationSpeed * 2)
    }

    /// Accepts existing compiled bindings while allowing a numeric fidelity override.
    public init(transfer: CompiledBindingTransfer, fidelityValue: Double? = nil) {
        let bindingFidelity: Double
        switch transfer.fidelity {
        case "actual": bindingFidelity = 0
        case "intended": bindingFidelity = 1
        default: bindingFidelity = 0.5
        }
        self.init(
            fidelityValue: fidelityValue ?? bindingFidelity,
            anticipateAbortSafe: transfer.anticipateAbortSafe
        )
    }

    public mutating func reset() {
        sourceID = nil
        previous = nil
        lastFrameTime = nil
        contactMs = nil
        returnToIdle()
        needsRest = false
    }

    /// Call for each 60-120 Hz frame. Supply a gaze or target point in the same normalized
    /// Vision space as the hand. Convert screen-space gaze at the binding boundary.
    public mutating func ingest(_ frame: DynamicsFrame, intendedTarget: CGPoint? = nil) -> DirectTransferAction? {
        if sourceID != frame.sourceID {
            reset()
            sourceID = frame.sourceID
        }
        let time = frame.timestampMs
        guard time.isFinite, lastFrameTime.map({ time > $0 }) ?? true else { return nil }
        lastFrameTime = time
        if let last = previous, time - last.timeMs > maximumSampleGapMs {
            interruptTracking()
        }
        guard let hand = frame.hand, hand.velocity.transferIsFinite, hand.velocity.transferLength.isFinite,
              hand.wrist.transferIsFinite, hand.indexTip.transferIsFinite else {
            interruptTracking()
            return nil
        }

        let sample = Sample(timeMs: time, wrist: hand.wrist, tip: hand.indexTip, velocity: hand.velocity)
        let last = previous
        previous = sample

        if let contact = contactMs {
            phase = .cooldown
            guard time - contact >= 100, sample.speed < preparationSpeed else { return nil }
            contactMs = nil
            returnToIdle()
        }

        if needsRest {
            needsRest = sample.speed >= preparationSpeed
            return nil
        }

        switch phase {
        case .idle:
            guard sample.speed >= preparationSpeed, sample.speed < contactSpeed else { return nil }
            preparation = sample
            phase = .preparing
            phasePeakSpeed = sample.speed
            prediction = Prediction(vector: CGVector(dx: -sample.velocity.x, dy: -sample.velocity.y), estimatedLeadMs: nil)
        case .preparing, .accelerating:
            guard let start = preparation, let last else { return nil }
            guard time - start.timeMs <= 500 else {
                abort(atSpeed: sample.speed)
                return nil
            }

            if phase == .preparing {
                // Require a direction reversal and corroborating movement from the wrist or tip.
                let wristMotion = sample.wrist.displacement(from: last.wrist)
                let tipMotion = sample.tip.displacement(from: last.tip)
                let reversed = sample.velocity.dot(start.velocity) < 0
                let movingForward = wristMotion.dot(sample.velocity) > 0 || tipMotion.dot(sample.velocity) > 0
                guard reversed && movingForward && sample.speed >= preparationSpeed else {
                    let falling = sample.speed + preparationSpeed * 0.25 < phasePeakSpeed
                    if anticipateAbortSafe && falling {
                        abort(atSpeed: sample.speed)
                    } else if sample.speed > 0 {
                        phasePeakSpeed = max(phasePeakSpeed, sample.speed)
                        prediction = Prediction(
                            vector: CGVector(dx: -sample.velocity.x, dy: -sample.velocity.y),
                            estimatedLeadMs: nil
                        )
                    }
                    return nil
                }
                phase = .accelerating
                phasePeakSpeed = sample.speed
            } else if anticipateAbortSafe && sample.velocity.dot(start.velocity) >= 0 {
                abort(atSpeed: sample.speed)
                return nil
            }

            if sample.speed < contactSpeed && anticipateAbortSafe &&
                sample.speed + preparationSpeed * 0.25 < phasePeakSpeed {
                abort(atSpeed: sample.speed)
                return nil
            }

            phasePeakSpeed = max(phasePeakSpeed, sample.speed)
            let vector = outputVector(for: sample, target: intendedTarget)
            if sample.speed >= contactSpeed {
                let leadMs = firstPredictionMs.map { time - $0 } ?? 0
                phase = .peakContact
                self.contactMs = time
                preparation = nil
                firstPredictionMs = nil
                prediction = nil
                return .impulseVector(origin: sample.tip, vector: vector, magnitude: sample.speed, leadMs: leadMs)
            }

            let speedChange = sample.speed - last.speed
            let projectedMs = speedChange > 0 ? (contactSpeed - sample.speed) / speedChange * (time - last.timeMs) : .infinity
            let leadMs = projectedMs <= 100 ? projectedMs : nil
            if leadMs != nil && firstPredictionMs == nil {
                firstPredictionMs = time
            }
            prediction = Prediction(vector: vector, estimatedLeadMs: leadMs)
        case .peakContact, .cooldown:
            break
        }
        return nil
    }

    private mutating func returnToIdle() {
        phase = .idle
        prediction = nil
        preparation = nil
        firstPredictionMs = nil
        phasePeakSpeed = 0
    }

    private mutating func abort(atSpeed speed: Double) {
        returnToIdle()
        needsRest = speed >= preparationSpeed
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

public struct ContinuousInkTransfer: Sendable {
    public static let targetAction = "overlay.ink_stroke"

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
    private var lastInput: DirectTransferInput?
    private var lastBounds: CGRect?

    public init(transfer: CompiledBindingTransfer = .init(), undoLimit: Int = 64) {
        self.transfer = transfer
        self.undoLimit = max(0, undoLimit)
    }

    /// Streams points into the caller's overlay. Route IDs are opaque capability addresses.
    /// Stroke IDs are local to this transfer. Keep it alive for the life of the overlay stream.
    /// A source or destination change, tracking gap, or release ends the current stroke.
    public mutating func ingest(
        _ frame: DynamicsFrame,
        input: DirectTransferInput,
        engaged: Bool,
        routeID: String,
        screenBounds: CGRect
    ) -> [DirectTransferAction] {
        var actions: [DirectTransferAction] = []
        let time = frame.timestampMs
        guard time.isFinite else { return [] }
        if sourceID == frame.sourceID, let lastFrameTime, time <= lastFrameTime { return [] }
        if sourceID != frame.sourceID || lastInput != input || active?.routeID != routeID ||
            lastBounds != screenBounds || lastSample.map({ time - $0.time > maximumSampleGapMs }) == true {
            if let ended = finish() { actions.append(ended) }
        }
        sourceID = frame.sourceID
        lastFrameTime = time

        guard engaged, !routeID.isEmpty, screenBounds.isUsableTransferBounds else {
            if let ended = finish() { actions.append(ended) }
            return actions
        }

        let raw: CGPoint?
        switch input {
        case .hand:
            if let tip = frame.hand?.indexTip, tip.transferIsFinite {
                raw = DirectPlaneMapper.mapNormalizedToScreen(tip, screenBounds: screenBounds, transfer: transfer)
            } else {
                raw = nil
            }
        case .gaze:
            raw = frame.face?.gazeScreenPoint
        }
        guard let raw, raw.transferIsFinite else {
            if let ended = finish() { actions.append(ended) }
            return actions
        }
        let position = CGPoint(
            x: min(screenBounds.maxX, max(screenBounds.minX, raw.x)),
            y: min(screenBounds.maxY, max(screenBounds.minY, raw.y))
        )

        lastInput = input
        lastBounds = screenBounds
        let point = InkStrokePoint(position: smooth(position, at: time), timestampMs: time)
        if let active {
            actions.append(.appendInk(routeID: active.routeID, strokeID: active.id, point: point))
        } else {
            let stroke = Stroke(routeID: routeID, id: nextID)
            nextID += 1
            active = stroke
            actions.append(.beginInk(routeID: routeID, strokeID: stroke.id, point: point))
        }
        return actions
    }

    /// Commits the current stroke and clears its filter so the next stroke starts at the input point.
    public mutating func finish() -> DirectTransferAction? {
        lastSample = nil
        guard let stroke = active else { return nil }
        active = nil
        if undoLimit > 0 {
            if completed.count == undoLimit { completed.removeFirst() }
            completed.append(stroke)
        }
        return .endInk(routeID: stroke.routeID, strokeID: stroke.id)
    }

    /// Removes an in-progress stroke from its original route.
    public mutating func cancel() -> DirectTransferAction? {
        lastSample = nil
        guard let stroke = active else { return nil }
        active = nil
        return .removeInk(routeID: stroke.routeID, strokeID: stroke.id)
    }

    /// Undo first removes the in-progress stroke, then removes completed strokes in reverse order.
    public mutating func undo() -> DirectTransferAction? {
        if let canceled = cancel() { return canceled }
        guard let stroke = completed.popLast() else { return nil }
        return .removeInk(routeID: stroke.routeID, strokeID: stroke.id)
    }

    /// One Euro filter: smooth the raw derivative, then adapt the position cutoff to motion speed.
    private mutating func smooth(_ raw: CGPoint, at time: Double) -> CGPoint {
        guard let previous = lastSample else {
            lastSample = Sample(time: time, raw: raw, filtered: raw, derivative: .zero)
            return raw
        }
        let elapsed = (time - previous.time) / 1000
        let delta = raw.displacement(from: previous.raw)
        let velocity = CGPoint(x: Double(delta.x) / elapsed, y: Double(delta.y) / elapsed)
        let derivative = previous.derivative.blended(
            toward: velocity,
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

public struct ContinuousScrollAndPerceptionTransfer: Sendable {
    public static let scrollTargetAction = "os.scroll"
    public static let audioTargetAction = "perception.audio_level"
    public static let displayTargetAction = "perception.display_route"

    public struct Levels: Equatable, Sendable {
        public let volume: Double
        public let balance: Double
        public let scale: Double
        public let isolation: Double

        /// Volume and isolation are fractions, balance spans -1 to 1, and scale is a positive multiplier.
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
    private var lastScrollInput: DirectTransferInput?
    private var lastGaze: CGFloat?
    private var lastGazeBounds: CGRect?
    private var filteredVelocity = 0.0
    private var accumulatedScroll = 0.0
    private var tickElapsed = 0.0
    private var levelElapsed = 0.0

    public init(initialLevels: Levels, scrollPointsPerUnit: Double = 800, scrollDeadzone: Double = 0.02) {
        self.levels = initialLevels
        self.scrollPointsPerUnit = scrollPointsPerUnit.isFinite ? scrollPointsPerUnit : 800
        self.scrollDeadzone = scrollDeadzone.isFinite ? max(0, scrollDeadzone) : 0.02
    }

    /// Scroll input is engaged while a source is selected. Gaze is differentiated in Quartz
    /// coordinates and normalized by the supplied bounds. Targets come from the active binding.
    /// Level changes and scroll deltas are coalesced at 60 Hz. Route changes replay current
    /// levels immediately so a handoff preserves the ongoing adjustment. Omit routes to keep
    /// the current destinations, or pass empty routes to stop sending perception commands.
    public mutating func ingest(
        _ frame: DynamicsFrame,
        scrollInput: DirectTransferInput? = nil,
        gazeBounds: CGRect? = nil,
        targetLevels: Levels? = nil,
        routes requestedRoutes: Routes? = nil
    ) -> [DirectTransferAction] {
        let time = frame.timestampMs
        guard time.isFinite else { return [] }
        let sourceChanged = sourceID != frame.sourceID
        let deltaMs = lastTime.map { time - $0 } ?? 0
        guard sourceChanged || deltaMs > 0 else { return [] }
        sourceID = frame.sourceID
        lastTime = time

        let continuous = !sourceChanged && deltaMs <= maximumSampleGapMs
        let elapsed = continuous ? deltaMs / 1000 : 0
        if !continuous {
            tickElapsed = 0
            levelElapsed = 0
        }
        if !continuous || scrollInput != lastScrollInput || gazeBounds != lastGazeBounds {
            resetScroll()
        }
        let rawVelocity = verticalVelocity(frame, input: scrollInput, bounds: gazeBounds, elapsed: elapsed)
        lastScrollInput = scrollInput
        lastGazeBounds = gazeBounds

        if let rawVelocity, rawVelocity.isFinite {
            let velocity = abs(rawVelocity) <= scrollDeadzone ? 0 : rawVelocity
            let alpha = smoothingAlpha(cutoffHz: 12, elapsedSeconds: elapsed)
            filteredVelocity += alpha * (velocity - filteredVelocity)
            accumulatedScroll += filteredVelocity * elapsed * scrollPointsPerUnit
        } else {
            filteredVelocity = 0
            accumulatedScroll = 0
        }

        let previous = levels
        var actions: [DirectTransferAction] = []
        let interval = 1.0 / 60
        tickElapsed += elapsed
        levelElapsed += elapsed
        if tickElapsed + 1e-9 >= interval {
            if abs(accumulatedScroll) >= 0.001 && accumulatedScroll.isFinite {
                actions.append(.scroll(deltaY: accumulatedScroll))
            }
            accumulatedScroll = 0
            let alpha = smoothingAlpha(cutoffHz: 8, elapsedSeconds: levelElapsed)
            levelElapsed = 0
            if let targetLevels {
                levels = Levels(
                    volume: previous.volume + alpha * (targetLevels.volume - previous.volume),
                    balance: previous.balance + alpha * (targetLevels.balance - previous.balance),
                    scale: previous.scale + alpha * (targetLevels.scale - previous.scale),
                    isolation: previous.isolation + alpha * (targetLevels.isolation - previous.isolation)
                )
            }
            tickElapsed = max(0, tickElapsed - interval)
            if tickElapsed >= interval {
                tickElapsed.formTruncatingRemainder(dividingBy: interval)
            }
        }

        let newRoutes = requestedRoutes ?? routes
        if let audio = newRoutes.audio, !audio.isEmpty,
           audio != routes.audio || levels.volume != previous.volume || levels.balance != previous.balance {
            actions.append(.audioLevel(routeID: audio, volume: levels.volume, balance: levels.balance))
        }
        if let display = newRoutes.display, !display.isEmpty,
           display != routes.display || levels.scale != previous.scale || levels.isolation != previous.isolation {
            actions.append(.displayRoute(routeID: display, scale: levels.scale, isolation: levels.isolation))
        }
        routes = newRoutes
        return actions
    }

    public mutating func resetScroll() {
        lastGaze = nil
        filteredVelocity = 0
        accumulatedScroll = 0
    }

    private mutating func verticalVelocity(
        _ frame: DynamicsFrame, input: DirectTransferInput?, bounds: CGRect?, elapsed: Double
    ) -> Double? {
        switch input {
        case .some(.hand):
            return frame.hand.map { Double($0.velocity.y) }
        case .some(.gaze):
            let previous = lastGaze
            lastGaze = nil
            guard let bounds, bounds.isUsableTransferBounds,
                  let point = frame.face?.gazeScreenPoint, point.transferIsFinite else { return nil }
            lastGaze = point.y
            guard let previous, elapsed > 0 else { return nil }
            return Double(previous - point.y) / Double(bounds.height) / elapsed
        case .none:
            return nil
        }
    }
}
