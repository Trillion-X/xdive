// Offline crisp QR code generator for 1-click phone join links
// (`https://join.goxdive.com/r/<room_id>#t=<token>&k=<e2ee_key>`).
// Uses CoreImage's CIQRCodeGenerator rendered with nearest-neighbor scaling
// (interpolationQuality = .none) so every module stays razor-sharp for phone cameras.

import AppKit
import CoreGraphics
import CoreImage
import Foundation

public enum ShareQRCodeGenerator {
    /// Generates a razor-sharp square `CGImage` QR code of exact `pixelSize × pixelSize` dimensions.
    public static func makeCGImage(from text: String, pixelSize: Int = 240, quietZoneModules: Int = 2) -> CGImage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, pixelSize > 0, let data = trimmed.data(using: .utf8) else {
            return nil
        }
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let rawOutput = filter.outputImage else {
            return nil
        }

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let moduleImage = context.createCGImage(rawOutput, from: rawOutput.extent) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let bitmap = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        bitmap.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        bitmap.interpolationQuality = .none

        let moduleCount = max(1, moduleImage.width)
        let padPx = (Double(pixelSize) * Double(max(0, quietZoneModules))) / Double(moduleCount + max(0, quietZoneModules) * 2)
        let drawSize = max(1.0, Double(pixelSize) - 2.0 * padPx)
        let drawRect = CGRect(x: padPx, y: padPx, width: drawSize, height: drawSize)
        bitmap.draw(moduleImage, in: drawRect)
        return bitmap.makeImage()
    }

    /// Convenience `NSImage` wrapper carrying exact pixel representation.
    public static func makeNSImage(from text: String, pixelSize: Int = 240, quietZoneModules: Int = 2) -> NSImage? {
        guard let cg = makeCGImage(from: text, pixelSize: pixelSize, quietZoneModules: quietZoneModules) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: pixelSize, height: pixelSize))
    }
}
