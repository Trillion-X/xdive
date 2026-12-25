import AppKit
import ImageIO
import ScreenLookMacChrome
import XdiveClient

/// What any app may know about the person's desktop without macOS asking them: the wallpaper, and where which app has a window.
struct ShowDesktop {
    var wallpaper: CGImage?
    /// From front to back, in the points of the screen.
    var windows: [ShowDesks.Window] = []
    var isDark: Bool

    @MainActor init(of screen: NSScreen) {
        isDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        wallpaper = NSWorkspace.shared.desktopImageURL(for: screen).flatMap { Self.picture(at: $0, isDark: isDark, widest: screen.frame.width * 2) }
        // From AppKit's corner to the one windows are measured from.
        let corner = CGPoint(x: screen.frame.minX, y: Displays.main.heightPt - screen.frame.maxY), all = CGRect(origin: .zero, size: screen.frame.size)
        windows = ScreenPlaces().windows().compactMap { window in
            let frame = window.frame.offsetBy(dx: -corner.x, dy: -corner.y)
            guard frame.width > 160, frame.height > 100, frame.intersects(all) else { return nil }
            return ShowDesks.Window(frame: frame, app: window.appName, icon: NSRunningApplication(processIdentifier: window.pid)?.icon)
        }
        windows = Array(windows.prefix(10))
    }

    private static func picture(at url: URL, isDark: Bool, widest: CGFloat) -> CGImage? {
        guard mayRead(url), let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // One that changes with the day has several pictures: of two, the second is the dark one.
        let count = CGImageSourceGetCount(source), at = isDark && count == 2 ? 1 : 0
        let how: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: widest, kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(source, at, how as CFDictionary)
    }

    /// Only where every app may look. For the Desktop, Documents, Downloads, iCloud, another app's folders or another disk macOS
    /// would ask the person first, and nobody may be asked anything before the film.
    static func mayRead(_ url: URL, home: String = NSHomeDirectory()) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard url.isFileURL, !path.contains(".photoslibrary/") else { return false }
        return ["/System/", "/Library/Desktop Pictures/", "/Library/Application Support/com.apple.idleassetsd/",
                home + "/Pictures/", home + "/Library/Application Support/com.apple.wallpaper/", home + "/Library/Application Support/com.apple.mobileAssetDesktop/"].contains(where: path.hasPrefix)
    }
}

@MainActor extension ShowFaces {
    /// Those that ship with the app: its logos, and the portraits a friend's cursor has.
    static let shipped: ShowFaces = {
        var kept: [String: NSImage] = [:]
        return ShowFaces { key in
            if let image = kept[key] { return image }
            let portrait = AvatarStyleRegistry.bundledPacksDirectoryURL()?.appendingPathComponent(key.replacingOccurrences(of: "/", with: "/avatars/") + ".webp")
            let image = key.contains("/") ? portrait.flatMap(NSImage.init(contentsOf:)) : ProviderLogoAssets.image(named: key)
            kept[key] = image
            return image
        }
    }()
}

extension ShowType {
    /// The film's letters come with the app. Once is enough.
    static let isHere: Bool = Bundle.xdiveApp.url(forResource: "CalSans", withExtension: "ttf").map { CTFontManagerRegisterFontsForURL($0 as CFURL, .process, nil) } ?? false
}

extension MacLook {
    /// The app's own look, in the size of a stage (`mac-look-stage`).
    static let stage: MacLook = {
        guard let folder = Bundle.xdiveClient.resourceURL, let palette = Bundle.xdiveClient.file("screen-look-palette.json", in: "Tokens"),
              let look = try? load(palette: palette, rows: folder.appendingPathComponent("mac-look"), folder.appendingPathComponent("mac-look-app"), folder.appendingPathComponent("mac-look-stage")) else { return .current }
        return look
    }()
}
