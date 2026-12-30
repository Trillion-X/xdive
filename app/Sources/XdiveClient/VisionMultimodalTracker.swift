// Live Vision Eye Gaze, Blinks (Hard / Double / Triple / Custom N-Blink 2x-9x),
// Winks, Head Nod/Shake, and Hand Gestures (Pinch, Open Palm, Two-Finger Tap,
// Point & Hold, Wrist Flick) running on the single OBS-safe SharedCameraBus.
//
// - Dedicated off-main-thread DispatchQueue (qos: .userInteractive) with bounded
//   drop-if-busy backpressure (zero frame backlog!).
// - Pure geometry & state-machine classifiers decoupled from live AVCapture/Vision
//   so every detector is 100% deterministic and unit-testable without a webcam.
// - Graceful no-camera / permission-denied degradation (zero crashes, honest status).

import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import SharedCameraBus
import Vision
import XdiveCore

// MARK: - Gesture Event & Tracker State

public struct MultimodalGestureEvent: Equatable, Sendable {
    public let id: String
    public let modality: String
    public let action: String?
    public let confidence: Double
    public let timestampMs: Double
    public let blinkCount: Int?

    public init(
        id: String,
        modality: String,
        action: String? = nil,
        confidence: Double = 1.0,
        timestampMs: Double,
        blinkCount: Int? = nil
    ) {
        self.id = id
        self.modality = modality
        self.action = action
        self.confidence = confidence
        self.timestampMs = timestampMs
        self.blinkCount = blinkCount
    }
}

public struct MultimodalGestureBinding: Equatable, Sendable {
    public let id: String
    public let evaluator: String
    public let action: String
    public let enabled: Bool
    public let blinkCount: Int?

    public init(
        id: String,
        evaluator: String,
        action: String,
        enabled: Bool = true,
        blinkCount: Int? = nil
    ) {
        self.id = id
        self.evaluator = evaluator
        self.action = action
        self.enabled = enabled
        self.blinkCount = blinkCount
    }
}

public enum VisionTrackerStatus: Equatable, Sendable {
    case idle
    case running
    case permissionDenied
    case noEligibleCamera(excludedCount: Int)
    case error(String)

    public var displayText: String {
        switch self {
        case .idle:
            return "Off"
        case .running:
            return "Live"
        case .permissionDenied:
            return "Camera access denied — allow xdive in System Settings"
        case .noEligibleCamera(let excluded):
            return excluded > 0
                ? "No non-streaming camera available (\(excluded) skipped)"
                : "No camera attached"
        case .error(let msg):
            return msg
        }
    }
}

// MARK: - Pure Eye Landmark & Gaze Geometry

public enum EyeLandmarkGeometry {
    /// Computes the classic Eye Aspect Ratio (EAR) for a 6-point eye loop
    /// `[p0 (outer), p1 (upper-outer), p2 (upper-inner), p3 (inner), p4 (lower-inner), p5 (lower-outer)]`.
    /// For arbitrary closed contour polygons from Vision (`>= 6` points), uses vertical height over horizontal span.
    public static func eyeAspectRatio(points: [CGPoint]) -> Double {
        guard points.count >= 4 else { return 1.0 }
        if points.count == 6 {
            let v1 = hypot(Double(points[1].x - points[5].x), Double(points[1].y - points[5].y))
            let v2 = hypot(Double(points[2].x - points[4].x), Double(points[2].y - points[4].y))
            let h = hypot(Double(points[0].x - points[3].x), Double(points[0].y - points[3].y))
            guard h > 1e-6 else { return 0.0 }
            return (v1 + v2) / (2.0 * h)
        }
        guard let minX = points.map(\.x).min(),
              let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(),
              let maxY = points.map(\.y).max() else {
            return 1.0
        }
        let width = Double(maxX - minX)
        let height = Double(maxY - minY)
        guard width > 1e-6 else { return 0.0 }
        return height / width
    }

    /// Maps normalized pupil offset inside each eye box + head yaw/pitch into screen coordinates (Quartz top-left).
    /// Mirroring horizontal axis (`1.0 - x`) matches natural webcam self-view.
    public static func mapGazeToScreen(
        leftPupilRatio: CGPoint,
        rightPupilRatio: CGPoint,
        headYawRad: Double = 0.0,
        headPitchRad: Double = 0.0,
        screenBounds: CGRect,
        yawSensitivity: Double = 1.65,
        pitchSensitivity: Double = 1.45,
        pupilSensitivity: Double = 1.8
    ) -> CGPoint {
        let avgX = 0.5 * (Double(leftPupilRatio.x) + Double(rightPupilRatio.x))
        let avgY = 0.5 * (Double(leftPupilRatio.y) + Double(rightPupilRatio.y))

        let centeredPupilX = (0.5 - avgX) * pupilSensitivity
        let centeredPupilY = (avgY - 0.5) * pupilSensitivity

        // Combine subtle eye-in-head gaze with natural head pose
        // Not held to the screen here: calibration needs to see how far past the edge it lands.
        let normX = 0.5 + centeredPupilX + (headYawRad * yawSensitivity)
        let normY = 0.5 - centeredPupilY - (headPitchRad * pitchSensitivity)

        return CGPoint(
            x: screenBounds.minX + CGFloat(normX) * screenBounds.width,
            y: screenBounds.minY + CGFloat(normY) * screenBounds.height
        )
    }

    /// Returns normalized `(0..1, 0..1)` position of `pupil` within the bounding box of `contour`.
    public static func pupilRatio(pupil: CGPoint?, in contour: [CGPoint]) -> CGPoint {
        guard let pupil,
              let minX = contour.map(\.x).min(),
              let maxX = contour.map(\.x).max(),
              let minY = contour.map(\.y).min(),
              let maxY = contour.map(\.y).max(),
              (maxX - minX) > 1e-6,
              (maxY - minY) > 1e-6 else {
            return CGPoint(x: 0.5, y: 0.5)
        }
        let rx = min(1.0, max(0.0, (pupil.x - minX) / (maxX - minX)))
        let ry = min(1.0, max(0.0, (pupil.y - minY) / (maxY - minY)))
        return CGPoint(x: rx, y: ry)
    }
}

// MARK: - Pure Blink (Hard / Double / Triple / Custom N-Blink 2x-9x), Wink & Head Nod/Shake Classifier

public struct FaceSample: Equatable, Sendable {
    public let timestampMs: Double
    public let leftEAR: Double
    public let rightEAR: Double
    public let headYawRad: Double
    public let headPitchRad: Double

    public init(
        timestampMs: Double,
        leftEAR: Double,
        rightEAR: Double,
        headYawRad: Double = 0.0,
        headPitchRad: Double = 0.0
    ) {
        self.timestampMs = timestampMs
        self.leftEAR = leftEAR
        self.rightEAR = rightEAR
        self.headYawRad = headYawRad
        self.headPitchRad = headPitchRad
    }
}

public final class BlinkAndHeadGestureClassifier: @unchecked Sendable {
    public var earClosedThreshold: Double
    public var earOpenThreshold: Double
    public var hardBlinkHoldMs: Double
    public var winkHoldMs: Double
    public var maxBlinkTapMs: Double
    public var sequenceWindowMs: Double
    public var cooldownMs: Double
    public var headOscillationThresholdRad: Double
    public var headWindowMs: Double

    /// Configured detectors (including custom `2×–9×` N-blink rows).
    public var bindings: [MultimodalGestureBinding] = []

    private var bothClosedStartMs: Double?
    private var leftWinkStartMs: Double?
    private var rightWinkStartMs: Double?
    private var hardBlinkFiredForClosure: Bool = false
    private var leftWinkFiredForClosure: Bool = false
    private var rightWinkFiredForClosure: Bool = false

    private var recentBlinkTimestampsMs: [Double] = []
    private var lastSequenceFlushCheckMs: Double = 0
    private var lastEmitByID: [String: Double] = [:]

    private var yawHistory: [(t: Double, v: Double)] = []
    private var pitchHistory: [(t: Double, v: Double)] = []

    public init(
        earClosedThreshold: Double = 0.19,
        earOpenThreshold: Double = 0.24,
        hardBlinkHoldMs: Double = 260.0,
        winkHoldMs: Double = 220.0,
        maxBlinkTapMs: Double = 240.0,
        sequenceWindowMs: Double = 460.0,
        cooldownMs: Double = 550.0,
        headOscillationThresholdRad: Double = 0.14,
        headWindowMs: Double = 900.0
    ) {
        self.earClosedThreshold = earClosedThreshold
        self.earOpenThreshold = earOpenThreshold
        self.hardBlinkHoldMs = hardBlinkHoldMs
        self.winkHoldMs = winkHoldMs
        self.maxBlinkTapMs = maxBlinkTapMs
        self.sequenceWindowMs = sequenceWindowMs
        self.cooldownMs = cooldownMs
        self.headOscillationThresholdRad = headOscillationThresholdRad
        self.headWindowMs = headWindowMs
    }

    public func reset() {
        bothClosedStartMs = nil
        leftWinkStartMs = nil
        rightWinkStartMs = nil
        hardBlinkFiredForClosure = false
        leftWinkFiredForClosure = false
        rightWinkFiredForClosure = false
        recentBlinkTimestampsMs.removeAll()
        lastEmitByID.removeAll()
        yawHistory.removeAll()
        pitchHistory.removeAll()
    }

    /// Processes one face sample and returns any newly recognized gesture events.
    public func ingest(_ sample: FaceSample) -> [MultimodalGestureEvent] {
        var events: [MultimodalGestureEvent] = []
        let t = sample.timestampMs
        let leftClosed = sample.leftEAR <= earClosedThreshold
        let rightClosed = sample.rightEAR <= earClosedThreshold
        let leftOpen = sample.leftEAR >= earOpenThreshold
        let rightOpen = sample.rightEAR >= earOpenThreshold

        // 1. Bilateral blink / hard blink / N-blink sequence
        if leftClosed && rightClosed {
            if bothClosedStartMs == nil {
                bothClosedStartMs = t
                hardBlinkFiredForClosure = false
            } else if !hardBlinkFiredForClosure,
                      let start = bothClosedStartMs,
                      (t - start) >= hardBlinkHoldMs {
                hardBlinkFiredForClosure = true
                if let ev = emitIfReady(id: "hard_blink", modality: "eye", atMs: t) {
                    events.append(ev)
                }
            }
            // Bilateral closure resets wink timers
            leftWinkStartMs = nil
            rightWinkStartMs = nil
            leftWinkFiredForClosure = false
            rightWinkFiredForClosure = false
        } else if leftOpen && rightOpen {
            if let start = bothClosedStartMs {
                let dur = t - start
                bothClosedStartMs = nil
                if !hardBlinkFiredForClosure && dur >= 30.0 && dur <= maxBlinkTapMs {
                    recentBlinkTimestampsMs.append(t)
                }
                hardBlinkFiredForClosure = false
            }
            leftWinkStartMs = nil
            rightWinkStartMs = nil
            leftWinkFiredForClosure = false
            rightWinkFiredForClosure = false
        } else if leftClosed && rightOpen {
            // 2. Left wink
            bothClosedStartMs = nil
            rightWinkStartMs = nil
            rightWinkFiredForClosure = false
            if leftWinkStartMs == nil {
                leftWinkStartMs = t
                leftWinkFiredForClosure = false
            } else if !leftWinkFiredForClosure,
                      let start = leftWinkStartMs,
                      (t - start) >= winkHoldMs {
                leftWinkFiredForClosure = true
                if let ev = emitIfReady(id: "left_wink", modality: "eye", atMs: t) {
                    events.append(ev)
                }
            }
        } else if rightClosed && leftOpen {
            // 3. Right wink
            bothClosedStartMs = nil
            leftWinkStartMs = nil
            leftWinkFiredForClosure = false
            if rightWinkStartMs == nil {
                rightWinkStartMs = t
                rightWinkFiredForClosure = false
            } else if !rightWinkFiredForClosure,
                      let start = rightWinkStartMs,
                      (t - start) >= winkHoldMs {
                rightWinkFiredForClosure = true
                if let ev = emitIfReady(id: "right_wink", modality: "eye", atMs: t) {
                    events.append(ev)
                }
            }
        }

        // Flush blink sequence once the inter-blink window expires after the last tap
        lastSequenceFlushCheckMs = t
        if let lastBlink = recentBlinkTimestampsMs.last,
           (t - lastBlink) >= sequenceWindowMs {
            let count = recentBlinkTimestampsMs.count
            recentBlinkTimestampsMs.removeAll()
            if count >= 2 && count <= 9 {
                let id = sequenceDetectorID(forCount: count)
                if let ev = emitIfReady(id: id, modality: "eye", atMs: t, blinkCount: count) {
                    events.append(ev)
                }
            }
        }

        // 4. Head nod (yes) & head shake (no) via pitch/yaw sign-reversal peaks
        yawHistory.append((t, sample.headYawRad))
        pitchHistory.append((t, sample.headPitchRad))
        let cutoff = t - headWindowMs
        yawHistory.removeAll { $0.t < cutoff }
        pitchHistory.removeAll { $0.t < cutoff }

        if detectOscillation(in: pitchHistory, minAmplitude: headOscillationThresholdRad) {
            pitchHistory.removeAll()
            if let ev = emitIfReady(id: "head_nod_yes", modality: "head", atMs: t) {
                events.append(ev)
            }
        }
        if detectOscillation(in: yawHistory, minAmplitude: headOscillationThresholdRad) {
            yawHistory.removeAll()
            if let ev = emitIfReady(id: "head_shake_no", modality: "head", atMs: t) {
                events.append(ev)
            }
        }

        return events
    }

    private func sequenceDetectorID(forCount count: Int) -> String {
        if let custom = bindings.first(where: { $0.evaluator == "blink_sequence" && $0.blinkCount == count }) {
            return custom.id
        }
        switch count {
        case 2: return "double_blink"
        case 3: return "triple_blink"
        default: return "blink_\(count)x"
        }
    }

    private func detectOscillation(in samples: [(t: Double, v: Double)], minAmplitude: Double) -> Bool {
        guard samples.count >= 4 else { return false }
        let values = samples.map(\.v)
        let mean = values.reduce(0, +) / Double(values.count)
        let centered = values.map { $0 - mean }
        guard let minV = centered.min(), let maxV = centered.max(),
              (maxV - minV) >= minAmplitude * 1.6 else {
            return false
        }
        // Count significant peaks/troughs alternating past +/- minAmplitude * 0.55
        let band = minAmplitude * 0.55
        var lastSign = 0
        var transitions = 0
        for v in centered {
            let sign = v >= band ? 1 : (v <= -band ? -1 : 0)
            if sign != 0 && sign != lastSign {
                if lastSign != 0 { transitions += 1 }
                lastSign = sign
            }
        }
        return transitions >= 2
    }

    private func emitIfReady(
        id: String,
        modality: String,
        atMs timeMs: Double,
        blinkCount: Int? = nil
    ) -> MultimodalGestureEvent? {
        if let binding = bindings.first(where: { $0.id == id }), !binding.enabled {
            return nil
        }
        if let prev = lastEmitByID[id], (timeMs - prev) < cooldownMs {
            return nil
        }
        lastEmitByID[id] = timeMs
        let action = bindings.first(where: { $0.id == id })?.action
        return MultimodalGestureEvent(
            id: id,
            modality: modality,
            action: action,
            confidence: 0.92,
            timestampMs: timeMs,
            blinkCount: blinkCount
        )
    }
}

// MARK: - Pure Hand Pose Gesture Classifier

public struct HandJointsSnapshot: Equatable, Sendable {
    public let timestampMs: Double
    public let wrist: CGPoint
    public let thumbTip: CGPoint
    public let indexMCP: CGPoint
    public let indexPIP: CGPoint
    public let indexTip: CGPoint
    public let middleMCP: CGPoint
    public let middlePIP: CGPoint
    public let middleTip: CGPoint
    public let ringMCP: CGPoint
    public let ringPIP: CGPoint
    public let ringTip: CGPoint
    public let littleMCP: CGPoint
    public let littlePIP: CGPoint
    public let littleTip: CGPoint

    public init(
        timestampMs: Double,
        wrist: CGPoint,
        thumbTip: CGPoint,
        indexMCP: CGPoint,
        indexPIP: CGPoint,
        indexTip: CGPoint,
        middleMCP: CGPoint,
        middlePIP: CGPoint,
        middleTip: CGPoint,
        ringMCP: CGPoint,
        ringPIP: CGPoint,
        ringTip: CGPoint,
        littleMCP: CGPoint,
        littlePIP: CGPoint,
        littleTip: CGPoint
    ) {
        self.timestampMs = timestampMs
        self.wrist = wrist
        self.thumbTip = thumbTip
        self.indexMCP = indexMCP
        self.indexPIP = indexPIP
        self.indexTip = indexTip
        self.middleMCP = middleMCP
        self.middlePIP = middlePIP
        self.middleTip = middleTip
        self.ringMCP = ringMCP
        self.ringPIP = ringPIP
        self.ringTip = ringTip
        self.littleMCP = littleMCP
        self.littlePIP = littlePIP
        self.littleTip = littleTip
    }
}

public final class HandGestureClassifier: @unchecked Sendable {
    public var pinchEngageDistance: Double = 0.055
    public var pinchReleaseDistance: Double = 0.085
    public var pointHoldMs: Double = 650.0
    public var pointStableRadius: Double = 0.045
    public var wristFlickSpeedPerSec: Double = 1.6
    public var cooldownMs: Double = 550.0

    public var bindings: [MultimodalGestureBinding] = []

    private var isPinching = false
    private var openPalmFired = false
    private var pointAnchor: CGPoint?
    private var pointStartMs: Double?
    private var pointFired = false
    private var lastTwoFingerY: Double?
    private var lastTwoFingerTapMs: Double?
    private var lastWrist: (t: Double, p: CGPoint)?
    private var lastEmitByID: [String: Double] = [:]

    public var isPinchingNow: Bool { isPinching }
    public var lastPinchDistance: Double { lastPinchDist }
    public var lastExtendedFingerCount: Int { lastExtendedCount }
    private var lastPinchDist: Double = 1.0
    private var lastExtendedCount: Int = 0
    private var lastIndexSample: (t: Double, p: CGPoint)?

    public func computeHandDynamics(_ hand: HandJointsSnapshot) -> HandDynamics {
        let indexExt = Self.isExtended(tip: hand.indexTip, pip: hand.indexPIP, mcp: hand.indexMCP, wrist: hand.wrist)
        let middleExt = Self.isExtended(tip: hand.middleTip, pip: hand.middlePIP, mcp: hand.middleMCP, wrist: hand.wrist)
        let ringExt = Self.isExtended(tip: hand.ringTip, pip: hand.ringPIP, mcp: hand.ringMCP, wrist: hand.wrist)
        let littleExt = Self.isExtended(tip: hand.littleTip, pip: hand.littlePIP, mcp: hand.littleMCP, wrist: hand.wrist)
        let count = [indexExt, middleExt, ringExt, littleExt].filter { $0 }.count
        let pinchDist = Self.distance(hand.thumbTip, hand.indexTip)
        var vel = CGPoint.zero
        if let prev = lastIndexSample {
            let dt = (hand.timestampMs - prev.t) / 1000.0
            if dt > 0.004 && dt < 0.5 {
                vel = CGPoint(x: Double(hand.indexTip.x - prev.p.x) / dt, y: Double(hand.indexTip.y - prev.p.y) / dt)
            }
        }
        lastIndexSample = (hand.timestampMs, hand.indexTip)
        lastPinchDist = pinchDist
        lastExtendedCount = count
        let wristAngle = atan2(Double(hand.middleMCP.y - hand.wrist.y), Double(hand.middleMCP.x - hand.wrist.x))
        return HandDynamics(
            indexTip: hand.indexTip,
            thumbTip: hand.thumbTip,
            wrist: hand.wrist,
            velocity: vel,
            pinchDistance: pinchDist,
            isPinching: isPinching,
            extendedFingers: count,
            wristAngleRad: wristAngle
        )
    }

    public init() {}

    public func reset() {
        isPinching = false
        lastPinchDist = 1.0
        lastExtendedCount = 0
        lastIndexSample = nil
        openPalmFired = false
        pointAnchor = nil
        pointStartMs = nil
        pointFired = false
        lastTwoFingerY = nil
        lastTwoFingerTapMs = nil
        lastWrist = nil
        lastEmitByID.removeAll()
    }

    public func ingest(_ hand: HandJointsSnapshot) -> [MultimodalGestureEvent] {
        var events: [MultimodalGestureEvent] = []
        let t = hand.timestampMs

        let indexExt = Self.isExtended(tip: hand.indexTip, pip: hand.indexPIP, mcp: hand.indexMCP, wrist: hand.wrist)
        let middleExt = Self.isExtended(tip: hand.middleTip, pip: hand.middlePIP, mcp: hand.middleMCP, wrist: hand.wrist)
        let ringExt = Self.isExtended(tip: hand.ringTip, pip: hand.ringPIP, mcp: hand.ringMCP, wrist: hand.wrist)
        let littleExt = Self.isExtended(tip: hand.littleTip, pip: hand.littlePIP, mcp: hand.littleMCP, wrist: hand.wrist)

        // 1. Pinch (thumbTip <-> indexTip)
        let pinchDist = Self.distance(hand.thumbTip, hand.indexTip)
        if !isPinching && pinchDist <= pinchEngageDistance {
            isPinching = true
            if let ev = emitIfReady(id: "pinch", atMs: t) { events.append(ev) }
        } else if isPinching && pinchDist >= pinchReleaseDistance {
            isPinching = false
        }

        // 2. Open palm (all four fingers extended + thumb away from index)
        let thumbSpread = Self.distance(hand.thumbTip, hand.indexMCP) > 0.11
        if indexExt && middleExt && ringExt && littleExt && thumbSpread {
            if !openPalmFired {
                openPalmFired = true
                if let ev = emitIfReady(id: "open_palm", atMs: t) { events.append(ev) }
            }
        } else {
            openPalmFired = false
        }

        // 3. Two-finger tap (index + middle extended, ring + little curled, tips close + quick downward dip)
        let twoFingerClose = Self.distance(hand.indexTip, hand.middleTip) < 0.09
        if indexExt && middleExt && !ringExt && !littleExt && twoFingerClose {
            let avgY = 0.5 * Double(hand.indexTip.y + hand.middleTip.y)
            if let prevY = lastTwoFingerY, let prevT = lastTwoFingerTapMs {
                let dt = (t - prevT) / 1000.0
                if dt > 0.015 && dt < 0.25 && (prevY - avgY) >= 0.045 {
                    if let ev = emitIfReady(id: "two_finger_tap", atMs: t) { events.append(ev) }
                }
            }
            lastTwoFingerY = avgY
            lastTwoFingerTapMs = t
        } else {
            lastTwoFingerY = nil
            lastTwoFingerTapMs = nil
        }

        // 4. Point & hold (only index extended, steady tip)
        if indexExt && !middleExt && !ringExt && !littleExt && !isPinching {
            if let anchor = pointAnchor,
               Self.distance(anchor, hand.indexTip) <= pointStableRadius {
                if !pointFired, let start = pointStartMs, (t - start) >= pointHoldMs {
                    pointFired = true
                    if let ev = emitIfReady(id: "point_and_hold", atMs: t) { events.append(ev) }
                }
            } else {
                pointAnchor = hand.indexTip
                pointStartMs = t
                pointFired = false
            }
        } else {
            pointAnchor = nil
            pointStartMs = nil
            pointFired = false
        }

        // 5. Wrist flick (rapid horizontal wrist motion)
        if let prev = lastWrist {
            let dt = (t - prev.t) / 1000.0
            if dt >= 0.015 && dt <= 0.25 {
                let dx = Double(hand.wrist.x - prev.p.x)
                let speed = abs(dx) / dt
                if speed >= wristFlickSpeedPerSec && abs(dx) >= 0.08 {
                    if let ev = emitIfReady(id: "wrist_flick", atMs: t) { events.append(ev) }
                }
            }
        }
        lastWrist = (t, hand.wrist)

        return events
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot(Double(a.x - b.x), Double(a.y - b.y))
    }

    private static func isExtended(tip: CGPoint, pip: CGPoint, mcp: CGPoint, wrist: CGPoint) -> Bool {
        let tipToWrist = distance(tip, wrist)
        let pipToWrist = distance(pip, wrist)
        let mcpToWrist = distance(mcp, wrist)
        return tipToWrist > pipToWrist * 1.06 && pipToWrist > mcpToWrist * 1.02
    }

    private func emitIfReady(id: String, atMs timeMs: Double) -> MultimodalGestureEvent? {
        if let binding = bindings.first(where: { $0.id == id }), !binding.enabled {
            return nil
        }
        if let prev = lastEmitByID[id], (timeMs - prev) < cooldownMs {
            return nil
        }
        lastEmitByID[id] = timeMs
        let action = bindings.first(where: { $0.id == id })?.action
        return MultimodalGestureEvent(
            id: id,
            modality: "hand_gesture",
            action: action,
            confidence: 0.90,
            timestampMs: timeMs,
            blinkCount: nil
        )
    }
}

// MARK: - Live OBS-Safe Vision Multimodal Tracker

@MainActor
public final class VisionMultimodalTracker: ObservableObject {
    public static let shared = VisionMultimodalTracker()
    /// The kinds of eye and head gestures `BlinkAndHeadGestureClassifier` recognises.
    public nonisolated static let sees: Set<String> = ["blink_hold", "blink_sequence", "wink", "head_oscillation"]

    @Published public private(set) var status: VisionTrackerStatus = .idle
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var framesProcessed: UInt64 = 0
    @Published public private(set) var lastGestureEvent: MultimodalGestureEvent?

    public let gazeClassifier = BlinkAndHeadGestureClassifier()
    public let handClassifier = HandGestureClassifier()

    public var onGestureDetected: ((MultimodalGestureEvent) -> Void)?
    /// Hardware-speed 60-120 Hz dynamics callback invoked directly on `visionQueue` (zero main-thread hop!).
    public nonisolated(unsafe) var onDynamicsFrame: (@Sendable (DynamicsFrame) -> Void)?

    private final class BackpressureBox: @unchecked Sendable {
        let lock = NSLock()
        var isProcessingFrame: Bool = false
    }

    /// macOS can take a second to find and open a camera, so that happens on this queue and never on the main thread.
    private final class Opened: @unchecked Sendable {
        let queue = DispatchQueue(label: "xdive.vision.camera", qos: .userInitiated)
        var token: CameraSubscriptionToken?
    }

    public let cameraBus: SharedCameraBus
    private let gazeState: GazeCursorState
    private let visionQueue = DispatchQueue(label: "xdive.vision.multimodal", qos: .userInteractive)
    private let backpressure = BackpressureBox()
    private let opened = Opened()
    /// What it was last told to watch for. An older answer of the camera doesn't count any more.
    private var watched: Set<String> = []

    /// What macOS says about the camera.
    public let permission: () -> AVAuthorizationStatus

    public init(
        cameraBus: SharedCameraBus? = nil,
        gazeState: GazeCursorState? = nil,
        permission: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) }
    ) {
        self.cameraBus = cameraBus ?? SharedCameraBus(config: .default)
        self.gazeState = gazeState ?? .shared
        self.permission = permission
    }

    public func updateBindings(_ bindings: [MultimodalGestureBinding]) {
        gazeClassifier.bindings = bindings
        handClassifier.bindings = bindings
    }

    /// Synchronizes live `SharedCameraBus` subscription with the two perception switches.
    /// When both are false, immediately unsubscribes & releases the camera (LED off).
    public func syncWithPreferences(gazeEnabled: Bool, handEnabled: Bool) {
        if gazeEnabled || handEnabled {
            start(trackFace: gazeEnabled, trackHands: handEnabled)
        } else {
            stop()
        }
    }

    public func start(trackFace: Bool = true, trackHands: Bool = true) {
        if [.denied, .restricted].contains(permission()) {
            status = .permissionDenied
            isRunning = false
            return
        }
        let modalities: Set<String> = {
            var set = Set<String>()
            if trackFace { set.formUnion(["eye_gaze", "blink", "head_pose"]) }
            if trackHands { set.insert("hand_gesture") }
            return set
        }()
        guard modalities != watched else { return }
        watched = modalities

        // The screen with the menu bar, which is where the calibration dots are. `main` changes with the active window.
        let screenBounds = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        gazeState.screenBounds = screenBounds
        opened.queue.async { [weak self, opened, cameraBus] in
            let last = opened.token
            // The new one comes before the old one goes, so the camera stays on in between.
            let result = Result {
                try cameraBus.subscribe(consumerId: "xdive.vision-multimodal", modalities: modalities) { [weak self] packet in
                    self?.enqueueFrame(packet, trackFace: trackFace, trackHands: trackHands, screenBounds: screenBounds)
                }
            }
            opened.token = try? result.get()
            if let last { cameraBus.unsubscribe(last) }
            Task { @MainActor [weak self] in self?.answered(result, for: modalities) }
        }
    }

    private func answered(_ result: Result<CameraSubscriptionToken, any Error>, for modalities: Set<String>) {
        guard watched == modalities else { return }
        switch result {
        case .success: status = .running
        case .failure(CameraBusError.noEligibleCamera(let excluded)): status = .noEligibleCamera(excludedCount: excluded)
        case .failure(CameraBusError.deviceUnavailable(let uid)): status = .error("Camera unavailable (\(uid))")
        case .failure(CameraBusError.configurationFailed(let reason)): status = .error(reason)
        case .failure(let error): status = .error(error.localizedDescription)
        }
        isRunning = status == .running
        if !isRunning { watched = [] }
    }

    /// Another camera was picked. If it's on, it goes on with that one.
    public func useCamera(_ config: CameraBusConfig) {
        opened.queue.async { [cameraBus] in try? cameraBus.updateConfig(config) }
    }

    public func stop() {
        watched = []
        opened.queue.async { [opened, cameraBus] in
            if let last = opened.token { cameraBus.unsubscribe(last) }
            opened.token = nil
        }
        let gaze = gazeClassifier
        let hand = handClassifier
        visionQueue.async {
            gaze.reset()
            hand.reset()
        }
        isRunning = false
        status = .idle
    }

    /// Entry point for ANY discovered `xdive.visual-source.v1` camera or external device frame
    /// (Mac built-in, Sony/Cam Link, iPhone, iPad, room cameras) into the exact same 60 Hz perception pipeline.
    public nonisolated func ingestExternalFrame(
        _ pixelBuffer: CVPixelBuffer,
        timestampMs: Double,
        sourceID: String,
        trackFace: Bool = true,
        trackHands: Bool = true,
        screenBounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    ) {
        let packet = CameraFramePacket(sequence: 0, timestampMs: timestampMs, deviceUID: sourceID, pixelBuffer: pixelBuffer)
        enqueueFrame(packet, trackFace: trackFace, trackHands: trackHands, screenBounds: screenBounds)
    }

    /// Bounded drop-if-busy backpressure: never queues frames behind a slow Vision pass.
    private nonisolated func enqueueFrame(
        _ packet: CameraFramePacket,
        trackFace: Bool,
        trackHands: Bool,
        screenBounds: CGRect
    ) {
        backpressure.lock.lock()
        if backpressure.isProcessingFrame {
            backpressure.lock.unlock()
            return
        }
        backpressure.isProcessingFrame = true
        backpressure.lock.unlock()

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.backpressure.lock.lock()
                self.backpressure.isProcessingFrame = false
                self.backpressure.lock.unlock()
            }
            self.processFrame(packet, trackFace: trackFace, trackHands: trackHands, screenBounds: screenBounds)
        }
    }

    private nonisolated func processFrame(
        _ packet: CameraFramePacket,
        trackFace: Bool,
        trackHands: Bool,
        screenBounds: CGRect
    ) {
        let handler = VNImageRequestHandler(cvPixelBuffer: packet.pixelBuffer, orientation: .up, options: [:])
        var requests: [VNRequest] = []
        var faceRequest: VNDetectFaceLandmarksRequest?
        var handRequest: VNDetectHumanHandPoseRequest?

        if trackFace {
            let req = VNDetectFaceLandmarksRequest()
            faceRequest = req
            requests.append(req)
        }
        if trackHands {
            let req = VNDetectHumanHandPoseRequest()
            req.maximumHandCount = 1
            handRequest = req
            requests.append(req)
        }
        guard !requests.isEmpty else { return }
        do {
            try handler.perform(requests)
        } catch {
            return
        }

        let tsMs = packet.timestampMs
        var emitted: [MultimodalGestureEvent] = []
        var gazeSample: (point: CGPoint, blinkLevel: Double)?
        var faceDynamics: FaceDynamics?
        var handDynamics: HandDynamics?

        if let face = faceRequest?.results?.first, let landmarks = face.landmarks {
            let leftEye = landmarks.leftEye?.normalizedPoints ?? []
            let rightEye = landmarks.rightEye?.normalizedPoints ?? []
            let leftEAR = EyeLandmarkGeometry.eyeAspectRatio(points: leftEye)
            let rightEAR = EyeLandmarkGeometry.eyeAspectRatio(points: rightEye)
            let yaw = face.yaw?.doubleValue ?? 0.0
            let pitch = face.pitch?.doubleValue ?? 0.0

            let leftPupil = landmarks.leftPupil?.normalizedPoints.first
            let rightPupil = landmarks.rightPupil?.normalizedPoints.first
            let leftRatio = EyeLandmarkGeometry.pupilRatio(pupil: leftPupil, in: leftEye)
            let rightRatio = EyeLandmarkGeometry.pupilRatio(pupil: rightPupil, in: rightEye)

            let screenPt = EyeLandmarkGeometry.mapGazeToScreen(
                leftPupilRatio: leftRatio,
                rightPupilRatio: rightRatio,
                headYawRad: yaw,
                headPitchRad: pitch,
                screenBounds: screenBounds
            )
            let minEAR = min(leftEAR, rightEAR)
            let blinkLevel = min(1.0, max(0.0, (0.28 - minEAR) / 0.14))
            gazeSample = (screenPt, blinkLevel)
            faceDynamics = FaceDynamics(
                gazeScreenPoint: screenPt,
                leftEAR: leftEAR,
                rightEAR: rightEAR,
                headYawRad: yaw,
                headPitchRad: pitch,
                blinkLevel: blinkLevel
            )

            let faceEvents = gazeClassifier.ingest(
                FaceSample(
                    timestampMs: tsMs,
                    leftEAR: leftEAR,
                    rightEAR: rightEAR,
                    headYawRad: yaw,
                    headPitchRad: pitch
                )
            )
            emitted.append(contentsOf: faceEvents)
        }

        if let handObs = handRequest?.results?.first,
           let snapshot = Self.extractHandSnapshot(from: handObs, timestampMs: tsMs) {
            emitted.append(contentsOf: handClassifier.ingest(snapshot))
            handDynamics = handClassifier.computeHandDynamics(snapshot)
        }

        // Emit domain-agnostic DynamicsFrame immediately on visionQueue (hardware speed, zero LLM, zero main-thread lag).
        let dynamics = DynamicsFrame(
            sourceID: packet.deviceUID,
            timestampMs: tsMs,
            hand: handDynamics,
            face: faceDynamics
        )
        onDynamicsFrame?(dynamics)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.framesProcessed &+= 1
            if let sample = gazeSample, self.gazeState.gazeEnabled {
                _ = self.gazeState.ingestGazeSample(
                    rawPoint: sample.point,
                    atMs: tsMs,
                    confidence: 0.9,
                    blinkLevel: sample.blinkLevel
                )
            }
            for ev in emitted {
                self.lastGestureEvent = ev
                self.onGestureDetected?(ev)
            }
        }
    }

    private nonisolated static func extractHandSnapshot(
        from observation: VNHumanHandPoseObservation,
        timestampMs: Double
    ) -> HandJointsSnapshot? {
        func pt(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
            guard let p = try? observation.recognizedPoint(name), p.confidence > 0.25 else {
                return nil
            }
            return p.location
        }
        guard let wrist = pt(.wrist),
              let thumbTip = pt(.thumbTip),
              let indexMCP = pt(.indexMCP),
              let indexPIP = pt(.indexPIP),
              let indexTip = pt(.indexTip),
              let middleMCP = pt(.middleMCP),
              let middlePIP = pt(.middlePIP),
              let middleTip = pt(.middleTip),
              let ringMCP = pt(.ringMCP),
              let ringPIP = pt(.ringPIP),
              let ringTip = pt(.ringTip),
              let littleMCP = pt(.littleMCP),
              let littlePIP = pt(.littlePIP),
              let littleTip = pt(.littleTip) else {
            return nil
        }
        return HandJointsSnapshot(
            timestampMs: timestampMs,
            wrist: wrist,
            thumbTip: thumbTip,
            indexMCP: indexMCP,
            indexPIP: indexPIP,
            indexTip: indexTip,
            middleMCP: middleMCP,
            middlePIP: middlePIP,
            middleTip: middleTip,
            ringMCP: ringMCP,
            ringPIP: ringPIP,
            ringTip: ringTip,
            littleMCP: littleMCP,
            littlePIP: littlePIP,
            littleTip: littleTip
        )
    }
}
