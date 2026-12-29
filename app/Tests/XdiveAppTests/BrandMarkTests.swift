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
