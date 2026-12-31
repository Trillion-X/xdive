import ApplicationServices
import CoreVideo
import Foundation
import SharedCameraBus
import XdiveCore

/// Joins observations on the capture queues. No image survives the unit that consumes it.
final class OmniCapture: @unchecked Sendable {
    struct Visibility {
        let acquisitionNs: UInt64
        let filterSelectedAt: UInt64
        let measuredMs: Double
        let windows: [DuplexFrameCompositor.Window]
        let policy: WindowPolicyDocument
        let hiddenSignature: [String]
    }

    struct Unit: Sendable {
        let image: DuplexFrameCompositor.Frame
        let dynamics: DynamicsFrame
        let display: DisplayGeometry
        var target: WindowPolicyTarget? = nil
        var ax: OmniUnitClient.Facts.Accessibility? = nil
        let policy: WindowPolicyDocument
        var screenCaptureTime: UInt64? = nil
    }

    private let compositor = DuplexFrameCompositor()
    private let lock = NSLock()
    private var observations: [(packet: CameraFramePacket, dynamics: DynamicsFrame, cameraCleared: Bool, grantRevision: UInt64)] = []
    private var grantRevision: UInt64 = 1
    private var busy = false
    private var lastCaptureNs: UInt64?
    private var closed = false
    private let deliver: @MainActor @Sendable (Unit, OmniCapture) async -> Void

    init(deliver: @escaping @MainActor @Sendable (Unit, OmniCapture) async -> Void) {
        self.deliver = deliver
    }

    func camera(_ packet: CameraFramePacket, dynamics: DynamicsFrame, cameraClearedForRecipient: Bool = false) {
        lock.withLock {
            guard !closed, ScreenConsent.isGiven, cameraClearedForRecipient else { return }
            let bytes = CVPixelBufferGetDataSize(packet.pixelBuffer)
            let capacity = min(8, 16 * 1024 * 1024 / max(1, bytes))
            guard bytes > 0, capacity > 0 else { return }
            observations.removeAll {
                packet.acquisitionMs - $0.packet.acquisitionMs > 150 || packet.deviceUID != $0.packet.deviceUID
                    || $0.packet.width != packet.width || $0.packet.height != packet.height
            }
            observations.append((packet, dynamics, cameraClearedForRecipient, grantRevision))
            if observations.count > capacity { observations.removeFirst(observations.count - capacity) }
        }
    }

    func discardCameraEvidence() {
        lock.withLock {
            grantRevision &+= 1
            observations.removeAll()
        }
    }

    func close() {
        lock.withLock {
            closed = true
            grantRevision &+= 1
            observations.removeAll()
        }
    }

    func wantsPicture(at acquisitionNs: UInt64) -> Bool {
        ScreenConsent.isGiven && lock.withLock {
            guard !closed, !busy, let latest = observations.last, latest.cameraCleared,
                  abs(Double(acquisitionNs) / 1_000_000 - latest.packet.acquisitionMs) <= 150 else { return false }
            return lastCaptureNs.map { acquisitionNs > $0 && acquisitionNs - $0 >= 500_000_000 } ?? true
        }
    }

    private static func hiddenSignature(for windows: [DuplexFrameCompositor.Window], policy: WindowPolicyDocument) -> [String] {
        windows.compactMap { window in
            guard WindowPolicyEvaluator.evaluate(policy, target: window.target, actorScope: "owner_ai").see != .allow else {
                return nil
            }
            let b = window.bounds
            let id = window.target.windowID ?? 0
            let title = window.target.windowTitle ?? ""
            return "\(id):\(Int(b.minX.rounded())),\(Int(b.minY.rounded())),\(Int(b.width.rounded())),\(Int(b.height.rounded())):\(title)"
        }.sorted()
    }

    private static func snapshotWindows() -> [DuplexFrameCompositor.Window]? {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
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
        return visible
    }

    func visibility(acquisitionNs: UInt64, filterSelectedAt: UInt64) -> Visibility? {
        guard wantsPicture(at: acquisitionNs) else { return nil }
        let captureMs = Double(acquisitionNs) / 1_000_000
        let before = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        guard before >= captureMs, before - captureMs <= DuplexFrameCompositor.maximumSkewMs,
              let visible = Self.snapshotWindows() else { return nil }
        let measuredMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
        guard measuredMs - captureMs <= DuplexFrameCompositor.maximumSkewMs else { return nil }
        let policy = WindowPolicyStore.shared.current
        return Visibility(
            acquisitionNs: acquisitionNs,
            filterSelectedAt: filterSelectedAt,
            measuredMs: measuredMs,
            windows: visible,
            policy: policy,
            hiddenSignature: Self.hiddenSignature(for: visible, policy: policy)
        )
    }

    func screen(_ pixels: CVPixelBuffer, display: DisplayGeometry, visibility: Visibility, secureFields: [CGRect]) {
        let screenMs = Double(visibility.acquisitionNs) / 1_000_000
        guard ScreenConsent.isGiven, WindowPolicyStore.shared.current == visibility.policy,
              let observation = lock.withLock({ () -> (packet: CameraFramePacket, dynamics: DynamicsFrame, cameraCleared: Bool, grantRevision: UInt64)? in
                  guard !closed, !busy,
                        lastCaptureNs.map({ visibility.acquisitionNs > $0 && visibility.acquisitionNs - $0 >= 500_000_000 }) ?? true,
                        let matched = observations.last(where: {
                            $0.cameraCleared && $0.grantRevision == grantRevision &&
                            abs($0.packet.acquisitionMs - screenMs) <= DuplexFrameCompositor.maximumSkewMs
                        }) else { return nil }
                  busy = true
                  lastCaptureNs = visibility.acquisitionNs
                  return matched
              }) else { return }
        let screen = DuplexFrameCompositor.ScreenFrame(pixels: pixels, acquisitionMs: screenMs,
            displayBounds: CGRect(x: display.x, y: display.y, width: display.widthPt, height: display.heightPt),
            visibilityMs: visibility.measuredMs, visibleWindows: visibility.windows, secureFields: secureFields)
        let excluded = ScreenKeepOutInputs()
        let accepted = compositor.submit(camera: observation.packet, screen: screen, grantRevision: observation.grantRevision,
                                         actorScope: "owner_ai", excluded: excluded, cameraClearedForRecipient: observation.cameraCleared)
        // Re-check hidden-window geometry & titles after composition so a hide-ruled window that moved or changed title
        // during frame acquisition can never leak exposed pixels into the composite.
        guard accepted,
              let afterWindows = Self.snapshotWindows(),
              Self.hiddenSignature(for: afterWindows, policy: visibility.policy) == visibility.hiddenSignature,
              let image = compositor.takeLatest(grantRevision: observation.grantRevision, actorScope: "owner_ai", excluded: excluded) else {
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
        let unit = Unit(image: image, dynamics: observation.dynamics, display: display, target: target, ax: ax, policy: visibility.policy,
                        screenCaptureTime: visibility.filterSelectedAt)
        Task { [self] in
            defer { lock.withLock { busy = false } }
            guard lock.withLock({ !closed }) else { return }
            await deliver(unit, self)
        }
    }
}
