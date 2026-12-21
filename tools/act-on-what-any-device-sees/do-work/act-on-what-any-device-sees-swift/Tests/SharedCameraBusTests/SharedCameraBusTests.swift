import CoreVideo
import Foundation
import Testing
@testable import SharedCameraBus

final class MockCameraBackend: CameraCaptureBackend, @unchecked Sendable {
    var devices: [CameraDeviceDescriptor]
    private(set) var isRunning = false
    private(set) var activeDeviceUID: String?
    private(set) var currentFPS: Double = 30.0
    private(set) var activeSessionCount: Int = 0
    private(set) var startCalls: [String] = []
    private(set) var stopCalls: Int = 0
    private var onFrame: (@Sendable (CVPixelBuffer, Double) -> Void)?

    init(devices: [CameraDeviceDescriptor]) {
        self.devices = devices
    }

    func availableDevices() -> [CameraDeviceDescriptor] {
        devices
    }

    func start(
        device: CameraDeviceDescriptor,
        config: CameraBusConfig,
        onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void
    ) throws {
        startCalls.append(device.uniqueID)
        activeDeviceUID = device.uniqueID
        currentFPS = config.fpsActive
        isRunning = true
        activeSessionCount = 1
        self.onFrame = onFrame
    }

    func setTargetFPS(_ fps: Double) {
        currentFPS = fps
    }

    func stopAndRelease() {
        stopCalls += 1
        isRunning = false
        activeDeviceUID = nil
        activeSessionCount = 0
        onFrame = nil
    }

    func emitSyntheticFrame(timestampMs: Double) {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            48,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pb
        )
        if let buffer = pb {
            onFrame?(buffer, timestampMs)
        }
    }
}

@Suite("SharedCameraBus OBS-Safe Zero-Copy Fan-Out")
struct SharedCameraBusTests {
    @Test("Excludes OBS Virtual, Sony, Cam Link, Elgato, and Blackmagic cameras by DATA")
    func excludesStreamCameras() {
        let devices = [
            CameraDeviceDescriptor(uniqueID: "obs-1", localizedName: "OBS Virtual Camera", modelID: "OBS", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "sony-1", localizedName: "Sony A7 IV (Cam Link 4K)", modelID: "Elgato Cam Link", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "bmd-1", localizedName: "Blackmagic Web Presenter", modelID: "BMD", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "builtin-1", localizedName: "MacBook Pro Camera", modelID: "Apple Built-in", isBuiltIn: true),
        ]

        // Even if preferredDeviceUID accidentally points at Sony or OBS, selector refuses excluded devices.
        var cfg = CameraBusConfig.default
        cfg.preferredDeviceUID = "sony-1"

        let chosen = CameraDeviceSelector.select(from: devices, config: cfg)
        #expect(chosen?.uniqueID == "builtin-1")
        #expect(CameraDeviceSelector.eligibleDevices(from: devices, config: cfg).map(\.uniqueID) == ["builtin-1"])
    }

    @Test("Zero eligible cameras fails closed without opening OBS or Sony")
    func failsClosedWhenOnlyExcludedCamerasExist() {
        let devices = [
            CameraDeviceDescriptor(uniqueID: "obs-1", localizedName: "OBS Virtual Camera", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "sony-1", localizedName: "Sony ZV-E10", isExternal: true),
        ]
        let backend = MockCameraBackend(devices: devices)
        let bus = SharedCameraBus(config: .default, backend: backend)

        do {
            _ = try bus.subscribe(consumerId: "eye_gaze", modalities: ["eye"]) { _ in }
            Issue.record("Expected noEligibleCamera error")
        } catch let err as CameraBusError {
            #expect(err == .noEligibleCamera(excludedCount: 2))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(backend.startCalls.isEmpty)
        #expect(backend.activeSessionCount == 0)
    }

    @Test("One single session fans out zero-copy CVPixelBuffer to hands, eyes, face, blink, and lip consumers and releases on 0 subscribers")
    func singleSessionZeroCopyFanOutAndCleanRelease() throws {
        let devices = [
            CameraDeviceDescriptor(uniqueID: "sony-stream", localizedName: "Sony FX30", isExternal: true),
            CameraDeviceDescriptor(uniqueID: "builtin-cam", localizedName: "FaceTime HD Camera", isBuiltIn: true),
        ]
        let backend = MockCameraBackend(devices: devices)
        let bus = SharedCameraBus(config: .default, backend: backend)

        final class PointerCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var pointers: [String: UInt] = [:]
            func record(consumer: String, pointer: UInt) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                let isFirst = pointers[consumer] == nil
                pointers[consumer] = pointer
                return isFirst
            }
            func snapshot() -> [String: UInt] {
                lock.lock()
                defer { lock.unlock() }
                return pointers
            }
        }
        let capture = PointerCapture()
        let group = DispatchGroup()

        let consumers = [
            ("hands", Set(["hand"])),
            ("eye_gaze", Set(["eye"])),
            ("blink_fsm", Set(["eye", "face"])),
            ("lip_reader", Set(["lip"])),
        ]

        var tokens: [CameraSubscriptionToken] = []
        for (cid, mods) in consumers {
            group.enter()
            let tok = try bus.subscribe(consumerId: cid, modalities: mods) { packet in
                let ptr = UInt(bitPattern: Unmanaged.passUnretained(packet.pixelBuffer).toOpaque())
                if capture.record(consumer: cid, pointer: ptr) {
                    group.leave()
                }
            }
            tokens.append(tok)
        }

        // Exactly ONE session opened on the built-in camera (never Sony)
        #expect(backend.startCalls == ["builtin-cam"])
        let snapActive = bus.snapshot()
        #expect(snapActive.activeSessionCount == 1)
        #expect(snapActive.subscriberCount == 4)
        #expect(snapActive.activeModalities == Set(["hand", "eye", "face", "lip"]))

        // Emit ONE frame; all 4 consumers must receive the EXACT same CVPixelBuffer address (zero-copy!)
        backend.emitSyntheticFrame(timestampMs: 1000.0)
        let waitRes = group.wait(timeout: .now() + 2.0)
        #expect(waitRes == .success)

        let captured = capture.snapshot()
        let uniqueBuffers = Set(captured.values)
        let count = captured.count
        #expect(count == 4)
        #expect(uniqueBuffers.count == 1)

        // Idle FPS governor drops fpsActive -> fpsIdle after idleAfterMs
        bus.noteActivity(atMs: 1000.0)
        bus.evaluateIdleState(nowMs: 10_000.0)
        #expect(bus.snapshot().isIdleMode == true)
        #expect(bus.snapshot().currentFPS == CameraBusConfig.default.fpsIdle)

        // Unsubscribing first 3 keeps camera alive
        for tok in tokens.prefix(3) {
            bus.unsubscribe(tok)
        }
        #expect(bus.snapshot().isRunning == true)
        #expect(bus.snapshot().subscriberCount == 1)

        // Unsubscribing the last consumer releases camera immediately (LED off)
        bus.unsubscribe(tokens[3])
        let snapOff = bus.snapshot()
        #expect(snapOff.isRunning == false)
        #expect(snapOff.activeSessionCount == 0)
        #expect(snapOff.activeDeviceUID == nil)
        #expect(snapOff.subscriberCount == 0)
        #expect(backend.stopCalls == 1)
    }

    @Test("Loads trillion.camera-bus.v1 JSON document with custom exclude patterns")
    func decodesOpenDataDocument() throws {
        let json = """
        {
          "schema": "trillion.camera-bus.v1",
          "camera_bus": {
            "preferred_device_uid": null,
            "fallback_to_builtin": true,
            "exclude_device_patterns": ["OBS Virtual", "Sony", "Studio*Cam"],
            "resolution": { "width": 640, "height": 480 },
            "fps_active": 30,
            "fps_idle": 12,
            "idle_after_ms": 5000,
            "stop_camera_when_zero_subscribers": true
          }
        }
        """.data(using: .utf8)!

        let cfg = try CameraBusConfig.load(from: json)
        #expect(cfg.fpsIdle == 12.0)
        #expect(cfg.excludeDevicePatterns.contains("Studio*Cam"))

        let studio = CameraDeviceDescriptor(uniqueID: "s1", localizedName: "Studio Pro Cam")
        #expect(CameraDeviceSelector.isExcluded(studio, patterns: cfg.excludeDevicePatterns))
    }
}
