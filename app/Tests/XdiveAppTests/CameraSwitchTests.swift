import AVFoundation
import CoreVideo
import Foundation
import SharedCameraBus
import Testing
import XdiveClient
@testable import XdiveApp

/// A Mac with two cameras. It only writes down which one was opened.
private final class TwoCameras: CameraCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [String] = [], isOn = false
    var starts: [String] { lock.withLock { opened } }
    var isRunning: Bool { lock.withLock { isOn } }
    var activeDeviceUID: String? { lock.withLock { isOn ? opened.last : nil } }
    var currentFPS: Double { 30 }
    var activeSessionCount: Int { isRunning ? 1 : 0 }

    func availableDevices() -> [CameraDeviceDescriptor] {
        [CameraDeviceDescriptor(uniqueID: "built-in", localizedName: "FaceTime HD Camera", isBuiltIn: true),
         CameraDeviceDescriptor(uniqueID: "desk", localizedName: "Desk camera", isExternal: true)]
    }

    func start(device: CameraDeviceDescriptor, config: CameraBusConfig, onFrame: @escaping @Sendable (CVPixelBuffer, Double) -> Void) throws {
        lock.withLock { opened.append(device.uniqueID); isOn = true }
    }

    func setTargetFPS(_ fps: Double) {}
    func stopAndRelease() { lock.withLock { isOn = false } }
}

/// Settings > "Your name, voice and face", "Eyes and hands". No real camera opens here.
@MainActor
@Suite struct CameraSwitchTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("camera-\(UUID().uuidString)")
    private let camera = TwoCameras()

    /// xdive as it is after a start: what was saved, and a camera nobody has opened yet.
    private func started(_ permission: AVAuthorizationStatus = .authorized) -> (store: MultimodalGazeGesturesStore, bus: SharedCameraBus) {
        let bus = SharedCameraBus(backend: camera), eyes = GazeCursorState()
        let store = MultimodalGazeGesturesStore(
            gazeState: eyes, visionTracker: VisionMultimodalTracker(cameraBus: bus, gazeState: eyes, permission: { permission }),
            gesturesFileURL: folder.appendingPathComponent("gestures.json"), gazeCursorFileURL: folder.appendingPathComponent("gaze.json"),
            cameraBusFileURL: folder.appendingPathComponent("camera.json")
        )
        return (store, bus)
    }

    private func until(_ isTrue: () -> Bool) async throws {
        for _ in 0..<200 where !isTrue() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(isTrue())
    }

    @Test func theSecondSwitchCountsWhileTheCameraIsOn() async throws {
        let (store, bus) = started()
        store.setGazeEnabled(true)
        try await until { bus.snapshot().activeModalities == ["eye_gaze", "blink", "head_pose"] }
        store.setHandGesturesEnabled(true)
        try await until { bus.snapshot().activeModalities == ["eye_gaze", "blink", "head_pose", "hand_gesture"] }
        store.setGazeEnabled(false)
        try await until { bus.snapshot().activeModalities == ["hand_gesture"] }
        #expect(camera.starts.count == 1, "the camera went off in between")
        store.setHandGesturesEnabled(false)
        try await until { !camera.isRunning }
    }

    @Test func thePickedCameraIsTheOneThatWatches() async throws {
        let (store, _) = started()
        store.setHandGesturesEnabled(true)
        try await until { camera.activeDeviceUID == "built-in" }
        store.selectCamera(uid: "desk")
        try await until { camera.activeDeviceUID == "desk" }
        store.setHandGesturesEnabled(false)
        try await until { !camera.isRunning }
        started().store.goOn()
        store.setHandGesturesEnabled(true)
        try await until { camera.activeDeviceUID == "desk" }
    }

    @Test func aSwitchThatWasLeftOnDoesItsWorkAfterARestart() async throws {
        let before = started()
        before.store.setHandGesturesEnabled(true)
        try await until { camera.isRunning }
        before.bus.stopAll()

        // macOS hasn't been asked, or somebody took the camera away there: xdive doesn't bring the question up by itself.
        for permission in [AVAuthorizationStatus.notDetermined, .denied] { started(permission).store.goOn() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!camera.isRunning)

        let after = started()
        after.store.goOn()
        try await until { after.bus.snapshot().activeModalities == ["hand_gesture"] }
        #expect(camera.isRunning && after.store.handGesturesEnabled)
    }
}
