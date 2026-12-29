import SwiftUI
import ImageIO
#if os(macOS)
import AppKit
#endif

/// The same artwork used by the room viewer and by the generated app icons.
public struct XdiveBrandMark: View {
    public static let assetURL = XdiveRoomKitResources.url("xdive-mark", extension: "png")!
    private static let artwork = CGImageSourceCreateImageAtIndex(
        CGImageSourceCreateWithURL(assetURL as CFURL, nil)!, 0, nil
    )!
    private let size: CGFloat?

    public init(size: CGFloat? = nil) { self.size = size }

    private static var picture: Image { Image(decorative: artwork, scale: 1) }

    public var body: some View {
        Self.picture.resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    static func draw(in rect: CGRect, in context: inout GraphicsContext, opacity: Double = 1) {
        var layer = context
        layer.opacity *= opacity
        layer.draw(picture, in: rect)
    }

    #if os(macOS)
    public static func image(size: CGFloat = 256, template: Bool = false) -> NSImage {
        let image = NSImage(cgImage: template ? monochrome : artwork, size: NSSize(width: size, height: size))
        image.isTemplate = template
        return image
    }

    /// The colored interiors supply the silhouettes. The white rims and shadow
    /// drop out so the adjacent cursors stay distinct at menu-bar size.
    private static let monochrome: CGImage = {
        let width = artwork.width, height = artwork.height
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(artwork, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: context.bytesPerRow * height, by: 4) {
            let high = Int(max(pixels[i], pixels[i + 1], pixels[i + 2]))
            let low = Int(min(pixels[i], pixels[i + 1], pixels[i + 2]))
            let alpha = Int(pixels[i + 3])
            pixels[i] = 0
            pixels[i + 1] = 0
            pixels[i + 2] = 0
            pixels[i + 3] = UInt8(min(alpha, max(0, (high - low - 26) * 4)))
        }
        return context.makeImage()!
    }()
    #endif
}

/// SwiftPM's development lookup can retain the build machine's path. Locate the
/// bundle as shipped on macOS, iOS and watchOS, or alongside test executables.
enum XdiveRoomKitResources {
    static func url(_ resource: String, extension kind: String? = nil) -> URL? {
        let folders = [Bundle.main.resourceURL, Bundle.main.bundleURL,
                       Bundle(for: CursorFaces.self).bundleURL.deletingLastPathComponent()]
        return folders.compactMap { $0 }.lazy.compactMap { folder in
            Bundle(url: folder.appendingPathComponent("xdive_XdiveRoomKit.bundle"))?
                .url(forResource: resource, withExtension: kind)
        }.first
    }
}
