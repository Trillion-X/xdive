import CoreGraphics
import Dispatch
import Foundation
import XCTest
import XdiveCore

final class DirectPlaneTransfersTests: XCTestCase {
    private let screen = CGRect(x: 100, y: 200, width: 200, height: 100)

    func testPreparationAccelerationAndContactFireUnderFiveMilliseconds() throws {
        for step in [1000.0 / 60, 1000.0 / 120] {
            let contact = frame(3 * step, x: 0.49, vx: 2.4)
            var timings: [UInt64] = []
            for _ in 0..<101 {
                var detector = AnticipatoryImpulseDetector()
                XCTAssertEqual(detector.phase, .idle)
                XCTAssertNil(detector.ingest(frame(0, x: 0.48, vx: -0.4)))
                XCTAssertEqual(detector.phase, .preparing)
                XCTAssertNotNil(detector.prediction)
                XCTAssertNil(detector.ingest(frame(step, x: 0.46, vx: -0.6)))
                XCTAssertNil(detector.ingest(frame(2 * step, x: 0.47, vx: 1.0)))
                XCTAssertEqual(detector.phase, .accelerating)
                XCTAssertNotNil(detector.prediction?.estimatedLeadMs)

                let start = DispatchTime.now().uptimeNanoseconds
                let action = detector.ingest(contact)
                timings.append(DispatchTime.now().uptimeNanoseconds - start)

                guard case let .impulseVector(origin, vector, magnitude, leadMs)? = action else {
                    return XCTFail("The threshold-crossing frame must fire")
                }
                XCTAssertEqual(detector.phase, .peakContact)
                XCTAssertNil(detector.prediction)
                XCTAssertEqual(origin, try XCTUnwrap(contact.hand).indexTip)
                XCTAssertEqual(vector, CGVector(dx: 2.4, dy: 0))
                XCTAssertEqual(magnitude, 2.4, accuracy: 1e-9)
                XCTAssertEqual(leadMs, step, accuracy: 1e-9)
                XCTAssertNil(detector.ingest(frame(4 * step, x: 0.53, vx: 2.5)))
                XCTAssertEqual(detector.phase, .cooldown)
                XCTAssertNil(detector.ingest(frame(200, x: 0.55, vx: 0)))
                XCTAssertEqual(detector.phase, .idle)
            }
            XCTAssertLessThan(timings.sorted()[95], 5_000_000, "Contact compute p95 in nanoseconds")
        }
    }

    func testBackswingAbortReturnsToIdleAndEmitsNoAction() {
        var detector = AnticipatoryImpulseDetector(anticipateAbortSafe: true)
        XCTAssertNil(detector.ingest(frame(0, x: 0.60, vx: -0.40)))
        XCTAssertNil(detector.ingest(frame(10, x: 0.59, vx: -0.85)))
        XCTAssertEqual(detector.phase, .preparing)
        XCTAssertNil(detector.ingest(frame(20, x: 0.585, vx: -0.52)))
        XCTAssertEqual(detector.phase, .idle)
        XCTAssertNil(detector.prediction)
        XCTAssertNil(detector.ingest(frame(30, x: 0.59, vx: 1.4)))
        XCTAssertNil(detector.ingest(frame(40, x: 0.61, vx: 2.5)))
        XCTAssertNil(detector.ingest(frame(50, x: 0.61, vx: 0)))
        XCTAssertEqual(detector.phase, .idle)
        XCTAssertNil(detector.ingest(frame(60, x: 0.60, vx: -0.45)))
        XCTAssertEqual(detector.phase, .preparing)
    }

    func testPrecontactDecelerationAndTrackingLossCannotCommit() {
        var detector = AnticipatoryImpulseDetector()
        XCTAssertNil(detector.ingest(frame(0, x: 0.48, vx: -0.4)))
        XCTAssertNil(detector.ingest(frame(10, x: 0.49, vx: 1.25)))
        XCTAssertEqual(detector.phase, .accelerating)
        XCTAssertNil(detector.ingest(frame(20, x: 0.50, vx: 0.9)))
        XCTAssertEqual(detector.phase, .idle)
        XCTAssertNil(detector.ingest(frame(30, x: 0.53, vx: 2.4)))

        detector.reset()
        XCTAssertNil(detector.ingest(frame(100, x: 0.48, vx: -0.4)))
        XCTAssertNil(detector.ingest(frame(110, x: 0.49, vx: 1.25)))
        XCTAssertNil(detector.ingest(DynamicsFrame(sourceID: "sensor", timestampMs: 120)))
        XCTAssertEqual(detector.phase, .idle)
        XCTAssertNil(detector.ingest(frame(115, x: 0.53, vx: 2.4)))
        XCTAssertNil(detector.ingest(frame(130, x: 0.54, vx: 2.4)))
    }

    func testFidelitySpectrumSteersDirectionAndPreservesSpeed() throws {
        let target = CGPoint(x: 0.49, y: 0.9)
        let actual = try impulse(fidelity: 0, target: target)
        let assisted = try impulse(fidelity: 0.5, target: target)
        let intended = try impulse(fidelity: 1, target: target)
        XCTAssertEqual(actual.vector.dx, 2.4, accuracy: 1e-9)
        XCTAssertEqual(actual.vector.dy, 0, accuracy: 1e-9)
        XCTAssertEqual(assisted.vector.dx, assisted.vector.dy, accuracy: 1e-9)
        XCTAssertGreaterThan(assisted.vector.dx, 0)
        XCTAssertEqual(intended.vector.dx, 0, accuracy: 1e-9)
        XCTAssertEqual(intended.vector.dy, 2.4, accuracy: 1e-9)
        for result in [actual, assisted, intended] {
            XCTAssertEqual(result.magnitude, 2.4, accuracy: 1e-9)
            XCTAssertEqual(hypot(result.vector.dx, result.vector.dy), 2.4, accuracy: 1e-9)
        }
        let fallback = try impulse(fidelity: 1, target: nil)
        XCTAssertEqual(fallback.vector, actual.vector)
        var transfer = CompiledBindingTransfer(fidelity: "actual", anticipateAbortSafe: false)
        XCTAssertEqual(AnticipatoryImpulseDetector(transfer: transfer).fidelityValue, 0)
        XCTAssertFalse(AnticipatoryImpulseDetector(transfer: transfer).anticipateAbortSafe)
        transfer.fidelity = "intended"
        XCTAssertEqual(AnticipatoryImpulseDetector(transfer: transfer).fidelityValue, 1)
        XCTAssertEqual(AnticipatoryImpulseDetector(transfer: transfer, fidelityValue: 0.25).fidelityValue, 0.25)
    }

    func testInkCapturesSmoothedHandAndGazePointsAndUndoesInOrder() {
        var ink = ContinuousInkTransfer(transfer: .init(marginInset: 0, mirrorX: false, beta: 0))
        let start = ink.ingest(frame(0, x: 0.25), input: .hand, engaged: true, routeID: "panel", screenBounds: screen)
        guard case let .beginInk(route, stroke, startPoint)? = start.first else {
            return XCTFail("Engagement must start a stroke")
        }
        XCTAssertEqual(route, "panel")
        XCTAssertEqual(startPoint.position, CGPoint(x: 150, y: 250))
        XCTAssertEqual(startPoint.timestampMs, 0)
        let moved = ink.ingest(frame(16, x: 0.75), input: .hand, engaged: true, routeID: "panel", screenBounds: screen)
        guard case let .appendInk(_, continuedStroke, smoothPoint)? = moved.first else {
            return XCTFail("Movement must append to the stroke")
        }
        XCTAssertEqual(continuedStroke, stroke)
        XCTAssertGreaterThan(smoothPoint.position.x, 150)
        XCTAssertLessThan(smoothPoint.position.x, 250)
        XCTAssertEqual(smoothPoint.timestampMs, 16)
        XCTAssertEqual(
            ink.ingest(frame(32), input: .hand, engaged: false, routeID: "panel", screenBounds: screen),
            [.endInk(routeID: "panel", strokeID: stroke)]
        )

        let gaze = ink.ingest(
            gazeFrame(48, y: 235), input: .gaze, engaged: true, routeID: "projection", screenBounds: screen
        )
        guard case let .beginInk(_, gazeStroke, gazePoint)? = gaze.first else {
            return XCTFail("Gaze engagement must start a stroke")
        }
        XCTAssertEqual(gazePoint.position, CGPoint(x: 200, y: 235))
        XCTAssertEqual(ink.finish(), .endInk(routeID: "projection", strokeID: gazeStroke))
        XCTAssertEqual(ink.undo(), .removeInk(routeID: "projection", strokeID: gazeStroke))
        XCTAssertEqual(ink.undo(), .removeInk(routeID: "panel", strokeID: stroke))
        XCTAssertNil(ink.undo())
    }

    func testInkRouteSwitchEndsOldStrokeAndCancelRemovesOnlyNewStroke() {
        var ink = ContinuousInkTransfer()
        _ = ink.ingest(frame(0), input: .hand, engaged: true, routeID: "panel", screenBounds: screen)
        let switched = ink.ingest(frame(16), input: .hand, engaged: true, routeID: "projection", screenBounds: screen)
        XCTAssertEqual(switched.count, 2)
        XCTAssertEqual(switched.first, .endInk(routeID: "panel", strokeID: 1))
        XCTAssertEqual(ink.cancel(), .removeInk(routeID: "projection", strokeID: 2))
        XCTAssertEqual(ink.undo(), .removeInk(routeID: "panel", strokeID: 1))
    }

    func testHandAndGazeScrollAtSixtyHertzAndStopOnRelease() {
        for rate in [60, 120] {
            let step = 1000.0 / Double(rate)
            var transfer = ContinuousScrollAndPerceptionTransfer(initialLevels: initialLevels)
            XCTAssertTrue(transfer.ingest(frame(0, vy: 0.5), scrollInput: .hand).isEmpty)
            var deltas: [Double] = []
            for index in 1...rate {
                for action in transfer.ingest(frame(Double(index) * step, vy: 0.5), scrollInput: .hand) {
                    if case let .scroll(delta) = action { deltas.append(delta) }
                }
            }
            XCTAssertEqual(deltas.count, 60)
            XCTAssertGreaterThan(deltas.first ?? 0, 0)
            XCTAssertGreaterThan(deltas.last ?? 0, deltas.first ?? 0)
            XCTAssertEqual(deltas.last ?? 0, 800 * 0.5 / 60, accuracy: 1e-6)
            XCTAssertTrue(transfer.ingest(frame(1000 + step, vy: 0.5)).isEmpty)
        }

        var gaze = ContinuousScrollAndPerceptionTransfer(initialLevels: initialLevels)
        XCTAssertTrue(gaze.ingest(gazeFrame(0, y: 250), scrollInput: .gaze, gazeBounds: screen).isEmpty)
        let moved = gaze.ingest(gazeFrame(1000.0 / 60, y: 251), scrollInput: .gaze, gazeBounds: screen)
        guard case let .scroll(delta)? = moved.first else { return XCTFail("Gaze movement must scroll") }
        XCTAssertLessThan(delta, 0)
        let lost = DynamicsFrame(sourceID: "sensor", timestampMs: 2000.0 / 60)
        XCTAssertTrue(gaze.ingest(lost, scrollInput: .gaze, gazeBounds: screen).isEmpty)
        XCTAssertTrue(gaze.ingest(gazeFrame(50, y: 280), scrollInput: .gaze, gazeBounds: screen).isEmpty)
    }

    func testPerceptionLevelsSmoothAndFollowNewOutputRoutes() {
        var transfer = ContinuousScrollAndPerceptionTransfer(initialLevels: initialLevels)
        let target = ContinuousScrollAndPerceptionTransfer.Levels(volume: 0.8, balance: -0.7, scale: 2.0, isolation: 1)
        let step = 1000.0 / 60
        let initial = transfer.ingest(frame(0), targetLevels: target, routes: .init(audio: "speaker", display: "panel"))
        XCTAssertEqual(initial, [
            .audioLevel(routeID: "speaker", volume: 0.2, balance: 0),
            .displayRoute(routeID: "panel", scale: 1, isolation: 0),
        ])
        let adjusting = transfer.ingest(frame(step), targetLevels: target)
        let eased = transfer.levels
        XCTAssertEqual(adjusting, [
            .audioLevel(routeID: "speaker", volume: eased.volume, balance: eased.balance),
            .displayRoute(routeID: "panel", scale: eased.scale, isolation: eased.isolation),
        ])
        XCTAssertGreaterThan(eased.volume, 0.2)
        XCTAssertLessThan(eased.volume, target.volume)
        XCTAssertLessThan(eased.balance, 0)
        XCTAssertGreaterThan(eased.balance, target.balance)
        XCTAssertGreaterThan(eased.scale, 1)
        XCTAssertLessThan(eased.scale, target.scale)
        XCTAssertGreaterThan(eased.isolation, 0)
        XCTAssertLessThan(eased.isolation, target.isolation)

        let rerouted = transfer.ingest(
            frame(step * 1.5), targetLevels: target, routes: .init(audio: "headset", display: "projection")
        )
        XCTAssertEqual(rerouted, [
            .audioLevel(routeID: "headset", volume: eased.volume, balance: eased.balance),
            .displayRoute(routeID: "projection", scale: eased.scale, isolation: eased.isolation),
        ])
        for index in 2...60 {
            _ = transfer.ingest(frame(Double(index) * step), targetLevels: target)
        }
        XCTAssertEqual(transfer.levels.volume, target.volume, accuracy: 1e-9)
        XCTAssertEqual(transfer.levels.balance, target.balance, accuracy: 1e-9)
        XCTAssertEqual(transfer.levels.scale, target.scale, accuracy: 1e-9)
        XCTAssertEqual(transfer.levels.isolation, target.isolation, accuracy: 1e-9)
    }

    private var initialLevels: ContinuousScrollAndPerceptionTransfer.Levels {
        .init(volume: 0.2, balance: 0, scale: 1, isolation: 0)
    }

    private func impulse(fidelity: Double, target: CGPoint?) throws -> (vector: CGVector, magnitude: Double) {
        var detector = AnticipatoryImpulseDetector(fidelityValue: fidelity)
        _ = detector.ingest(frame(0, x: 0.48, vx: -0.4), intendedTarget: target)
        _ = detector.ingest(frame(10, x: 0.46, vx: -0.6), intendedTarget: target)
        _ = detector.ingest(frame(20, x: 0.47, vx: 1), intendedTarget: target)
        let action = try XCTUnwrap(detector.ingest(frame(30, x: 0.49, vx: 2.4), intendedTarget: target))
        guard case let .impulseVector(_, vector, magnitude, _) = action else {
            XCTFail("Expected an impulse vector")
            return (.zero, 0)
        }
        return (vector, magnitude)
    }

    private func frame(_ time: Double, x: Double = 0.5, vx: Double = 0, vy: Double = 0) -> DynamicsFrame {
        DynamicsFrame(
            sourceID: "sensor",
            timestampMs: time,
            hand: HandDynamics(
                indexTip: CGPoint(x: x, y: 0.5),
                thumbTip: CGPoint(x: x, y: 0.45),
                wrist: CGPoint(x: x, y: 0.35),
                velocity: CGPoint(x: vx, y: vy),
                pinchDistance: 0.05,
                isPinching: false
            )
        )
    }

    private func gazeFrame(_ time: Double, y: Double) -> DynamicsFrame {
        DynamicsFrame(
            sourceID: "sensor",
            timestampMs: time,
            face: FaceDynamics(gazeScreenPoint: CGPoint(x: 200, y: y))
        )
    }
}
