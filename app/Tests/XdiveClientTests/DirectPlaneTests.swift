import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Suite struct DirectPlaneTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func normalizedHandMapsMirroredWithCornerMargin() {
        let transfer = CompiledBindingTransfer(gain: 1.0, deadzone: 0.0, marginInset: 0.14, mirrorX: true)
        // Center of camera -> center of screen
        let center = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.5, y: 0.5), screenBounds: screen, transfer: transfer)
        #expect(abs(center.x - 720) < 1.0 && abs(center.y - 450) < 1.0)
        // User moves hand right in real life -> appears left in unmirrored camera (x <= 0.14) -> mirrored maps to right edge (1440)
        let topRight = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.10, y: 0.90), screenBounds: screen, transfer: transfer)
        #expect(abs(topRight.x - 1440) < 1.0 && abs(topRight.y - 0) < 1.0)
    }

    @Test func prePinchRollbackAnchorsClickWithoutFingerCloseTwitch() {
        let mapper = DirectPlaneMapper()
        let bindings = CompiledBindingsDocument.starter().bindings

        // User points steadily at center for 120 ms (t = 0..120)
        for t in stride(from: 0.0, through: 120.0, by: 20.0) {
            let hand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
            _ = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: t, hand: hand), bindings: bindings, screenBounds: screen)
        }

        // At t = 140 ms, user pinches — index tip twitches downward by 0.08 while closing onto thumb.
        let pinchHand = HandDynamics(indexTip: CGPoint(x: 0.58, y: 0.42), thumbTip: CGPoint(x: 0.57, y: 0.42), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.02, isPinching: true)
        let downCmds = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 140, hand: pinchHand), bindings: bindings, screenBounds: screen)
        guard case .mouseDown(let anchor)? = downCmds.first else {
            Issue.record("Expected mouseDown on pinch engage, got \(downCmds)")
            return
        }
        // Anchor rolled back to ~60 ms (center 720, 450), NOT the twitched spot!
        #expect(abs(anchor.x - 720) < 10.0 && abs(anchor.y - 450) < 10.0)

        // Next held frame stays stationary at the pinched tip -> MUST NOT turn a click into a drag!
        let heldSame = HandDynamics(indexTip: CGPoint(x: 0.58, y: 0.42), thumbTip: CGPoint(x: 0.57, y: 0.42), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.02, isPinching: true)
        let heldCmds = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 160, hand: heldSame), bindings: bindings, screenBounds: screen)
        #expect(!heldCmds.contains(where: { if case .mouseDrag = $0 { return true }; return false }), "stationary pinch click must not convert to drag")

        // Release pinch -> mouseUp at the exact same anchor
        let releaseHand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.12, isPinching: false)
        let upCmds = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 180, hand: releaseHand), bindings: bindings, screenBounds: screen)
        #expect(upCmds.contains(.mouseUp(anchor)))
    }

    @Test func emergencyStopAndSourceSwitchAlwaysReleaseHeldMouse() {
        let mapper = DirectPlaneMapper()
        let bindings = CompiledBindingsDocument.starter().bindings
        let pinch = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.5, y: 0.5), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.01, isPinching: true)
        _ = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: pinch), bindings: bindings, screenBounds: screen)
        // Switching to a second camera releases held mouse cleanly before processing cam-2
        let cam2 = mapper.ingest(DynamicsFrame(sourceID: "cam-2", timestampMs: 30, hand: pinch), bindings: bindings, screenBounds: screen)
        #expect(cam2.contains(where: { if case .mouseUp = $0 { return true }; return false }))
        // Emergency release returns mouseUp and clears held state
        let stopUp = mapper.releaseHeldMouseIfNeeded()
        #expect(stopUp != nil)
        #expect(mapper.releaseHeldMouseIfNeeded() == nil)
    }

    @Test func holdPinchAndMoveDragsThenReleases() {
        let mapper = DirectPlaneMapper()
        let bindings = CompiledBindingsDocument.starter().bindings

        let startHand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
        _ = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: startHand), bindings: bindings, screenBounds: screen)

        let engage = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.5, y: 0.5), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.01, isPinching: true)
        let down = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 30, hand: engage), bindings: bindings, screenBounds: screen)
        #expect(down.contains(where: { if case .mouseDown = $0 { return true }; return false }))

        let dragHand = HandDynamics(indexTip: CGPoint(x: 0.3, y: 0.6), thumbTip: CGPoint(x: 0.3, y: 0.6), wrist: CGPoint(x: 0.3, y: 0.3), pinchDistance: 0.01, isPinching: true)
        let drag = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 60, hand: dragHand), bindings: bindings, screenBounds: screen)
        #expect(drag.contains(where: { if case .mouseDrag = $0 { return true }; return false }))

        let release = HandDynamics(indexTip: CGPoint(x: 0.3, y: 0.6), thumbTip: CGPoint(x: 0.2, y: 0.5), wrist: CGPoint(x: 0.3, y: 0.3), pinchDistance: 0.12, isPinching: false)
        let up = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 90, hand: release), bindings: bindings, screenBounds: screen)
        #expect(up.contains(where: { if case .mouseUp = $0 { return true }; return false }))
    }

    @Test func physicalMouseMovementYieldsDirectPlaneFor600ms() {
        let mapper = DirectPlaneMapper()
        let bindings = CompiledBindingsDocument.starter().bindings

        let hand1 = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
        let first = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: hand1), bindings: bindings, screenBounds: screen)
        #expect(!first.isEmpty)

        // User moves physical trackpad 200 pt away -> direct plane yields immediately
        let hand2 = HandDynamics(indexTip: CGPoint(x: 0.45, y: 0.5), thumbTip: CGPoint(x: 0.35, y: 0.4), wrist: CGPoint(x: 0.45, y: 0.2), pinchDistance: 0.14, isPinching: false)
        let yielded = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 100, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450))
        #expect(yielded.isEmpty)

        // Still yielded at 400 ms
        let stillYielded = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 400, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450))
        #expect(stillYielded.isEmpty)

        // Resumes cleanly after 600 ms (t = 750 ms)
        let resumed = mapper.ingest(DynamicsFrame(sourceID: "cam-1", timestampMs: 750, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450))
        #expect(!resumed.isEmpty)
    }

    @Test func telemetryStatesEnforceZeroDecorativeMotionWhenEnabledAndIdle() {
        #expect(!CapabilityTelemetryState.unavailable.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.available.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.enabled.allowsLiveMotion, "Enabled idle capability MUST NOT fake motion")
        #expect(!CapabilityTelemetryState.interrupted.allowsLiveMotion)
        #expect(CapabilityTelemetryState.tracking.allowsLiveMotion)
        #expect(CapabilityTelemetryState.recognizing.allowsLiveMotion)
        #expect(CapabilityTelemetryState.acting.allowsLiveMotion)
    }

    @Test func compiledBindingStorePersistsCustomOpenDataBindings() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("compiled-bindings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = CompiledBindingStore(fileURL: tmp)
        #expect(store.current.bindings.count == 3)
        store.setEnabled(id: "hand-point-to-pointer", enabled: false)

        let reloaded = CompiledBindingStore(fileURL: tmp)
        #expect(reloaded.current.bindings.first(where: { $0.id == "hand-point-to-pointer" })?.enabled == false)

        reloaded.upsert(CompiledBinding(
            id: "wii-forehand-custom",
            label: "Forehand impulse to drag",
            sourceFeature: "hand.trajectory_impulse",
            targetAction: "os.pointer_click_drag",
            transfer: CompiledBindingTransfer(gain: 1.3, fidelity: "actual", anticipateAbortSafe: true),
            capabilityLevel: "L1_operate"
        ))
        #expect(CompiledBindingStore(fileURL: tmp).current.bindings.contains(where: { $0.id == "wii-forehand-custom" }))
    }
}
