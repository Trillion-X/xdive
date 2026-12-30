import ApplicationServices
import CoreVideo
import Foundation
import SharedCameraBus
import XdiveCore

/// Joins observations on the capture queues. No image survives the unit that consumes it.
final class OmniCapture: @unchecked Sendable {
    struct Visibility {
        let acquisitionNs: UInt64
        let measuredMs: Double
        let windows: [DuplexFrameCompositor.Window]
        let policy: WindowPolicyDocument
    }

    struct Unit: Sendable {
        let image: DuplexFrameCompositor.Frame
        let dynamics: DynamicsFrame
        let display: DisplayGeometry
        var target: WindowPolicyTarget? = nil
        var ax: OmniUnitClient.Facts.Accessibility? = nil
        let policy: WindowPolicyDocument
    }

    private let compositor = DuplexFrameCompositor()
    private let lock = NSLock()
    private var observations: [(CameraFramePacket, DynamicsFrame)] = []
    private var busy = false
    private var lastCaptureNs: UInt64?
    private var closed = false
    private let deliver: @MainActor @Sendable (Unit, OmniCapture) async -> Void

    init(deliver: @escaping @MainActor @Sendable (Unit, OmniCapture) async -> Void) {
        self.deliver = deliver
    }

    func camera(_ packet: CameraFramePacket, dynamics: DynamicsFrame) {
        lock.withLock {
            guard !closed, ScreenConsent.isGiven else { return }
            let bytes = CVPixelBufferGetDataSize(packet.pixelBuffer)
            let capacity = min(8, 16 * 1024 * 1024 / max(1, bytes))
            guard bytes > 0, capacity > 0 else { return }
            observations.removeAll {
                packet.acquisitionMs - $0.0.acquisitionMs > 150 || packet.deviceUID != $0.0.deviceUID
                    || $0.0.width != packet.width || $0.0.height != packet.height
            }
            observations.append((packet, dynamics))
            if observations.count > capacity { observations.removeFirst(observations.count - capacity) }
        }
    }

    func discardCameraEvidence() {
        lock.withLock { observations.removeAll() }
    }

    func close() {
        lock.withLock {
            closed = true
            observations.removeAll()
        }
    }

    func wantsPicture(at acquisitionNs: UInt64) -> Bool {
        ScreenConsent.isGiven && lock.withLock {
            guard !closed, !busy, let latest = observations.last,
                  abs(Double(acquisitionNs) / 1_000_000 - latest.0.acquisitionMs) <= 150 else { return false }
            return lastCaptureNs.map { acquisitionNs > $0 && acquisitionNs - $0 >= 500_000_000 } ?? true
        }
    }

    func visibility(acquisitionNs: UInt64) -> Visibility? {
        guard wantsPicture(at: acquisitionNs) else { return nil }
        let captureMs = Double(acquisitionNs) / 1_000_000
        let before = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        guard before >= captureMs, before - captureMs <= DuplexFrameCompositor.maximumSkewMs,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let measuredMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        guard measuredMs - captureMs <= DuplexFrameCompositor.maximumSkewMs else { return nil }
        let policy = WindowPolicyStore.shared.current
        var visible: [DuplexFrameCompositor.Window] = []
        for row in windows where (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
            guard let value = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: value),
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let id = row[kCGWindowNumber as String] as? UInt64 else { return nil }
            guard !bounds.isEmpty else { continue }
            let target = WindowPolicyTarget.forProcess(pid, appName: row[kCGWindowOwnerName as String] as? String,
                                                       windowTitle: row[kCGWindowName as String] as? String, windowID: id)
            visible.append(.init(target: target, bounds: bounds))
        }
        return Visibility(acquisitionNs: acquisitionNs, measuredMs: measuredMs, windows: visible, policy: policy)
    }

    func screen(_ pixels: CVPixelBuffer, display: DisplayGeometry, visibility: Visibility, secureFields: [CGRect]) {
        let screenMs = Double(visibility.acquisitionNs) / 1_000_000
        guard ScreenConsent.isGiven, WindowPolicyStore.shared.current == visibility.policy,
              let observation = lock.withLock({ () -> (CameraFramePacket, DynamicsFrame)? in
                  guard !closed, !busy,
                        lastCaptureNs.map({ visibility.acquisitionNs > $0 && visibility.acquisitionNs - $0 >= 500_000_000 }) ?? true,
                        let matched = observations.last(where: {
                            abs($0.0.acquisitionMs - screenMs) <= DuplexFrameCompositor.maximumSkewMs
                        }) else { return nil }
                  busy = true
                  lastCaptureNs = visibility.acquisitionNs
                  return matched
              }) else { return }
        let screen = DuplexFrameCompositor.ScreenFrame(pixels: pixels, acquisitionMs: screenMs,
            displayBounds: CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt),
            visibilityMs: visibility.measuredMs, visibleWindows: visibility.windows, secureFields: secureFields)
        let excluded = ScreenKeepOutInputs()
        let accepted = compositor.submit(camera: observation.0, screen: screen, grantRevision: 0,
                                         actorScope: "owner_ai", excluded: excluded, cameraClearedForRecipient: true)
        guard accepted, let image = compositor.takeLatest(grantRevision: 0, actorScope: "owner_ai", excluded: excluded) else {
            lock.withLock { busy = false }
            return
        }
        var target: WindowPolicyTarget?
        var ax: OmniUnitClient.Facts.Accessibility?
        if let point = CGEvent(source: nil)?.location, display.contains(point.x, point.y),
           let window = visibility.windows.first(where: { $0.bounds.contains(point) }),
           WindowPolicyEvaluator.evaluate(visibility.policy, target: window.target, actorScope: "owner_ai").see == .allow {
            target = window.target
            let system = AXNode.systemWide
            AXUIElementSetMessagingTimeout(system.element, 0.02)
            if let element = system.element(at: point), let bounds = element.frame,
               bounds.contains(point), window.bounds.contains(bounds) {
                let role = element.role
                if !role.isEmpty {
                    ax = .init(role: role, x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height)
                }
            }
        }
        let unit = Unit(image: image, dynamics: observation.1, display: display, target: target, ax: ax, policy: visibility.policy)
        Task { [self] in
            defer { lock.withLock { busy = false } }
            guard lock.withLock({ !closed }) else { return }
            await deliver(unit, self)
        }
    }
}
