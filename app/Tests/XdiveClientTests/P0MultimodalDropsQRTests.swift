import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Suite("P0 Multimodal, Silent Speech, Locket Drops & QR Phone Join")
struct P0MultimodalDropsQRTests {

    // MARK: - 1. VisionMultimodalTracker: eye and hand geometry, gaze

    @Test("EAR computes lower ratio for closed eyes and higher ratio for open eyes")
    func eyeAspectRatioOpenVsClosed() {
        let openEye: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.50),
            CGPoint(x: 0.3, y: 0.65),
            CGPoint(x: 0.7, y: 0.65),
            CGPoint(x: 1.0, y: 0.50),
            CGPoint(x: 0.7, y: 0.35),
            CGPoint(x: 0.3, y: 0.35),
        ]
        let closedEye: [CGPoint] = [
            CGPoint(x: 0.0, y: 0.50),
            CGPoint(x: 0.3, y: 0.52),
            CGPoint(x: 0.7, y: 0.52),
            CGPoint(x: 1.0, y: 0.50),
            CGPoint(x: 0.7, y: 0.48),
            CGPoint(x: 0.3, y: 0.48),
        ]
        #expect(EyeLandmarkGeometry.eyeAspectRatio(points: openEye) > 0.25)
        #expect(EyeLandmarkGeometry.eyeAspectRatio(points: closedEye) < 0.08)
    }

    @Test func visionAdvertisesNoDiscreteGestureDetectors() {
        #expect(VisionMultimodalTracker.sees.isEmpty)
    }

    @Test func handGeometryMeasuresDistanceExtensionAndSourceScopedVelocity() {
        var extractor = HandDynamicsExtractor()
        let pinchHand = HandJointsSnapshot(
            timestampMs: 100,
            wrist: CGPoint(x: 0.50, y: 0.20),
            thumbTip: CGPoint(x: 0.45, y: 0.45),
            indexMCP: CGPoint(x: 0.46, y: 0.35),
            indexPIP: CGPoint(x: 0.46, y: 0.42),
            indexTip: CGPoint(x: 0.46, y: 0.46),
            middleMCP: CGPoint(x: 0.50, y: 0.35),
            middlePIP: CGPoint(x: 0.50, y: 0.36),
            middleTip: CGPoint(x: 0.50, y: 0.30),
            ringMCP: CGPoint(x: 0.54, y: 0.35),
            ringPIP: CGPoint(x: 0.54, y: 0.36),
            ringTip: CGPoint(x: 0.54, y: 0.30),
            littleMCP: CGPoint(x: 0.58, y: 0.34),
            littlePIP: CGPoint(x: 0.58, y: 0.35),
            littleTip: CGPoint(x: 0.58, y: 0.29)
        )
        let close = extractor.ingest(pinchHand, sourceID: "first")
        #expect(abs(close.pinchDistance - hypot(0.01, 0.01)) < 0.0001)
        #expect(close.extendedFingers == 1)
        #expect(close.velocity == .zero)
        #expect(!close.isPinching)

        // Open hand with four extended fingers and the thumb spread out.
        let palmHand = HandJointsSnapshot(
            timestampMs: 200,
            wrist: CGPoint(x: 0.50, y: 0.15),
            thumbTip: CGPoint(x: 0.30, y: 0.42),
            indexMCP: CGPoint(x: 0.43, y: 0.35),
            indexPIP: CGPoint(x: 0.42, y: 0.48),
            indexTip: CGPoint(x: 0.41, y: 0.62),
            middleMCP: CGPoint(x: 0.50, y: 0.36),
            middlePIP: CGPoint(x: 0.50, y: 0.52),
            middleTip: CGPoint(x: 0.50, y: 0.67),
            ringMCP: CGPoint(x: 0.57, y: 0.35),
            ringPIP: CGPoint(x: 0.58, y: 0.49),
            ringTip: CGPoint(x: 0.59, y: 0.63),
            littleMCP: CGPoint(x: 0.63, y: 0.33),
            littlePIP: CGPoint(x: 0.66, y: 0.44),
            littleTip: CGPoint(x: 0.69, y: 0.56)
        )
        let open = extractor.ingest(palmHand, sourceID: "first")
        #expect(open.extendedFingers == 4)
        #expect(open.pinchDistance > close.pinchDistance)
        #expect(abs(open.velocity.x - (-0.5)) < 0.0001)
        #expect(abs(open.velocity.y - 1.6) < 0.0001)
        #expect(abs(open.wristAngleRad - .pi / 2) < 0.0001)
        #expect(!open.isPinching)
        #expect(extractor.ingest(pinchHand, sourceID: "second").velocity == .zero)
        extractor.reset()
        #expect(extractor.ingest(palmHand, sourceID: "second").velocity == .zero)

        let frame = DynamicsFrame(sourceID: "first", timestampMs: palmHand.timestampMs, hand: open)
        let control = DirectPlaneMapper().evaluate(frame, bindings: [], screenBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(control.actions.isEmpty && control.unboundActiveFeatures.isEmpty)
    }

    @Test("GazeCursorState ingests live mapped gaze points when gazeEnabled is true")
    @MainActor
    func gazeCursorStatePipeline() {
        let state = GazeCursorState()
        state.gazeEnabled = true
        state.showGazeCursor = false // Even hidden, live gaze continues!
        let pt = EyeLandmarkGeometry.mapGazeToScreen(
            leftPupilRatio: CGPoint(x: 0.5, y: 0.5),
            rightPupilRatio: CGPoint(x: 0.5, y: 0.5),
            headYawRad: 0.1,
            headPitchRad: -0.05,
            screenBounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let ingested = state.ingestGazeSample(rawPoint: pt, atMs: 1000, confidence: 0.95, blinkLevel: 0.0)
        #expect(ingested != nil)
        #expect(state.livePoint != nil)
        #expect(state.shouldRenderCursorPixels == false)
    }

    // MARK: - 2. HeadphoneSilentSpeechBridge: IMU feature extraction, matching & safe fallback

    @Test("SilentSpeechMatcher extracts features, enrolls words, and classifies matching IMU sequences")
    func silentSpeechEnrollmentAndMatch() {
        func makeSamples(phaseShift: Double, scale: Double) -> [HeadphoneIMUSample] {
            (0..<24).map { i in
                let t = Double(i) * 0.02
                return HeadphoneIMUSample(
                    timestamp: t,
                    rotationRate: [
                        sin(t * 10.0 + phaseShift) * 0.25 * scale,
                        cos(t * 7.0 + phaseShift) * 0.12 * scale,
                        sin(t * 5.0) * 0.05 * scale,
                    ],
                    userAcceleration: [
                        cos(t * 9.0 + phaseShift) * 0.03 * scale,
                        sin(t * 6.0) * 0.02 * scale,
                        0.01 * scale,
                    ]
                )
            }
        }
        let yesSamples = makeSamples(phaseShift: 0.0, scale: 1.0)
        let stopSamples = makeSamples(phaseShift: 2.1, scale: 1.0)
        let yesTemplate = SilentSpeechMatcher.enrollTemplate(word: "yes", samples: yesSamples)
        let stopTemplate = SilentSpeechMatcher.enrollTemplate(word: "stop", samples: stopSamples)
        #expect(yesTemplate != nil)
        #expect(stopTemplate != nil)
        #expect(yesTemplate!.features.count == 26) // 18 stats + 8 envelope bins

        // Slightly quieter repeat of "yes" should still match "yes" cleanly
        let query = makeSamples(phaseShift: 0.05, scale: 0.8)
        let hit = SilentSpeechMatcher.classify(samples: query, templates: [yesTemplate!, stopTemplate!], threshold: 0.85)
        #expect(hit?.word == "yes")
        #expect((hit?.confidence ?? 0) >= 0.85)
    }

    @Test("HeadphoneSilentSpeechBridge handles missing AirPods safely without crashing")
    @MainActor
    func silentSpeechSafeNoAirPodsFallback() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-ss-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bridge = HeadphoneSilentSpeechBridge(templatesFileURL: tmp)
        // Starting on a Mac/CI without AirPods must never throw or crash.
        bridge.start()
        bridge.stop()
        #expect(bridge.isListening == false)
    }

    // MARK: - 3. QR Phone Join: Exact pixel size & offline CIQRCodeGenerator output

    @Test("ShareQRCodeGenerator builds crisp non-nil QR image at exact pixel size for join.goxdive.com E2EE URL")
    func qrCodeGenerationExactDimensions() {
        let joinURL = "https://join.goxdive.com/r/room-4821-live#t=tok-abc123&k=key-xyz987"
        let cg = ShareQRCodeGenerator.makeCGImage(from: joinURL, pixelSize: 220)
        #expect(cg != nil)
        #expect(cg?.width == 220)
        #expect(cg?.height == 220)

        let ns = ShareQRCodeGenerator.makeNSImage(from: joinURL, pixelSize: 180)
        #expect(ns != nil)
        #expect(ns?.size == NSSize(width: 180, height: 180))

        // Empty string refuses gracefully
        #expect(ShareQRCodeGenerator.makeCGImage(from: "   ", pixelSize: 220) == nil)
    }
}
