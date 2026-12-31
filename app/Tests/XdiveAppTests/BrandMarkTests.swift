import AppKit
import Testing
import XdiveClient
import XdiveRoomKit
@testable import XdiveApp

private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@MainActor @Test func bundledBrandMarkIsSharedByRoomViewerProviderAndMenuBar() throws {
    let canonical = repo.appendingPathComponent("app/Sources/XdiveRoomKit/Resources/xdive-mark.png")
    let viewer = repo.appendingPathComponent("tools/share-live-screens-and-surfaces/show/xdive-mark.png")
    #expect(viewer.resolvingSymlinksInPath() == canonical.resolvingSymlinksInPath())
    #expect(try Data(contentsOf: XdiveBrandMark.assetURL) == Data(contentsOf: canonical))
    #expect(ProviderLogoAssets.url(forAsset: "xdive") == XdiveBrandMark.assetURL)
    #expect(ProviderLogoAssets.image(named: "xdive")?.tiffRepresentation == XdiveBrandMark.image().tiffRepresentation)
    #expect(StatusIcon.image(isHeard: true).tiffRepresentation == XdiveBrandMark.image(size: 20).tiffRepresentation)
    let template = StatusIcon.image()
    #expect(template.isTemplate)
    let data = try #require(template.tiffRepresentation)
    let pixels = try #require(NSBitmapImageRep(data: data))
    #expect(pixels.colorAt(x: pixels.pixelsWide / 2, y: pixels.pixelsHigh / 2)?.alphaComponent ?? 0 > 0.5)
}

@Test func brandSurfacesHaveOneMarkAndNoRetiredArtwork() throws {
    func source(_ path: String) throws -> String {
        try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }
    let bindings = [
        "app/Sources/XdiveApp/main.swift": "XdiveBrandMark.image(size: 20",
        "app/Sources/XdiveApp/TourSample.swift": "StatusIcon.image()",
        "app/Sources/XdiveApp/SettingsView.swift": "XdiveBrandMark(size:",
        "app/Sources/XdiveApp/UpdateController.swift": "XdiveBrandMark.image()",
        "app/Sources/XdiveApp/PopoverView.swift": "XdiveBrandMark(size:",
        "app/Sources/XdiveClient/UI/BuddyViews.swift": "XdiveBrandMark(size:",
        "app/Sources/XdiveRoomKit/XDiveOrbView.swift": "XdiveBrandMark.draw(",
        "app/Sources/XdiveRoomKit/WatchRoomDeckView.swift": "XdiveBrandMark()",
        "app/Sources/XdiveRoomKit/CursorHandoffOverlay.swift": "XdiveBrandMark.draw(",
        "mobile/Shared/Assets.xcassets/AppIcon.appiconset/Contents.json": "AppIcon.png",
        "mobile/project.yml": "make_icon.py\" --mobile",
        "app/scripts/make_icon.py": "Resources/xdive-mark.png",
        "app/scripts/bundle.sh": "make_icon.py",
        "tools/share-live-screens-and-surfaces/show/viewer.html": "/assets/xdive-mark.png",
        "tools/share-live-screens-and-surfaces/do-work/signal_server.mjs": "show/xdive-mark.png",
    ]
    for (path, expected) in bindings {
        #expect(try source(path).contains(expected), "\(path) should use \(expected)")
    }
    let retired = ["Hero" + "MetallicX", "XdiveLogoShape", "XdiveSignView", "xdive-sign.png",
                   "xdive-sign-one-color.png", "3.6,3.2 8.0,3.2"]
    let roots = ["app/Sources", "app/scripts", "mobile", "tools/share-live-screens-and-surfaces/show"]
    let sourceTypes: Set<String> = ["swift", "py", "sh", "html", "svg", "json", "plist"]
    for root in roots {
        let folder = repo.appendingPathComponent(root)
        let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                                 options: [.skipsHiddenFiles]))
        for case let file as URL in files where sourceTypes.contains(file.pathExtension) {
            let body = try String(contentsOf: file, encoding: .utf8)
            for mark in retired {
                #expect(!body.contains(mark), "\(file.lastPathComponent) still contains \(mark)")
            }
        }
    }
    for path in ["mac-look-app/xdive-sign.png", "mac-look-app/xdive-sign-one-color.png", "Resources/ProviderLogos/xdive.png"] {
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("app/Sources/XdiveClient/\(path)").path))
    }
}

/// The Mac tile holds the menu mark with a 10% inset. The mobile painting stays edge to edge.
@Test func desktopUsesMenuMarkAndMobileKeepsPainting() throws {
    func picture(_ image: NSImage) throws -> NSBitmapImageRep {
        let side = 256
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        return bitmap
    }
    func open(_ path: String) throws -> NSBitmapImageRep {
        try picture(#require(NSImage(contentsOf: repo.appendingPathComponent(path))))
    }
    let painting = try open("app/Resources/app-icon.png"), dock = try open("app/Resources/AppIcon.icns")
    let phone = try open("mobile/Shared/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
    // On a Mac the tile is 824 of 1024 wide, in the middle, with round corners.
    let mark = try open("app/Sources/XdiveRoomKit/Resources/xdive-mark.png")
    let wide = 824.0 / 1024 * 0.8, inset = (1 - wide) / 2
    var far = 0.0, farOnPhone = 0.0, seen = 0.0, opaque = 0.0
    for across in stride(from: 0.1, through: 0.9, by: 0.05) {
        for down in stride(from: 0.1, through: 0.9, by: 0.05) {
            func colour(_ from: NSBitmapImageRep, _ x: Double, _ y: Double) throws -> NSColor {
                try #require(from.colorAt(x: Int(x * 256), y: Int(y * 256))?.usingColorSpace(.sRGB))
            }
            func apart(_ a: NSColor, _ b: NSColor) -> Double {
                (abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)) / 3
            }
            let wanted = try colour(painting, across, down)
            let cursor = try colour(mark, across, down)
            if cursor.alphaComponent > 0.98 {
                far += apart(cursor, try colour(dock, inset + across * wide, inset + down * wide))
                opaque += 1
            }
            farOnPhone += apart(wanted, try colour(phone, across, down))
            seen += 1
        }
    }
    #expect(opaque > 40)
    #expect(far / opaque < 0.06)
    #expect(farOnPhone / seen < 0.03, "the phone's icon is \(farOnPhone / seen) away from the painting")
}
