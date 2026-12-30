import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SharedCameraBus
import Testing
@testable import XdiveClient
import XdiveCore

@Suite struct DirectPlaneTests {
    private let screen = CGRect(x: -1440, y: -100, width: 1440, height: 900)
    private let pointer = CompiledBinding(id: "pointer", label: "Point", sourceFeature: "hand.index_tip", targetAction: "os.pointer_move")
    private let drag = CompiledBinding(id: "drag", label: "Drag", sourceFeature: "hand.pinch", targetAction: "os.pointer_click_drag")

    private func sample(_ x: Double, at ms: Double, source: String = "cam",
                        engaged: Bool = true, pinch: Bool = false) -> DynamicsFrame {
        let hand = HandDynamics(indexTip: CGPoint(x: x, y: 0.5), thumbTip: CGPoint(x: x, y: 0.5),
                                wrist: CGPoint(x: x, y: 0.3), pinchDistance: 0.1, isPinching: pinch)
        return DynamicsFrame(sourceID: source, timestampMs: ms, hand: hand, normalizedHandSpan: 0.2, engaged: engaged)
    }

    private func movement(_ actions: [DirectPlaneAction]) -> CGPoint? {
        guard let action = actions.last(where: { $0.phase == "move" }), case .vec2(let p) = action.payload else { return nil }
        return p
    }

    @Test func normalizedSpatialSignalMapsMirroredWithCornerMargin() {
        let transfer = CompiledBindingTransfer(gain: 1, deadzone: 0, marginInset: 0.14, mirrorX: true)
        let center = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.5, y: 0.5), screenBounds: screen, transfer: transfer)
        #expect(center == CGPoint(x: screen.midX, y: screen.midY))
        let corner = DirectPlaneMapper.mapNormalizedToScreen(CGPoint(x: 0.1, y: 0.9), screenBounds: screen, transfer: transfer)
        #expect(corner == CGPoint(x: screen.maxX, y: screen.minY))
    }

    @Test func cameraClockRejectsDiscontinuitiesBeforeThrottleAndRebases() {
        var clock = CameraHostTimeline()
        func accept(_ acquisition: Double, _ arrival: Double) -> Bool {
            clock.accept(acquisitionMs: acquisition, arrivalMs: arrival, fps: 30)
        }
        #expect(accept(1_000, 1_003))
        #expect(!accept(1_020, 1_023))
        #expect(!accept(1_019, 1_024))
        #expect(!accept(-1, 1_026))
        #expect(!accept(10_000, 1_027))
        #expect(accept(1_034, 1_038))
        #expect(!accept(6_100, 6_104))
        #expect(accept(6_134, 6_138))
        clock.rebase(afterMs: 6_150)
        #expect(!accept(6_140, 6_155))
        #expect(accept(6_160, 6_164))
    }

    @Test func supportedForearmTraverseAnchorsToCursorAndBoundsSteps() {
        for cm in [2.0, 3.5, 5.0] {
            let mapper = DirectPlaneMapper()
            let anchor = CGPoint(x: screen.minX + 1, y: screen.midY)
            let count = Int(cm * 3.2)
            let excursion = 0.2 * cm / 17.0
            var point = anchor
            for index in 0...count {
                let x = 0.5 - excursion * Double(index) / Double(count)
                let result = mapper.evaluate(sample(x, at: Double(index * 16)), bindings: [pointer],
                                             screenBounds: screen, currentPhysicalMouse: anchor)
                if index == 0 { #expect(result.actions.isEmpty) }
                if let next = movement(result.actions) {
                    #expect(next.x >= point.x && next.x - point.x <= 140.001)
                    #expect(next.y == anchor.y && screen.contains(next))
                    point = next
                }
            }
            #expect(point.x - anchor.x > screen.width * (cm == 5 ? 0.95 : 0.12))
        }
    }

    @Test func stillnessLocksAtTwoSigmaAndDiscardsResidueUntilFourSigma() {
        let mapper = DirectPlaneMapper()
        let anchor = CGPoint(x: screen.midX, y: screen.midY)
        func step(_ x: Double, _ ms: Double) -> [DirectPlaneAction] {
            mapper.evaluate(sample(x, at: ms), bindings: [pointer], screenBounds: screen, currentPhysicalMouse: anchor).actions
        }
        #expect(step(0.5, 0).isEmpty)
        for index in 1...8 {
            #expect(step(0.5 + (index.isMultiple(of: 2) ? 0.0008 : -0.0008), Double(index * 20)).isEmpty)
        }
        #expect(step(0.502, 180).isEmpty)
        #expect(step(0.5024, 200).isEmpty)
        #expect(step(0.505, 220).isEmpty)
        #expect(movement(step(0.511, 240)) != nil)
    }

    @Test func spikeClutchAndTrackChangeNeverIntegrateTheGap() {
        let mapper = DirectPlaneMapper()
        let anchor = CGPoint(x: screen.midX, y: screen.midY)
        func step(_ frame: DynamicsFrame) -> [DirectPlaneAction] {
            mapper.evaluate(frame, bindings: [pointer], screenBounds: screen, currentPhysicalMouse: anchor).actions
        }
        #expect(step(sample(0.5, at: 0)).isEmpty)
        #expect(step(sample(0.95, at: 20)).isEmpty)
        let recovered = movement(step(sample(0.49, at: 40)))
        #expect(recovered.map { $0.x > anchor.x && $0.x - anchor.x < 25 } == true)
        #expect(step(sample(0.49, at: 60, engaged: false)).isEmpty)
        #expect(step(sample(0.75, at: 80)).isEmpty)
        #expect(step(sample(0.25, at: 100, source: "other")).isEmpty)
        #expect(step(sample(0.85, at: 400, source: "other")).isEmpty)
    }

    @Test func commitRollsBackAndDragUsesEngagementDisplacement() throws {
        let mapper = DirectPlaneMapper()
        let cursor = CGPoint(x: screen.midX, y: screen.midY)
        func step(_ x: Double, _ ms: Double, pinch: Bool = false) -> [DirectPlaneAction] {
            mapper.evaluate(sample(x, at: ms, pinch: pinch), bindings: [pointer, drag],
                            screenBounds: screen, currentPhysicalMouse: cursor).actions
        }
        for t in stride(from: 0.0, through: 100.0, by: 20) { _ = step(0.5, t) }
        _ = step(0.492, 120)
        let movedAim = try #require(movement(step(0.47, 140)))
        #expect(movedAim.x > cursor.x)
        #expect(step(0.466, 160, pinch: true).contains { $0.phase == "down" && $0.payload == .vec2(cursor) })
        #expect(!step(0.466, 180, pinch: true).contains { $0.phase == "drag" })
        let dragged = try #require(step(0.44, 200, pinch: true).first { $0.phase == "drag" })
        #expect(step(0.44, 220).contains { $0.phase == "up" && $0.payload == dragged.payload })
        #expect(mapper.releaseHeldActionsIfNeeded().isEmpty)
    }

    @Test func heldHighCannotArmAndInkBeginsAtVisibleCursor() {
        let mapper = DirectPlaneMapper()
        let cursor = CGPoint(x: screen.midX, y: screen.midY)
        for index in 0...10 {
            let result = mapper.evaluate(sample(0.5, at: Double(index * 20), pinch: true), bindings: [pointer, drag],
                                         screenBounds: screen, currentPhysicalMouse: cursor)
            #expect(!result.actions.contains { $0.phase == "down" })
        }
        let ink = CompiledBinding(id: "ink", label: "Ink", sourceFeature: "hand.index_tip", targetAction: "overlay.ink_stroke")
        let start = mapper.evaluate(sample(0.6, at: 220), bindings: [ink], screenBounds: screen, currentPhysicalMouse: cursor)
        #expect(start.actions == [.init(actionID: "overlay.ink_stroke", phase: "begin", payload: .vec2(cursor), bindingID: "ink")])
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [DirectPlaneAction] = []
        var actions: [DirectPlaneAction] { lock.withLock { recorded } }
        func post(_ action: DirectPlaneAction) -> Bool {
            lock.withLock { recorded.append(action) }
            return true
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = 1_000.0
        var now: Double {
            get { lock.withLock { time } }
            set { lock.withLock { time = newValue } }
        }
    }

    private func lease(id: String = "lease-a", generation: UInt64 = 1, expires: Double = 1_200) -> CompiledLease {
        CompiledLease(leaseID: id, epoch: 1, generation: generation, actor: "person", track: "cam",
                      activityRef: "a", surface: "display", grantRevision: 1, resource: "primary-pointer",
                      expiresMs: expires, sourceFeature: "hand.pinch", targetAction: "os.pointer_click_drag",
                      phases: ["down", "drag", "up"], basis: ["cam/1"])
    }

    private func snapshot(_ grant: CompiledLease) -> CompiledLeasesSnapshot {
        CompiledLeasesSnapshot(epoch: grant.epoch, generation: grant.generation, leases: [grant])
    }

    private func box(clock: Clock, recorder: Recorder) -> DirectPlaneRuntime.HotBox {
        let hot = DirectPlaneRuntime.HotBox(clock: { clock.now })
        let record: DirectPlaneRuntime.ActuatorHandler = { recorder.post($0) }
        hot.bindings = []
        hot.inputMonitoringAvailable = true
        hot.keepMouseEnforced = false
        hot.actuators["os.pointer_click_drag"] = .init(onMain: false, handler: record, cleanup: record)
        return hot
    }

    private func down(_ grant: CompiledLease) -> DirectPlaneAction {
        .init(actionID: grant.targetAction, phase: "down", payload: .vec2(CGPoint(x: 100, y: 100)), bindingID: grant.leaseID)
    }

    @Test func physicalMouseOnePointTakesOverUntilFreshGrant() {
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let original = lease()
        hot.lock.withLock { hot.applyLocked(snapshot(original)) }
        hot.noteHardwareInput(tag: Xdive.eventTag, sourcePID: 0, delta: CGPoint(x: 20, y: 0), button: true)
        hot.noteHardwareInput(tag: 0, sourcePID: 10, delta: CGPoint(x: 20, y: 0), button: true)
        hot.noteHardwareInput(tag: 0, sourcePID: 0, delta: CGPoint(x: 0.9, y: 0), button: false)
        #expect(hot.lock.withLock { hot.leases[original.leaseID] != nil })
        hot.noteHardwareInput(tag: 0, sourcePID: 0, delta: CGPoint(x: 1, y: 0), button: false)
        #expect(hot.lock.withLock { hot.physicalTakeover && hot.leases.isEmpty })
        clock.now = 1_800
        let renewal = lease(generation: 2, expires: 2_200)
        hot.lock.withLock { hot.applyLocked(snapshot(renewal)) }
        #expect(hot.lock.withLock { hot.leases.isEmpty })
        let fresh = lease(id: "lease-b", generation: 3, expires: 2_200)
        hot.lock.withLock { hot.applyLocked(snapshot(fresh)) }
        #expect(hot.lock.withLock { hot.leases[fresh.leaseID] == fresh })
        hot.noteHardwareInput(tag: 0, sourcePID: 0, delta: .zero, button: true)
        #expect(hot.lock.withLock { hot.leases.isEmpty })
        #expect(recorder.actions.isEmpty)
    }

    @Test func queuedDispatchCannotPostAfterRevokeOrIfDeadlinePassesDuringPolicyCheck() {
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let stale = lease()
        let generation = hot.lock.withLock {
            hot.applyLocked(snapshot(stale))
            return hot.stopGeneration
        }
        let ready = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let complete = DispatchSemaphore(value: 0)
        let pending = down(stale)
        DispatchQueue.global().async {
            ready.signal()
            resume.wait()
            hot.lock.withLock { _ = hot.dispatchLocked(pending, generation: generation, lease: stale) { true } }
            complete.signal()
        }
        #expect(ready.wait(timeout: .now() + 2) == .success)
        hot.lock.withLock { hot.revokeLocked() }
        resume.signal()
        #expect(complete.wait(timeout: .now() + 2) == .success)

        let expiring = lease(id: "lease-b", generation: 2)
        hot.lock.withLock {
            hot.applyLocked(snapshot(expiring))
            _ = hot.dispatchLocked(down(expiring), generation: hot.stopGeneration, lease: expiring) {
                clock.now = expiring.expiresMs
                return true
            }
        }
        #expect(recorder.actions.isEmpty)
    }

    @Test func stopAndWatchdogReleaseOnlySuccessfulDownOnce() {
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let grant = lease()
        hot.lock.withLock {
            hot.applyLocked(snapshot(grant))
            let action = down(grant)
            #expect(!hot.dispatchLocked(action, generation: hot.stopGeneration, lease: grant) { false })
            hot.keepMouseEnforced = true
            #expect(!hot.dispatchLocked(action, generation: hot.stopGeneration, lease: grant) { true })
            hot.keepMouseEnforced = false
            #expect(hot.dispatchLocked(action, generation: hot.stopGeneration, lease: grant) { true })
            #expect(!hot.dispatchLocked(action, generation: hot.stopGeneration, lease: grant) { true })
            hot.lastFrameMs = 1_000
            hot.watchdogLocked(now: 1_068)
            hot.watchdogLocked(now: 1_500)
            hot.revokeLocked()
        }
        #expect(recorder.actions.map(\.phase) == ["down", "up"])
        #expect(recorder.actions.first?.payload == recorder.actions.last?.payload)
    }

    @Test func watchdogTimerRevokesWithoutAnyMoreCameraFrames() {
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let grant = lease()
        let released = DispatchSemaphore(value: 0)
        hot.lock.withLock {
            let post: DirectPlaneRuntime.ActuatorHandler = { recorder.post($0) }
            hot.actuators[grant.targetAction] = .init(onMain: false, handler: post, cleanup: {
                let result = recorder.post($0)
                released.signal()
                return result
            })
            hot.applyLocked(snapshot(grant))
            hot.lastFrameMs = clock.now
            #expect(hot.dispatchLocked(down(grant), generation: hot.stopGeneration, lease: grant) { true })
        }
        clock.now = 1_068
        let timer = hot.makeWatchdog()
        timer.resume()
        defer { timer.cancel() }
        #expect(released.wait(timeout: .now() + 2) == .success)
        #expect(hot.lock.withLock { hot.leases.isEmpty && hot.heldDowns.isEmpty })
        #expect(recorder.actions.map(\.phase) == ["down", "up"])
    }

    @Test func leaseWireShapeAndOlderTransferDefaults() throws {
        let data = Data("""
        {"schema":"compiled_leases.v1","epoch":1,"generation":2,"leases":[
          {"lease_id":"test","epoch":1,"generation":2,"actor":"person","track":"cam","activity_ref":"a",
           "surface":"display","grant_revision":7,"resource":"pointer","expires_ms":1750,
           "source_feature":"hand.index_tip","target_action":"os.pointer_move","phases":["move"],"basis":["cam/42"],
           "transfer":{"gain":1.4},"window_bundle_filter":"org.example"}
        ]}
        """.utf8)
        let decoded = try JSONDecoder().decode(CompiledLeasesSnapshot.self, from: data)
        let grant = try #require(decoded.leases.first)
        #expect(grant.leaseID == "test" && grant.windowBundleFilter == "org.example")
        #expect(grant.transfer == CompiledBindingTransfer(gain: 1.4))
    }

    private func whiteBuffer() throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &result) == kCVReturnSuccess)
        let buffer = try #require(result)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = try #require(CVPixelBufferGetBaseAddress(buffer))
        memset(bytes, 255, CVPixelBufferGetBytesPerRow(buffer) * 64)
        return buffer
    }

    @Test func duplexContainsOneJPEGAndMasksPolicyAndExcludedWindows() throws {
        let camera = try whiteBuffer()
        let screen = try whiteBuffer()
        let policy = WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                       initial: WindowPolicyDocument(rules: [.init(
                                        id: "private", label: "Private", match: WindowPolicyMatch(bundleID: "private"), see: .hide)]))
        let compositor = DuplexFrameCompositor(policy: policy, clock: { 1_040 })
        let packet = CameraFramePacket(sequence: 7, timestampMs: 1_000, deviceUID: "camera", pixelBuffer: camera, arrivalMs: 1_002)
        let excluded = ScreenKeepOutInputs(windowIDs: [4])
        let bounds = CGRect(x: -64, y: 0, width: 64, height: 64)
        let windows = [
            DuplexFrameCompositor.Window(target: .init(bundleID: "private", windowID: 3),
                                         bounds: CGRect(x: -64, y: 0, width: 24, height: 64)),
            DuplexFrameCompositor.Window(target: .init(bundleID: "ignored", windowID: 4),
                                         bounds: CGRect(x: -24, y: 0, width: 24, height: 64)),
        ]
        func frame(_ time: Double) -> DuplexFrameCompositor.ScreenFrame {
            .init(pixels: screen, acquisitionMs: time, displayBounds: bounds, visibilityMs: time,
                  visibleWindows: windows, secureFields: [])
        }
        #expect(!compositor.submit(camera: packet, screen: frame(1_034), grantRevision: 1, actorScope: "owner_ai",
                                   excluded: excluded, cameraClearedForRecipient: true))
        #expect(compositor.submit(camera: packet, screen: frame(1_033), grantRevision: 1, actorScope: "owner_ai",
                                  excluded: excluded, cameraClearedForRecipient: true))
        let composed = try #require(compositor.takeLatest(grantRevision: 1, actorScope: "owner_ai", excluded: excluded))
        #expect(compositor.takeLatest(grantRevision: 1, actorScope: "owner_ai", excluded: excluded) == nil)
        #expect(composed.jpeg.count < DuplexFrameCompositor.maximumBytes)
        let source = try #require(CGImageSourceCreateWithData(composed.jpeg as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
        #expect(CGImageSourceGetCount(source) == 1)
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 128 && image.height == 90)
        let gray = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try #require(gray.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixels[50 * image.width + 20] > 240)
        #expect(pixels[50 * image.width + 72] < 15)
        #expect(pixels[50 * image.width + 96] > 240)
        #expect(pixels[50 * image.width + 120] < 15)
    }

    @Test func arbitraryOpenDataSignalsAndTargets() {
        let bindings = [
            CompiledBinding(id: "ring", label: "Ring", sourceFeature: "ring.position", targetAction: "overlay.ink_stroke"),
            CompiledBinding(id: "pedal", label: "Pedal", sourceFeature: "pedal.pressure", targetAction: "perception.audio_level", transfer: .init(gain: 0.8)),
            CompiledBinding(id: "whistle", label: "Whistle", sourceFeature: "sound.whistle_up", targetAction: "tool.next_slide"),
        ]
        let frame = DynamicsFrame(sourceID: "sensors", timestampMs: 100, customSignals: [
            "ring.position": .vec2(CGPoint(x: 0.5, y: 0.5)), "pedal.pressure": .scalar(0.5),
            "sound.whistle_up": .discrete("whistle_up"), "novel.impulse": .impulse(origin: .zero, vector: .zero, magnitude: 2),
        ])
        let evaluated = DirectPlaneMapper().evaluate(frame, bindings: bindings, screenBounds: screen,
                                                     currentPhysicalMouse: CGPoint(x: screen.midX, y: screen.midY))
        #expect(evaluated.actions.contains { $0.bindingID == "ring" && $0.phase == "begin" })
        #expect(evaluated.actions.contains { $0.bindingID == "pedal" && $0.payload == .scalar(0.4) })
        #expect(evaluated.actions.contains { $0.bindingID == "whistle" && $0.payload == .discrete("whistle_up") })
        #expect(evaluated.unboundActiveFeatures == ["novel.impulse"])
    }

    @Test func telemetryStatesRequireRealActivity() {
        #expect(!CapabilityTelemetryState.unavailable.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.available.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.enabled.allowsLiveMotion)
        #expect(!CapabilityTelemetryState.interrupted.allowsLiveMotion)
        #expect(CapabilityTelemetryState.tracking.allowsLiveMotion)
        #expect(CapabilityTelemetryState.recognizing.allowsLiveMotion)
        #expect(CapabilityTelemetryState.acting.allowsLiveMotion)
    }

    @Test func compiledBindingStoreLoadsFromExplicitDataFileAndPersistsEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compiled-bindings-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let starterURL = dir.appendingPathComponent("starter.json")
        try JSONEncoder().encode(CompiledBindingsDocument(bindings: [pointer, drag])).write(to: starterURL)
        let userURL = dir.appendingPathComponent("user.json")
        let store = CompiledBindingStore(fileURL: userURL, starterURLs: [starterURL])
        #expect(store.current.bindings.count == 2)
        store.setEnabled(id: "pointer", enabled: false)

        let reloaded = CompiledBindingStore(fileURL: userURL, starterURLs: [starterURL])
        #expect(reloaded.current.bindings.first(where: { $0.id == "pointer" })?.enabled == false)
        #expect(CompiledBindingStore(fileURL: dir.appendingPathComponent("missing.json")).current.bindings.isEmpty)
    }
}
