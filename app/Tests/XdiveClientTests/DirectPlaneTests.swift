import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Suite struct DirectPlaneTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func samplePointerAndEngageBindings() -> [CompiledBinding] {
        [
            CompiledBinding(
                id: "b-move",
                label: "Spatial move",
                sourceFeature: "hand.index_tip",
                targetAction: "os.pointer_move",
                transfer: CompiledBindingTransfer(gain: 1.0, deadzone: 0.0015, marginInset: 0.14, mirrorX: true, minCutoffHz: 1.5, beta: 0.03)
            ),
            CompiledBinding(
                id: "b-engage",
                label: "Engage click & drag",
                sourceFeature: "hand.pinch",
                targetAction: "os.pointer_click_drag",
                transfer: CompiledBindingTransfer(gain: 1.0, deadzone: 0.0, marginInset: 0.14, mirrorX: true, fidelity: "actual", anticipateAbortSafe: true)
            ),
        ]
    }

    @Test func normalizedSpatialSignalMapsMirroredWithCornerMargin() {
        let transfer = CompiledBindingTransfer(gain: 1.0, deadzone: 0.0, marginInset: 0.14, mirrorX: true)
        let center = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.5, y: 0.5), screenBounds: screen, transfer: transfer)
        #expect(abs(center.x - 720) < 1.0 && abs(center.y - 450) < 1.0)
        let topRight = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.10, y: 0.90), screenBounds: screen, transfer: transfer)
        #expect(abs(topRight.x - 1440) < 1.0 && abs(topRight.y - 0) < 1.0)
    }

    @Test func preEngageRollbackAnchorsClickWithoutTwitchOrFalseDrag() {
        let mapper = DirectPlaneMapper()
        let bindings = samplePointerAndEngageBindings()

        for t in stride(from: 0.0, through: 120.0, by: 20.0) {
            let hand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
            _ = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: t, hand: hand), bindings: bindings, screenBounds: screen)
        }

        // Engage with twitch -> down at rolled-back center (720, 450)
        let pinchHand = HandDynamics(indexTip: CGPoint(x: 0.58, y: 0.42), thumbTip: CGPoint(x: 0.57, y: 0.42), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.02, isPinching: true)
        let down = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 140, hand: pinchHand), bindings: bindings, screenBounds: screen).actions
        guard let downAct = down.first(where: { $0.phase == "down" }),
              case .vec2(let anchor) = downAct.payload else {
            Issue.record("Expected down action with vec2 anchor, got \(down)")
            return
        }
        #expect(abs(anchor.x - 720) < 10.0 && abs(anchor.y - 450) < 10.0)

        // Held stationary frame MUST NOT convert click into drag
        let held = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 160, hand: pinchHand), bindings: bindings, screenBounds: screen).actions
        #expect(!held.contains(where: { $0.phase == "drag" }))

        // Release -> up at exact same anchor
        let releaseHand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.12, isPinching: false)
        let up = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 180, hand: releaseHand), bindings: bindings, screenBounds: screen).actions
        #expect(up.contains(where: { $0.phase == "up" && $0.payload == .vec2(anchor) }))
    }

    @Test func holdAndMoveDragsThenReleases() {
        let mapper = DirectPlaneMapper()
        let bindings = samplePointerAndEngageBindings()

        let startHand = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
        _ = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: startHand), bindings: bindings, screenBounds: screen)

        let engage = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.5, y: 0.5), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.01, isPinching: true)
        let down = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 30, hand: engage), bindings: bindings, screenBounds: screen).actions
        #expect(down.contains(where: { $0.phase == "down" }))

        let dragHand = HandDynamics(indexTip: CGPoint(x: 0.3, y: 0.6), thumbTip: CGPoint(x: 0.3, y: 0.6), wrist: CGPoint(x: 0.3, y: 0.3), pinchDistance: 0.01, isPinching: true)
        let drag = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 60, hand: dragHand), bindings: bindings, screenBounds: screen).actions
        #expect(drag.contains(where: { $0.phase == "drag" }))

        let release = HandDynamics(indexTip: CGPoint(x: 0.3, y: 0.6), thumbTip: CGPoint(x: 0.2, y: 0.5), wrist: CGPoint(x: 0.3, y: 0.3), pinchDistance: 0.12, isPinching: false)
        let up = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 90, hand: release), bindings: bindings, screenBounds: screen).actions
        #expect(up.contains(where: { $0.phase == "up" }))
    }

    @Test func emergencyStopAndSourceSwitchAlwaysReleaseHeldActions() {
        let mapper = DirectPlaneMapper()
        let bindings = samplePointerAndEngageBindings()
        let pinch = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.5, y: 0.5), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.01, isPinching: true)
        _ = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: pinch), bindings: bindings, screenBounds: screen)

        let cam2 = mapper.evaluate(DynamicsFrame(sourceID: "cam-2", timestampMs: 30, hand: pinch), bindings: bindings, screenBounds: screen).actions
        #expect(cam2.contains(where: { $0.phase == "up" }))

        let released = mapper.releaseHeldActionsIfNeeded()
        #expect(released.contains(where: { $0.phase == "up" }))
        #expect(mapper.releaseHeldActionsIfNeeded().isEmpty)
    }

    @Test func physicalMouseMovementYieldsDirectPlaneFor600ms() {
        let mapper = DirectPlaneMapper()
        let bindings = samplePointerAndEngageBindings()

        let hand1 = HandDynamics(indexTip: CGPoint(x: 0.5, y: 0.5), thumbTip: CGPoint(x: 0.4, y: 0.4), wrist: CGPoint(x: 0.5, y: 0.2), pinchDistance: 0.14, isPinching: false)
        let first = mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 0, hand: hand1), bindings: bindings, screenBounds: screen).actions
        #expect(!first.isEmpty)

        let hand2 = HandDynamics(indexTip: CGPoint(x: 0.45, y: 0.5), thumbTip: CGPoint(x: 0.35, y: 0.4), wrist: CGPoint(x: 0.45, y: 0.2), pinchDistance: 0.14, isPinching: false)
        #expect(mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 100, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450)).actions.isEmpty)
        #expect(mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 400, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450)).actions.isEmpty)
        #expect(!mapper.evaluate(DynamicsFrame(sourceID: "cam-1", timestampMs: 750, hand: hand2), bindings: bindings, screenBounds: screen, currentPhysicalMouse: CGPoint(x: 920, y: 450)).actions.isEmpty)
    }

    @Test func telemetryStatesEnforceZeroDecorativeMotionWhenEnabledAndIdle() {
        #expect(!CapabilityTelemetryState.unavailable.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.available.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.enabled.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.interrupted.allowsLiveMotion)
        #expect(CapabilityTelemetryState.tracking.allowsLiveMotion)
        #expect(CapabilityTelemetryState.recognizing.allowsLiveMotion)
        #expect(CapabilityTelemetryState.acting.allowsLiveMotion)
    }

    @Test func arbitraryOpenDataSignalsAndTargetsWorkWithZeroHardcodedFeatureOrActionEnums() {
        let mapper = DirectPlaneMapper()
        let customBindings = [
            CompiledBinding(id: "ring-2d", label: "Smart ring to ink", sourceFeature: "ring.position_2d", targetAction: "overlay.ink_stroke"),
            CompiledBinding(id: "pedal-vol", label: "Foot pedal to volume", sourceFeature: "foot.pedal_pressure", targetAction: "perception.audio_level", transfer: CompiledBindingTransfer(gain: 0.8, deadzone: 0.05)),
            CompiledBinding(id: "whistle-cmd", label: "Whistle trigger", sourceFeature: "sound.whistle_up", targetAction: "tool.next_slide"),
        ]
        let frame = DynamicsFrame(
            sourceID: "multi-sensor-1",
            timestampMs: 100,
            customSignals: [
                "ring.position_2d": .vec2(CGPoint(x: 0.5, y: 0.5)),
                "foot.pedal_pressure": .scalar(0.5),
                "sound.whistle_up": .discrete("whistle_up"),
                "novel.forehand_impulse": .impulse(origin: CGPoint(x: 0.5, y: 0.5), vector: CGVector(dx: 0.9, dy: 0.2), magnitude: 2.1),
            ]
        )
        let eval = mapper.evaluate(frame, bindings: customBindings, screenBounds: screen)
        let hasInk = eval.actions.contains { $0.actionID == "overlay.ink_stroke" && $0.bindingID == "ring-2d" && $0.phase == "move" }
        let hasAudio = eval.actions.contains { action in
            if action.actionID == "perception.audio_level", case .scalar(let v) = action.payload { return abs(v - 0.4) < 0.001 }
            return false
        }
        let hasSlide = eval.actions.contains { $0.actionID == "tool.next_slide" && $0.payload == .discrete("whistle_up") }
        #expect(hasInk)
        #expect(hasAudio)
        #expect(hasSlide)
        #expect(eval.unboundActiveFeatures == ["novel.forehand_impulse"])
    }

    @Test func compiledBindingStoreLoadsFromDataFileAndPersistsEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compiled-bindings-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let starterURL = dir.appendingPathComponent("starter.json")
        let starterDoc = CompiledBindingsDocument(bindings: samplePointerAndEngageBindings())
        try JSONEncoder().encode(starterDoc).write(to: starterURL)

        let userURL = dir.appendingPathComponent("user.json")
        let store = CompiledBindingStore(fileURL: userURL, starterURLs: [starterURL])
        #expect(store.current.bindings.count == 2)
        store.setEnabled(id: "b-move", enabled: false)

        let reloaded = CompiledBindingStore(fileURL: userURL, starterURLs: [starterURL])
        #expect(reloaded.current.bindings.first(where: { $0.id == "b-move" })?.enabled == false)
    }
}
