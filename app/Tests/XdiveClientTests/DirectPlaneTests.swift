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

    @Test(arguments: [false, true])
    func customInkFeatureAppendsDistinctPointsAndCancelsOnLoss(usingLease: Bool) throws {
        let mapper = DirectPlaneMapper()
        let cursor = CGPoint(x: screen.midX, y: screen.midY)
        let ink = CompiledBinding(id: "ink", label: "Ink", sourceFeature: "ring.tip", targetAction: "overlay.ink_stroke")
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let record: DirectPlaneRuntime.ActuatorHandler = { recorder.post($0) }

        func step(_ time: Double, x: Double) -> [DirectPlaneAction] {
            let frame = DynamicsFrame(sourceID: "ring", timestampMs: time,
                                      customSignals: ["ring.tip": .vec2(CGPoint(x: x, y: 0.5))])
            return mapper.evaluate(frame, bindings: [ink], screenBounds: screen, currentPhysicalMouse: cursor).actions
        }

        let starts = step(1_000, x: 0.5)
        let moves = step(1_020, x: 0.48)
        #expect(starts.count == 1 && moves.count == 1)
        let begin = try #require(starts.first)
        var append = try #require(moves.first)
        #expect(begin.phase == "begin" && begin.payload == .vec2(cursor))
        #expect(append.phase == "move" && append.payload != begin.payload)
        #expect(step(1_040, x: 0.48).isEmpty)
        append.phase = "append" // The runtime translates the mapper's move into an ink append.

        let grant = usingLease ? CompiledLease(leaseID: ink.id, round: 1, generation: 1, actor: "local",
            track: "ring", activityRef: "session", surface: "display", grantRevision: 1, resource: "local-ink",
            expiresMs: 1_500, sourceFeature: ink.sourceFeature, targetAction: ink.targetAction,
            phases: ["begin", "move", "end"], basis: ["aligned/1"]) : nil
        hot.lock.withLock {
            hot.actuators[ink.targetAction] = .init(onMain: false, handler: record, cleanup: record)
            if let grant { hot.applyLocked(snapshot(grant)) }
            #expect(hot.dispatchLocked(begin, generation: hot.stopGeneration, lease: grant) { true })
            #expect(hot.dispatchLocked(append, generation: hot.stopGeneration, lease: grant) { true })
            hot.revokeLocked()
            hot.revokeLocked()
        }
        #expect(recorder.actions.map(\.phase) == ["begin", "append", "cancel"])
    }

    @Test func explicitImpulseTransfersContactAndAbstainsWithoutIt() {
        let mapper = DirectPlaneMapper()
        let binding = CompiledBinding(id: "swing", label: "Swing", sourceFeature: "device.contact",
                                      targetAction: "custom.impulse", transfer: .init(gain: 2, deadzone: 0.5))
        let origin = CGPoint(x: 0.55, y: 0.65)
        func step(_ time: Double, evidence: [String: SignalValue]) -> [DirectPlaneAction] {
            let frame = DynamicsFrame(sourceID: "sensor", timestampMs: time, customSignals: evidence)
            return mapper.evaluate(frame, bindings: [binding], screenBounds: screen).actions
        }

        #expect(step(0, evidence: ["device.velocity": .vec2(CGPoint(x: -0.8, y: 0))]).isEmpty)
        #expect(step(16, evidence: [:]).isEmpty)
        for (time, vector) in [(32.0, CGVector(dx: 2.25, dy: 0)), (48.0, CGVector(dx: 0, dy: 2.25))] {
            let evidence = ["device.contact": SignalValue.impulse(origin: origin, vector: vector, magnitude: 2.25, leadMs: 3)]
            let actions = step(time, evidence: evidence)
            #expect(actions == [.init(actionID: "custom.impulse", phase: "trigger",
                                     payload: .impulse(origin: origin, vector: CGVector(dx: vector.dx * 2, dy: vector.dy * 2),
                                                       magnitude: 4.5, leadMs: 3), bindingID: "swing")])
        }
    }

    @Test func continuousControlsAcceptOpenFeaturesWithoutAI() {
        let scroll = CompiledBinding(id: "scroll", label: "Scroll", sourceFeature: "wheel.delta",
                                     targetAction: "os.scroll", transfer: .init(gain: 2, deadzone: 0.1))
        let display = CompiledBinding(id: "display", label: "Display", sourceFeature: "deck.pan_zoom",
                                       targetAction: "perception.display_route", transfer: .init(gain: 2))
        let audio = CompiledBinding(id: "audio", label: "Audio", sourceFeature: "deck.mixer",
                                     targetAction: "perception.audio_level", transfer: .init(gain: 0.5))
        let mapper = DirectPlaneMapper()
        for (index, delta) in [0.125, 0.25, 0.0].enumerated() {
            let frame = DynamicsFrame(sourceID: "deck", timestampMs: Double(index * 17), customSignals: [
                "wheel.delta": .scalar(delta),
                "deck.pan_zoom": .vec3(0.125, -0.25, 0.75),
                "deck.mixer": .stream(id: "headphones", values: [1, -0.5]),
            ])
            let actions = mapper.evaluate(frame, bindings: [scroll, display, audio], screenBounds: screen).actions
            #expect(actions.first { $0.bindingID == scroll.id }?.payload == (delta == 0 ? nil : .scalar(delta * 2)))
            #expect(actions.first { $0.bindingID == display.id }?.payload == .vec3(0.25, -0.5, 1.5))
            #expect(actions.first { $0.bindingID == audio.id }?.payload == .stream(id: "headphones", values: [0.5, -0.25]))
        }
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
        CompiledLease(leaseID: id, round: 1, generation: generation, actor: "person", track: "cam",
                      activityRef: "a", surface: "display", grantRevision: 1, resource: "primary-pointer",
                      expiresMs: expires, sourceFeature: "hand.pinch", targetAction: "os.pointer_click_drag",
                      phases: ["down", "drag", "up"], basis: ["cam/1"])
    }

    private func snapshot(_ grant: CompiledLease) -> CompiledLeasesSnapshot {
        CompiledLeasesSnapshot(round: grant.round, generation: grant.generation, leases: [grant])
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
        {"schema":"compiled_leases.v1","round":1,"generation":2,"leases":[
          {"lease_id":"test","round":1,"generation":2,"actor":"person","track":"cam","activity_ref":"a",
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

    private func omniPolicy(blocked: Bool = false) -> WindowPolicyStore {
        let rules = blocked ? [
            WindowPolicyRule(id: "private", label: "Private", match: .init(windowID: 42),
                             actorScope: "owner_ai", see: .allow, act: .block)
        ] : []
        return WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                 initial: WindowPolicyDocument(rules: rules))
    }

    private func omniUnit(skew: Double = 33, policy: WindowPolicyStore) throws -> OmniCapture.Unit? {
        let pixels = try whiteBuffer()
        let compositor = DuplexFrameCompositor(policy: policy, clock: { 1_100 })
        let camera = CameraFramePacket(sequence: 1, timestampMs: 1_000, deviceUID: "camera", pixelBuffer: pixels, arrivalMs: 1_005)
        let screen = DuplexFrameCompositor.ScreenFrame(pixels: pixels, acquisitionMs: 1_000 + skew,
            displayBounds: CGRect(x: 0, y: 0, width: 64, height: 64), visibilityMs: 1_000 + skew,
            visibleWindows: [], secureFields: [])
        let excluded = ScreenKeepOutInputs()
        guard compositor.submit(camera: camera, screen: screen, grantRevision: 1, actorScope: "owner_ai",
                                excluded: excluded, cameraClearedForRecipient: true),
              let image = compositor.takeLatest(grantRevision: 1, actorScope: "owner_ai", excluded: excluded) else { return nil }
        var dynamics = sample(0.5, at: 1_000, source: "camera")
        dynamics.face = .init(gazeScreenPoint: CGPoint(x: 14, y: 19), leftEAR: 0.22, rightEAR: 0.23)
        return .init(image: image, dynamics: dynamics, display: .init(id: 1, x: 0, y: 0, widthPt: 64, heightPt: 64, scale: 1),
                     policy: policy.current)
    }

    private static func omniBody(_ request: URLRequest) throws -> [String: Any] {
        let body = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private static func omniResponse(_ request: URLRequest, json: [String: Any]) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200,
                                                   httpVersion: "HTTP/1.1", headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: json), response)
    }

    @Test @MainActor func omniPostsOneCompositeAndNeutralFactsInObserveModeByDefault() async throws {
        let policy = omniPolicy()
        #expect(try omniUnit(skew: 33.001, policy: policy) == nil)
        var composed = try #require(try omniUnit(policy: policy))
        composed.ax = .init(role: "AXButton", x: 10, y: 11, width: 25, height: 12)
        let unit = composed
        let hot = DirectPlaneRuntime.HotBox(clock: { 1_100 })
        hot.inputMonitoringAvailable = true
        let runtime = DirectPlaneRuntime(hot: hot)
        runtime.applyRemoteLeases(.init(round: 7, generation: 1, leases: []))
        let client = OmniUnitClient { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:8765/v1/omni/unit")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let body = try Self.omniBody(request)
            #expect(Set(body.keys) == ["session_round", "input_id", "capture_start_ns", "capture_end_ns",
                                      "skew_ms", "mic_absent", "composite_jpeg_b64", "neutral_facts", "mode"])
            #expect(body["session_round"] as? Int == 7)
            #expect(UUID(uuidString: try #require(body["input_id"] as? String)) != nil)
            #expect(body["capture_end_ns"] as? UInt64 == 1_033_000_000)
            #expect(body["capture_start_ns"] as? UInt64 == 33_000_000)
            #expect(body["skew_ms"] as? Double == 33)
            #expect(body["mic_absent"] as? Bool == true)
            #expect(body["mode"] as? String == "observe_only")
            let encoded = try #require(body["composite_jpeg_b64"] as? String)
            let jpeg = try #require(Data(base64Encoded: encoded))
            #expect(jpeg == unit.image.jpeg)
            let image = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
            #expect(CGImageSourceGetType(image) as String? == "public.jpeg")
            #expect(CGImageSourceGetCount(image) == 1)
            let facts = try #require(body["neutral_facts"] as? [String: Any])
            #expect(Set(facts.keys) == ["gaze", "hand", "ear", "target_window_id", "ax"])
            let ax = try #require(facts["ax"] as? [String: Any])
            #expect(ax["role"] as? String == "AXButton")
            #expect(ax["width"] as? Double == 25)
            #expect(facts["gaze"] as? [String: Double] == ["x": 14, "y": 19])
            #expect(facts["ear"] as? [String: Double] == ["left": 0.22, "right": 0.23])
            #expect((facts["hand"] as? [String: [String: Double]])?["index_tip"] == ["x": 0.5, "y": 0.5])
            return try Self.omniResponse(request, json: ["ok": true, "receipt": [
                "outcome": "observed", "lease": ["status": "observed"],
            ]])
        }
        let receipt = try await runtime.submitOmniUnit(unit, ownerToken: "fixture", activity: "session",
                                                       target: .init(windowID: 42), policy: policy, client: client) { true }
        #expect(receipt?.outcome == "observed")
        #expect(hot.lock.withLock { hot.leases.isEmpty })
    }

    @Test(arguments: [(true, false, true), (false, true, true), (false, false, false), (false, false, true)])
    @MainActor func omniLeaseModeRequiresDriveControlAndWindowPermission(keepMouse: Bool, blocked: Bool, enabled: Bool) async throws {
        let policy = omniPolicy(blocked: blocked)
        let unit = try #require(try omniUnit(policy: policy))
        let hot = DirectPlaneRuntime.HotBox(clock: { 1_100 })
        hot.inputMonitoringAvailable = true
        hot.keepMouseEnforced = keepMouse
        hot.enabled = enabled
        let runtime = DirectPlaneRuntime(hot: hot)
        runtime.applyRemoteLeases(.init(round: 7, generation: 1, leases: []))
        let shouldPropose = enabled && !keepMouse && !blocked
        let client = OmniUnitClient { request in
            let body = try Self.omniBody(request)
            let facts = try #require(body["neutral_facts"] as? [String: Any])
            #expect(body["mode"] as? String == (shouldPropose ? "propose_leases" : "observe_only"))
            #expect((facts["binding_scope"] != nil) == shouldPropose)
            let status = shouldPropose ? "no_proposal" : "observed"
            return try Self.omniResponse(request, json: ["ok": true, "receipt": [
                "outcome": status, "lease": ["status": status],
            ]])
        }
        let receipt = try await runtime.submitOmniUnit(unit, ownerToken: "fixture", activity: "session",
                                                       target: .init(windowID: 42), policy: policy, client: client) { true }
        #expect(receipt?.outcome == (shouldPropose ? "no_proposal" : "observed"))
    }

    @Test(arguments: [false, true])
    @MainActor func omniAppliesTheReturnedLeaseSnapshotOnlyWhileTheSessionIsCurrent(disconnect: Bool) async throws {
        let policy = omniPolicy()
        let unit = try #require(try omniUnit(policy: policy))
        let hot = DirectPlaneRuntime.HotBox(clock: { 1_100 })
        hot.inputMonitoringAvailable = true
        hot.keepMouseEnforced = false
        let runtime = DirectPlaneRuntime(hot: hot)
        runtime.applyRemoteLeases(.init(round: 7, generation: 1, leases: []))
        let client = OmniUnitClient { request in
            if request.httpMethod == "POST" {
                let body = try Self.omniBody(request)
                let facts = try #require(body["neutral_facts"] as? [String: Any])
                let scope = try #require(facts["binding_scope"] as? [String: Any])
                #expect(scope["actor"] as? String == "local")
                #expect(scope["track"] as? String == "camera")
                #expect(scope["activity_ref"] as? String == "session")
                #expect(scope["surface"] as? String == "display@1")
                #expect(scope["source_feature"] as? String == "hand.index_tip")
                #expect(scope["grant_revision"] as? UInt64 == 1)
                return try Self.omniResponse(request, json: ["ok": true, "receipt": [
                    "outcome": "installed", "lease": ["status": "installed", "lease_id": "omni-7-1", "generation": 2],
                ]])
            }
            #expect(request.url?.path == "/v1/leases")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            if disconnect { runtime.revokeAllLeases(resetRound: true) }
            let response: [String: Any] = ["ok": true, "schema": "compiled_leases.v1", "round": 7, "generation": 2,
                "leases": [[
                    "lease_id": "omni-7-1", "round": 7, "generation": 2, "actor": "local", "track": "camera",
                    "activity_ref": "session", "surface": "display@1", "grant_revision": 1, "resource": "primary-pointer",
                    "expires_ms": 1_700, "source_feature": "hand.index_tip", "target_action": "os.pointer_move",
                    "phases": ["move"], "basis": ["aligned/1"], "transfer": [:],
                ]]]
            return try Self.omniResponse(request, json: response)
        }
        let receipt = try await runtime.submitOmniUnit(unit, ownerToken: "fixture", activity: "session",
                                                       target: .init(windowID: 42), policy: policy, client: client) { true }
        #expect(receipt?.outcome == "installed")
        #expect(hot.lock.withLock { (hot.leases["omni-7-1"] != nil) == !disconnect })
        #expect(hot.lock.withLock { hot.leaseGeneration } == (disconnect ? 0 : 2))
    }

    @Test func duplexDropsExpiredCameraAndMissingScreenEvidence() throws {
        let pixels = try whiteBuffer()
        let clock = Clock()
        let policy = WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                       initial: WindowPolicyDocument(rules: []))
        let compositor = DuplexFrameCompositor(policy: policy, clock: { clock.now })
        let packet = CameraFramePacket(sequence: 1, timestampMs: 995, deviceUID: "camera", pixelBuffer: pixels, arrivalMs: 998)
        let excluded = ScreenKeepOutInputs()
        func submit(secureFields: [CGRect]?) -> Bool {
            let screen = DuplexFrameCompositor.ScreenFrame(pixels: pixels, acquisitionMs: 996,
                displayBounds: CGRect(x: 0, y: 0, width: 64, height: 64), visibilityMs: 997,
                visibleWindows: [], secureFields: secureFields)
            return compositor.submit(camera: packet, screen: screen, grantRevision: 1, actorScope: "owner_ai",
                                     excluded: excluded, cameraClearedForRecipient: true)
        }

        #expect(!submit(secureFields: nil))
        #expect(compositor.takeLatest(grantRevision: 1, actorScope: "owner_ai", excluded: excluded) == nil)
        #expect(submit(secureFields: []))
        clock.now = 3_000
        #expect(compositor.takeLatest(grantRevision: 1, actorScope: "owner_ai", excluded: excluded) == nil)
        #expect(!submit(secureFields: []))
    }

    @Test @MainActor func blankCameraPublishesEvidenceWithoutAControlSignal() async throws {
        let tracker = VisionMultimodalTracker()
        let (frames, dynamics) = AsyncStream.makeStream(of: DynamicsFrame.self, bufferingPolicy: .bufferingNewest(1))
        let (packets, camera) = AsyncStream.makeStream(of: CameraFramePacket.self, bufferingPolicy: .bufferingNewest(1))
        tracker.onDynamicsFrame = { dynamics.yield($0) }
        tracker.onCameraKeyframe = { camera.yield($0) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(30))  // the first look takes long on a busy Mac
            dynamics.finish()
            camera.finish()
        }
        defer { timeout.cancel() }

        let pixels = try whiteBuffer()
        tracker.ingestExternalFrame(pixels, timestampMs: 1_000, sourceID: "test-camera")
        var receivedPackets = packets.makeAsyncIterator()
        let packet = try #require(await receivedPackets.next())
        #expect(packet.deviceUID == "test-camera" && packet.acquisitionMs == 1_000)
        var receivedFrames = frames.makeAsyncIterator()
        let frame = try #require(await receivedFrames.next())
        #expect(frame.sourceID == packet.deviceUID && frame.timestampMs == packet.acquisitionMs)
        #expect(frame.allSignals().isEmpty)
        let result = DirectPlaneMapper().evaluate(frame, bindings: [], screenBounds: screen)
        #expect(result.actions.isEmpty && result.unboundActiveFeatures.isEmpty)
    }

    @Test func malformedControlResultNeverReachesItsActuator() {
        let clock = Clock()
        let recorder = Recorder()
        let hot = box(clock: clock, recorder: recorder)
        let grant = lease()
        hot.lock.withLock {
            hot.applyLocked(snapshot(grant))
            var malformed = down(grant)
            malformed.payload = .vec2(CGPoint(x: Double.nan, y: 100))
            #expect(!hot.dispatchLocked(malformed, generation: hot.stopGeneration, lease: grant) { true })
            #expect(recorder.actions.isEmpty)
            #expect(hot.dispatchLocked(down(grant), generation: hot.stopGeneration, lease: grant) { true })
            #expect(recorder.actions == [down(grant)])
        }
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
