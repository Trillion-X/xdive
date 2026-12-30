// Live gaze and hand geometry from the shared camera, with bounded Vision work.

import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import SharedCameraBus
import Vision
import XdiveCore

// Input accepted by the legacy explicit trigger dispatcher. Vision never produces these events.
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

// MARK: - Hand Geometry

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

public struct HandDynamicsExtractor: Sendable {
    private var previous: (sourceID: String, hand: HandJointsSnapshot)?

    public init() {}

    public mutating func reset() {
        previous = nil
    }

    public mutating func ingest(_ hand: HandJointsSnapshot, sourceID: String) -> HandDynamics {
        let indexExt = Self.isExtended(tip: hand.indexTip, pip: hand.indexPIP, mcp: hand.indexMCP, wrist: hand.wrist)
        let middleExt = Self.isExtended(tip: hand.middleTip, pip: hand.middlePIP, mcp: hand.middleMCP, wrist: hand.wrist)
        let ringExt = Self.isExtended(tip: hand.ringTip, pip: hand.ringPIP, mcp: hand.ringMCP, wrist: hand.wrist)
        let littleExt = Self.isExtended(tip: hand.littleTip, pip: hand.littlePIP, mcp: hand.littleMCP, wrist: hand.wrist)
        let count = [indexExt, middleExt, ringExt, littleExt].filter { $0 }.count
        let pinchDist = Self.distance(hand.thumbTip, hand.indexTip)
        var vel = CGPoint.zero
        if let previous, previous.sourceID == sourceID {
            let dt = (hand.timestampMs - previous.hand.timestampMs) / 1000.0
            if dt > 0.004 && dt < 0.5 {
                let tip = previous.hand.indexTip
                vel = CGPoint(x: (hand.indexTip.x - tip.x) / dt, y: (hand.indexTip.y - tip.y) / dt)
            }
        }
        previous = (sourceID, hand)
        let wristAngle = atan2(Double(hand.middleMCP.y - hand.wrist.y), Double(hand.middleMCP.x - hand.wrist.x))
        return HandDynamics(
            indexTip: hand.indexTip,
            thumbTip: hand.thumbTip,
            wrist: hand.wrist,
            velocity: vel,
            pinchDistance: pinchDist,
            isPinching: false,
            extendedFingers: count,
            wristAngleRad: wristAngle
        )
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

}

// MARK: - Live Vision Tracker

@MainActor
public final class VisionMultimodalTracker: ObservableObject {
    public static let shared = VisionMultimodalTracker()
    public nonisolated static let sees: Set<String> = []

    @Published public private(set) var status: VisionTrackerStatus = .idle
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var framesProcessed: UInt64 = 0

    /// Runs on the Vision queue before the UI receives the frame.
    public nonisolated(unsafe) var onDynamicsFrame: (@Sendable (DynamicsFrame) -> Void)?
    /// Local camera evidence for the duplex compositor, before Vision extracts geometry.
    public nonisolated(unsafe) var onCameraKeyframe: (@Sendable (CameraFramePacket) -> Void)?

    nonisolated(unsafe) var onObservation: (@Sendable (CameraFramePacket, DynamicsFrame, Bool) -> Void)?

    private final class BackpressureBox: @unchecked Sendable {
        let lock = NSLock()
        var isProcessingFrame: Bool = false
        // Accessed only on visionQueue.
        var handDynamics = HandDynamicsExtractor()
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
                    self?.enqueueFrame(packet, trackFace: trackFace, trackHands: trackHands, screenBounds: screenBounds, local: true)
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
        visionQueue.async { [backpressure] in backpressure.handDynamics.reset() }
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
        screenBounds: CGRect,
        local: Bool = false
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
            self.processFrame(packet, trackFace: trackFace, trackHands: trackHands, screenBounds: screenBounds, local: local)
        }
    }

    private nonisolated func processFrame(
        _ packet: CameraFramePacket,
        trackFace: Bool,
        trackHands: Bool,
        screenBounds: CGRect,
        local: Bool
    ) {
        onCameraKeyframe?(packet)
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
            backpressure.handDynamics.reset()
            return
        }

        let tsMs = packet.timestampMs
        var gazeSample: (point: CGPoint, confidence: Double, blinkLevel: Double)?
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
            gazeSample = (screenPt, Double(face.confidence), blinkLevel)
            faceDynamics = FaceDynamics(
                gazeScreenPoint: screenPt,
                leftEAR: leftEAR,
                rightEAR: rightEAR,
                headYawRad: yaw,
                headPitchRad: pitch,
                blinkLevel: blinkLevel
            )
        }

        if let handObs = handRequest?.results?.first,
           let snapshot = Self.extractHandSnapshot(from: handObs, timestampMs: tsMs) {
            handDynamics = backpressure.handDynamics.ingest(snapshot, sourceID: packet.deviceUID)
        } else {
            backpressure.handDynamics.reset()
        }

        // Emit domain-agnostic DynamicsFrame immediately on visionQueue (hardware speed, zero LLM, zero main-thread lag).
        let dynamics = DynamicsFrame(
            sourceID: packet.deviceUID,
            timestampMs: tsMs,
            hand: handDynamics,
            face: faceDynamics
        )
        onDynamicsFrame?(dynamics)
        onObservation?(packet, dynamics, local)

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.framesProcessed &+= 1
            if let sample = gazeSample, self.gazeState.gazeEnabled {
                _ = self.gazeState.ingestGazeSample(
                    rawPoint: sample.point,
                    atMs: tsMs,
                    confidence: sample.confidence,
                    blinkLevel: sample.blinkLevel
                )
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
