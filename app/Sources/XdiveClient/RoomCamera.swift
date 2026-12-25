import AVFoundation
import CoreVideo
import Foundation
import SharedCameraBus

/// A camera of this Mac as one more picture in a room. Its light is on only while it is shared.
enum RoomCamera {
    static func start(_ id: String, backend: any CameraCaptureBackend, onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
                      onEnded: @escaping @Sendable (String) -> Void) async -> ActorSurfaceStreamToken? {
        guard let camera = backend.availableDevices().first(where: { $0.uniqueID == id }) else { return nil }
        let held = Held(backend)
        // Opening a camera takes up to a second, so never on the main thread.
        let isOn = await Task.detached(priority: .userInitiated) {
            (try? held.backend.start(device: camera, config: CameraBusConfig(resolution: .init(width: 1280, height: 720), fpsActive: 30)) { picture, _ in onBuffer(picture) }) != nil
        }.value
        guard isOn else { return nil }
        let unplugged = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { note in
            if (note.object as? AVCaptureDevice)?.uniqueID == id { onEnded("The camera was unplugged") }
        }
        held.watch = unplugged
        return ActorSurfaceStreamToken {
            held.watch.map(NotificationCenter.default.removeObserver)
            Task.detached { held.backend.stopAndRelease() }
        }
    }

    /// The backend does its own locking on its picture queue; it is started once and stopped once.
    private final class Held: @unchecked Sendable {
        let backend: any CameraCaptureBackend
        var watch: (any NSObjectProtocol)?
        init(_ backend: any CameraCaptureBackend) { self.backend = backend }
    }
}
