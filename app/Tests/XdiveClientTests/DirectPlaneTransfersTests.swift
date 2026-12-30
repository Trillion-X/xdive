import CoreGraphics
import Foundation
import XCTest
import XdiveCore

final class DirectPlaneTransfersTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func handFrame(
        timeMs: Double,
        wrist: CGPoint,
        tip: CGPoint? = nil,
        velocity: CGPoint = .zero,
        sourceID: String = "cam-1"
    ) -> DynamicsFrame {
        let tipPoint = tip ?? CGPoint(x: wrist.x + 0.05, y: wrist.y + 0.08)
        let hand = HandDynamics(
            indexTip: tipPoint,
            thumbTip: CGPoint(x: tipPoint.x - 0.05, y: tipPoint.y - 0.04),
            wrist: wrist,
            velocity: velocity,
            pinchDistance: 0.12,
            isPinching: false
        )
        return DynamicsFrame(sourceID: sourceID, timestampMs: timeMs, hand: hand)
    }

    func testPreparationAccelerationAndContactFireUnderFiveMilliseconds() {
        var detector = AnticipatoryImpulseDetector(positionFeatureKey: "hand.wrist", tipFeatureKey: "hand.index_tip", velocityFeatureKey: "hand.velocity", fidelityValue: 0.0, anticipateAbortSafe: true)
        let stepMs = 1000.0 / 60.0
        var elapsedSamplesMs: [Double] = []
        var fired: [DirectPlaneAction] = []

        // Backswing (preparation) then fast forward acceleration to contact
        let speeds: [(Double, Double)] = [
            (-0.7, 0.0), (-0.8, 0.0), (0.65, 0.1), (1.1, 0.15), (1.55, 0.2), (2.25, 0.25),
        ]
        var x = 0.5
        for (idx, (vx, vy)) in speeds.enumerated() {
            x += vx * (stepMs / 1000.0)
            let frame = handFrame(timeMs: Double(idx) * stepMs, wrist: CGPoint(x: x, y: 0.5), velocity: CGPoint(x: vx, y: vy))
            let start = DispatchTime.now().uptimeNanoseconds
            let actions = detector.ingest(frame, targetActionID: "os.impulse_drag", bindingID: "swing-1")
            let dtMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            elapsedSamplesMs.append(dtMs)
            fired.append(contentsOf: actions)
        }
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired[0].actionID, "os.impulse_drag")
        if case .impulse(_, let vec, let mag, _) = fired[0].payload {
            XCTAssertGreaterThan(vec.dx, 1.8)
            XCTAssertGreaterThan(mag, 1.85)
        } else {
            XCTFail("Expected .impulse payload")
        }
        let sorted = elapsedSamplesMs.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        XCTAssertLessThan(p95, 5.0)
    }

    func testMidBackswingAbortProducesZeroActions() {
        var detector = AnticipatoryImpulseDetector(positionFeatureKey: "hand.wrist", tipFeatureKey: "hand.index_tip", velocityFeatureKey: "hand.velocity", anticipateAbortSafe: true)
        let frames = [
            handFrame(timeMs: 0, wrist: CGPoint(x: 0.5, y: 0.5), velocity: CGPoint(x: -0.7, y: 0)),
            handFrame(timeMs: 16, wrist: CGPoint(x: 0.48, y: 0.5), velocity: CGPoint(x: -0.9, y: 0)),
            handFrame(timeMs: 32, wrist: CGPoint(x: 0.47, y: 0.5), velocity: CGPoint(x: -0.2, y: 0)),
            handFrame(timeMs: 48, wrist: CGPoint(x: 0.47, y: 0.5), velocity: CGPoint(x: 0.0, y: 0)),
        ]
        let actions = frames.flatMap { detector.ingest($0, targetActionID: "os.impulse_drag") }
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(detector.phase, .idle)
    }

    func testActualVsIntendedFidelitySpectrumPreservesSpeed() {
        var actualDetector = AnticipatoryImpulseDetector(positionFeatureKey: "hand.wrist", tipFeatureKey: "hand.index_tip", velocityFeatureKey: "hand.velocity", fidelityValue: 0.0)
        var intendedDetector = AnticipatoryImpulseDetector(positionFeatureKey: "hand.wrist", tipFeatureKey: "hand.index_tip", velocityFeatureKey: "hand.velocity", fidelityValue: 1.0)
        let target = CGPoint(x: 0.55, y: 0.95) // straight up from tip

        let frames = [
            handFrame(timeMs: 0, wrist: CGPoint(x: 0.5, y: 0.5), velocity: CGPoint(x: 0.8, y: 0.0)),
            handFrame(timeMs: 16, wrist: CGPoint(x: 0.52, y: 0.5), velocity: CGPoint(x: 1.4, y: 0.0)),
            handFrame(timeMs: 32, wrist: CGPoint(x: 0.55, y: 0.5), velocity: CGPoint(x: 2.2, y: 0.0)),
        ]
        var actualVec: CGVector?
        var intendedVec: CGVector?
        for f in frames {
            if case .impulse(_, let v, _, _)? = actualDetector.ingest(f, targetActionID: "act", intendedTarget: target).first?.payload { actualVec = v }
            if case .impulse(_, let v, _, _)? = intendedDetector.ingest(f, targetActionID: "act", intendedTarget: target).first?.payload { intendedVec = v }
        }
        XCTAssertNotNil(actualVec)
        XCTAssertNotNil(intendedVec)
        XCTAssertGreaterThan(actualVec!.dx, 2.0)
        XCTAssertGreaterThan(intendedVec!.dy, 2.0)
        let actualSpeed = hypot(actualVec!.dx, actualVec!.dy)
        let intendedSpeed = hypot(intendedVec!.dx, intendedVec!.dy)
        XCTAssertEqual(actualSpeed, intendedSpeed, accuracy: 0.05)
    }

    func testInkCapturesArbitraryCustomFeatureAndUndoesInReverseOrder() {
        var ink = ContinuousInkTransfer()
        let f1 = DynamicsFrame(sourceID: "ring-1", timestampMs: 0, customSignals: ["ring.tip": .vec2(CGPoint(x: 0.5, y: 0.5))])
        let f2 = DynamicsFrame(sourceID: "ring-1", timestampMs: 16, customSignals: ["ring.tip": .vec2(CGPoint(x: 0.45, y: 0.55))])
        let f3 = DynamicsFrame(sourceID: "ring-1", timestampMs: 32, customSignals: ["ring.tip": .vec2(CGPoint(x: 0.45, y: 0.55))])

        let a1 = ink.ingest(f1, featureKey: "ring.tip", targetActionID: "overlay.ink_stroke", engaged: true, routeID: "projector-1", screenBounds: screen)
        let a2 = ink.ingest(f2, featureKey: "ring.tip", targetActionID: "overlay.ink_stroke", engaged: true, routeID: "projector-1", screenBounds: screen)
        let a3 = ink.ingest(f3, featureKey: "ring.tip", targetActionID: "overlay.ink_stroke", engaged: false, routeID: "projector-1", screenBounds: screen)

        XCTAssertEqual(a1.first?.phase, "begin")
        XCTAssertEqual(a1.first?.routeID, "projector-1")
        XCTAssertEqual(a2.first?.phase, "append")
        XCTAssertEqual(a3.first?.phase, "end")
        XCTAssertEqual(ink.undoCount, 1)

        let undone = ink.undo(targetActionID: "overlay.ink_stroke")
        XCTAssertEqual(undone?.phase, "remove")
        XCTAssertEqual(ink.undoCount, 0)
    }

    func testScrollAndPerceptionLevelsWorkWithOpenFeatureKeysAndZeroAI() {
        var transfer = ContinuousScrollAndPerceptionTransfer()
        var scrollCount = 0
        var audioEvents = 0
        var displayEvents = 0

        for idx in 0..<6 {
            let f = handFrame(timeMs: Double(idx) * 17.0, wrist: CGPoint(x: 0.5, y: 0.5), velocity: CGPoint(x: 0.0, y: 0.6))
            let actions = transfer.ingest(
                f,
                scrollFeatureKey: "hand.velocity",
                scrollTargetActionID: "os.scroll",
                scrollEngaged: true,
                screenBounds: screen,
                targetLevels: .init(volume: 0.9, balance: -0.2, scale: 1.5, isolation: 0.4),
                routes: .init(audio: "airpods-1", display: "projector-1"),
                audioTargetActionID: "perception.audio_level",
                displayTargetActionID: "perception.display_route"
            )
            for act in actions {
                if act.actionID == "os.scroll" { scrollCount += 1 }
                if act.actionID == "perception.audio_level" { audioEvents += 1 }
                if act.actionID == "perception.display_route" { displayEvents += 1 }
            }
        }
        XCTAssertGreaterThan(scrollCount, 0)
        XCTAssertGreaterThan(audioEvents, 0)
        XCTAssertGreaterThan(displayEvents, 0)
    }
}
