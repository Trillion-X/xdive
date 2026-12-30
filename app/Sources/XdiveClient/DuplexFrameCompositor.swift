import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation
import ImageIO
import SharedCameraBus
import UniformTypeIdentifiers
import XdiveCore

/// A local, volatile bridge to a duplex input that accepts one JPEG per unit.
public final class DuplexFrameCompositor: @unchecked Sendable {
    public struct Window {
        public let target: WindowPolicyTarget
        /// Global Quartz bounds, with the origin at the top left.
        public let bounds: CGRect

        public init(target: WindowPolicyTarget, bounds: CGRect) {
            self.target = target
            self.bounds = bounds
        }
    }

    public struct ScreenFrame {
        public let pixels: CVPixelBuffer
        public let acquisitionMs: Double
        public let displayBounds: CGRect
        public let visibilityMs: Double
        /// Capture-time visibility evidence for the entire captured display.
        public let visibleWindows: [Window]
        /// Secure-field mask for this image. Nil means the capture owner could not verify it.
        public let secureFields: [CGRect]?

        public init(pixels: CVPixelBuffer, acquisitionMs: Double, displayBounds: CGRect, visibilityMs: Double,
                    visibleWindows: [Window], secureFields: [CGRect]?) {
            self.pixels = pixels
            self.acquisitionMs = acquisitionMs
            self.displayBounds = displayBounds
            self.visibilityMs = visibilityMs
            self.visibleWindows = visibleWindows
            self.secureFields = secureFields
        }
    }

    public struct Frame: Sendable {
        public let jpeg: Data
        public let cameraAcquisitionMs: Double
        public let screenAcquisitionMs: Double
    }

    private struct Entry {
        let frame: Frame
        let grantRevision: UInt64
        let actorScope: String
        let excluded: ScreenKeepOutInputs
        let policy: WindowPolicyDocument
    }

    public static let maximumBytes = 64 * 1024 * 1024
    public static let maximumSkewMs = 33.0

    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let policy: WindowPolicyStore
    private let clock: @Sendable () -> Double
    private var ring: [Entry] = []
    private var bytes = 0

    public init(policy: WindowPolicyStore = .shared,
                clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 }) {
        self.policy = policy
        self.clock = clock
    }

    /// The capture owner supplies camera clearance and capture-time screen evidence for the same recipient.
    @discardableResult
    public func submit(camera: CameraFramePacket, screen: ScreenFrame, grantRevision: UInt64, actorScope: String,
                       excluded: ScreenKeepOutInputs, cameraClearedForRecipient: Bool) -> Bool {
        lock.withLock {
            let document = policy.current
            prune(now: clock(), grantRevision: grantRevision, actorScope: actorScope, excluded: excluded, policy: document)
            guard cameraClearedForRecipient else {
                clear()
                return false
            }
            let now = clock()
            guard camera.arrivalMs >= camera.acquisitionMs, camera.arrivalMs <= now,
                  [camera.acquisitionMs, screen.acquisitionMs, screen.visibilityMs].allSatisfy({
                      $0.isFinite && $0 >= 0 && now >= $0 && now - $0 <= 2_000
                  }),
                  abs(camera.acquisitionMs - screen.acquisitionMs) <= Self.maximumSkewMs,
                  abs(screen.acquisitionMs - screen.visibilityMs) <= Self.maximumSkewMs,
                  ring.last.map({ $0.frame.cameraAcquisitionMs < camera.acquisitionMs }) ?? true,
                  var masks = screen.secureFields, Self.valid(screen.displayBounds),
                  screen.visibleWindows.allSatisfy({ Self.valid($0.bounds) }),
                  masks.allSatisfy(Self.valid) else { return false }
            for window in screen.visibleWindows {
                let target = window.target
                let excludedWindow = target.windowID.map { $0 <= UInt32.max && excluded.windowIDs.contains(UInt32($0)) } ?? false
                let excludedApp = target.bundleID.map(excluded.bundleIDs.contains) ?? false
                if excludedWindow || excludedApp || WindowPolicyEvaluator.evaluate(document, target: target, actorScope: actorScope).see == .hide {
                    masks.append(window.bounds)
                }
            }
            // Reserve room for the scaled inputs, canvas and JPEG encoder. Mutable state retains encoded bytes only.
            let cameraBytes = CVPixelBufferGetDataSize(camera.pixelBuffer)
            let screenBytes = CVPixelBufferGetDataSize(screen.pixels)
            let inputLimit = Self.maximumBytes - 24 * 1024 * 1024
            guard cameraBytes > 0, screenBytes > 0, screenBytes <= inputLimit,
                  cameraBytes <= inputLimit - screenBytes else { return false }
            evict(untilAtMost: inputLimit - screenBytes - cameraBytes)
            guard let jpeg = autoreleasepool(invoking: { compose(camera.pixelBuffer, screen: screen, masks: masks) }),
                  jpeg.count <= Self.maximumBytes, policy.current == document else { return false }
            evict(untilAtMost: Self.maximumBytes - jpeg.count)
            let frame = Frame(jpeg: jpeg, cameraAcquisitionMs: camera.acquisitionMs, screenAcquisitionMs: screen.acquisitionMs)
            ring.append(Entry(frame: frame, grantRevision: grantRevision, actorScope: actorScope, excluded: excluded, policy: document))
            bytes += jpeg.count
            return true
        }
    }

    /// Consume the newest eligible image for a unit and discard any superseded candidates.
    public func takeLatest(grantRevision: UInt64, actorScope: String, excluded: ScreenKeepOutInputs) -> Frame? {
        lock.withLock {
            prune(now: clock(), grantRevision: grantRevision, actorScope: actorScope, excluded: excluded, policy: policy.current)
            defer { clear() }
            return ring.last?.frame
        }
    }

    public func discardAll() { lock.withLock { clear() } }

    private func clear() {
        ring.removeAll()
        bytes = 0
    }

    private func prune(now: Double, grantRevision: UInt64, actorScope: String, excluded: ScreenKeepOutInputs,
                       policy: WindowPolicyDocument) {
        if let last = ring.last,
           last.grantRevision != grantRevision || last.actorScope != actorScope || last.excluded != excluded || last.policy != policy {
            clear()
        }
        while let oldest = ring.first, now - min(oldest.frame.cameraAcquisitionMs, oldest.frame.screenAcquisitionMs) > 2_000 {
            bytes -= ring.removeFirst().frame.jpeg.count
        }
    }

    private func evict(untilAtMost byteLimit: Int) {
        while bytes > byteLimit { bytes -= ring.removeFirst().frame.jpeg.count }
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isEmpty && [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
    }

    private func raster(_ buffer: CVPixelBuffer, maxWidth: Double, maxHeight: Double) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, maxWidth / image.extent.width, maxHeight / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: scaled.extent.integral)
    }

    private func compose(_ camera: CVPixelBuffer, screen: ScreenFrame, masks: [CGRect]) -> Data? {
        guard let person = raster(camera, maxWidth: 480, maxHeight: 720),
              let desktop = raster(screen.pixels, maxWidth: 1280, maxHeight: 720) else { return nil }
        let labelHeight = 26
        let width = person.width + desktop.width
        let height = max(person.height, desktop.height) + labelHeight
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let desktopX = CGFloat(person.width)
        let desktopY = CGFloat(height - labelHeight - desktop.height)
        canvas.setFillColor(gray: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.draw(person, in: CGRect(x: 0, y: height - labelHeight - person.height, width: person.width, height: person.height))
        canvas.draw(desktop, in: CGRect(x: desktopX, y: desktopY, width: CGFloat(desktop.width), height: CGFloat(desktop.height)))
        let sx = CGFloat(desktop.width) / screen.displayBounds.width
        let sy = CGFloat(desktop.height) / screen.displayBounds.height
        canvas.saveGState()
        canvas.clip(to: CGRect(x: desktopX, y: desktopY, width: CGFloat(desktop.width), height: CGFloat(desktop.height)))
        for mask in masks {
            let hidden = mask.intersection(screen.displayBounds)
            guard !hidden.isEmpty else { continue }
            let rect = CGRect(x: desktopX + (hidden.minX - screen.displayBounds.minX) * sx,
                              y: desktopY + (screen.displayBounds.maxY - hidden.maxY) * sy,
                              width: hidden.width * sx, height: hidden.height * sy).integral
            // Cover nearby pixels that the image resampler could have mixed into the masked edge.
            canvas.fill(rect.insetBy(dx: -2, dy: -2))
        }
        canvas.restoreGState()
        drawLabel("Camera", at: 6, y: height - 18, canvas: canvas)
        drawLabel("Screen", at: person.width + 6, y: height - 18, canvas: canvas)

        let data = NSMutableData()
        guard let image = canvas.makeImage(),
              let jpeg = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(jpeg, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        return CGImageDestinationFinalize(jpeg) ? data as Data : nil
    }

    private func drawLabel(_ label: String, at x: Int, y: Int, canvas: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 14, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let text = NSAttributedString(string: label, attributes: attributes)
        canvas.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(text), canvas)
    }
}
