import AppKit
import ImageIO
import SwiftUI
import XdiveClient

// Lazy, off-main-thread 2x image loader for the optional House popover look.
// When Standard is active, none of these functions decode or read any image file.

@MainActor enum HouseAssets {
    static let folder = "House"
    static let knownNames: [String] = [
        "house-roof",
        "house-floor",
        "house-ground",
        "street",
        "collie",
        "cloth",
        "room-film",
        "room-garden",
        "room-court",
        "room-engine",
        "room-kitchen",
        "room-desk",
        "sill-asleep",
    ]

    private static var cache: [String: NSImage] = [:]
    private static var inFlight: Set<String> = []
    private static var availabilityChecked: Bool?

    /// Cheap file-existence check only — never decodes any image bytes.
    static var isAvailable: Bool {
        if let availabilityChecked { return availabilityChecked }
        let ok = Bundle.xdiveApp.file("house-roof.png", in: folder) != nil
            && Bundle.xdiveApp.file("house-floor.png", in: folder) != nil
            && Bundle.xdiveApp.file("house-ground.png", in: folder) != nil
            && Bundle.xdiveApp.file("house-rooms.json", in: folder) != nil
        availabilityChecked = ok
        return ok
    }

    /// Number of images decoded into memory (used by tests to prove Standard decodes zero).
    static var decodedCount: Int { cache.count }

    /// Clears cached images (useful for tests or memory pressure).
    static func clearCache() {
        cache.removeAll()
        inFlight.removeAll()
    }

    /// Returns a cached image immediately if already decoded. Never triggers disk I/O.
    static func cachedImage(named name: String) -> NSImage? {
        cache[name]
    }

    /// Synchronous decode used solely in off-screen static renders (`ImageRenderer`).
    static func imageSync(named name: String) -> NSImage? {
        if let hit = cache[name] { return hit }
        guard let url = Bundle.xdiveApp.file("\(name).png", in: folder),
              let cg = Self.decodeOffThread(url: url, maxPixelSize: 1320) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
        cache[name] = image
        return image
    }

    /// Decodes `name` once off the main thread at 2x resolution and delivers it on main.
    static func loadAsync(named name: String, maxPixelSize: Int = 1320, completion: @escaping @MainActor (NSImage?) -> Void) {
        if let hit = cache[name] {
            completion(hit)
            return
        }
        guard !inFlight.contains(name),
              let url = Bundle.xdiveApp.file("\(name).png", in: folder) else {
            return
        }
        inFlight.insert(name)
        Task.detached(priority: .userInitiated) {
            let cg = Self.decodeOffThread(url: url, maxPixelSize: maxPixelSize)
            await MainActor.run {
                inFlight.remove(name)
                if let cg {
                    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
                    cache[name] = image
                    completion(image)
                } else {
                    completion(nil)
                }
            }
        }
    }

    /// Prewarms a set of house assets off the main thread once the House look is chosen.
    static func prewarm(_ names: [String] = knownNames) {
        for name in names where cache[name] == nil && !inFlight.contains(name) {
            loadAsync(named: name) { _ in }
        }
    }

    /// Synchronously populates the cache for off-screen hosted-window screenshot captures only.
    static func prewarmSync(_ names: [String] = knownNames) {
        for name in names where cache[name] == nil {
            _ = imageSync(named: name)
        }
    }

    nonisolated private static func decodeOffThread(url: URL, maxPixelSize: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return cg
        }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// Renders one cached painted house asset with zero layout jump while decoding.
struct HouseImage: View {
    let name: String
    var maxPixelSize: Int = 1320
    var contentMode: ContentMode? = .fit
    @ViewState private var loaded: NSImage?
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        let img = loaded ?? HouseAssets.cachedImage(named: name) ?? (shotStatic ? HouseAssets.imageSync(named: name) : nil)
        Group {
            if let img {
                if let contentMode {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: contentMode)
                } else {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                }
            } else {
                Color.clear
            }
        }
        .onAppear {
            if !shotStatic, loaded == nil, HouseAssets.cachedImage(named: name) == nil {
                HouseAssets.loadAsync(named: name, maxPixelSize: maxPixelSize) { image in
                    loaded = image
                }
            }
        }
    }
}
