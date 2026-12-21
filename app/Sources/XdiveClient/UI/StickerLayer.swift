import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
import XdiveCore

// MARK: - Open-DATA Viral Sticker & Media Catalog

/// One entry from the open-DATA sticker catalog (`catalog.json` / `GET /api/stickers`).
public struct StickerCatalogEntry: Codable, Equatable, Identifiable, Sendable {
    public struct SizeSpec: Codable, Equatable, Sendable {
        public let width: Double
        public let height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    public let id: String
    public let slug: String
    public let packId: String?
    public let label: String
    public let category: String
    public let tags: [String]?
    public let mediaKind: String?
    public let animated: Bool?
    public let file: String?
    public let assetURL: String?
    public let url: String?
    public let mime: String?
    public let transparent: Bool?
    public let defaultSize: SizeSpec?
    public let dataURI: String

    enum CodingKeys: String, CodingKey {
        case id, slug, label, category, tags, file, url, mime, transparent, animated
        case packId = "pack_id"
        case mediaKind = "media_kind"
        case assetURL = "asset_url"
        case defaultSize = "default_size"
        case dataURI = "data_uri"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        slug = try c.decode(String.self, forKey: .slug)
        packId = try c.decodeIfPresent(String.self, forKey: .packId)
        label = try c.decode(String.self, forKey: .label)
        category = try c.decodeIfPresent(String.self, forKey: .category) ?? (packId ?? "y2k-chrome-3d")
        tags = try c.decodeIfPresent([String].self, forKey: .tags)
        mediaKind = try c.decodeIfPresent(String.self, forKey: .mediaKind)
        animated = try c.decodeIfPresent(Bool.self, forKey: .animated)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        assetURL = try c.decodeIfPresent(String.self, forKey: .assetURL)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        mime = try c.decodeIfPresent(String.self, forKey: .mime)
        transparent = try c.decodeIfPresent(Bool.self, forKey: .transparent)
        defaultSize = try c.decodeIfPresent(SizeSpec.self, forKey: .defaultSize)
        dataURI = try c.decodeIfPresent(String.self, forKey: .dataURI) ?? ""
    }

    public var pack: String {
        packId ?? category
    }

    public var isAnimated: Bool {
        animated ?? (mime?.lowercased() == "image/gif")
    }

    public var size: CGSize {
        CGSize(
            width: defaultSize?.width ?? 168,
            height: defaultSize?.height ?? 168
        )
    }

    /// Best source URI for network/WebView placement (prefers loopback asset URL, falls back to data URI or file).
    public func resolvedPlacementSrc(daemonOrigin: String = "http://127.0.0.1:8765") -> String {
        if let url, url.hasPrefix("http://") || url.hasPrefix("https://") {
            return url
        }
        if let assetURL, !assetURL.isEmpty {
            return assetURL.hasPrefix("/") ? "\(daemonOrigin)\(assetURL)" : assetURL
        }
        if let file, !file.isEmpty {
            return "\(daemonOrigin)/api/stickers/asset/\(file)"
        }
        return dataURI
    }

    public init(
        id: String,
        slug: String,
        packId: String? = nil,
        label: String,
        category: String = "y2k-chrome-3d",
        tags: [String]? = nil,
        mediaKind: String? = "sticker",
        animated: Bool? = false,
        file: String? = nil,
        assetURL: String? = nil,
        url: String? = nil,
        mime: String? = "image/png",
        transparent: Bool? = true,
        defaultSize: SizeSpec? = SizeSpec(width: 168, height: 168),
        dataURI: String = ""
    ) {
        self.id = id
        self.slug = slug
        self.packId = packId ?? category
        self.label = label
        self.category = category
        self.tags = tags
        self.mediaKind = mediaKind
        self.animated = animated
        self.file = file
        self.assetURL = assetURL
        self.url = url
        self.mime = mime
        self.transparent = transparent
        self.defaultSize = defaultSize
        self.dataURI = dataURI
    }
}

/// Live search / trending result returned by `GET /api/stickers/search` and `GET /api/stickers/trending`.
public struct StickerSearchResult: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let kind: String
    public let previewURL: String
    public let url: String
    public let width: Double?
    public let height: Double?
    public let provider: String?
    public let animated: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, kind, url, width, height, provider, animated
        case previewURL = "preview_url"
    }

    public var isAnimated: Bool {
        animated ?? (url.lowercased().hasSuffix(".gif") || previewURL.lowercased().hasSuffix(".gif"))
    }

    public var fittedSize: CGSize {
        let w = CGFloat(width ?? 200)
        let h = CGFloat(height ?? 168)
        return StickerPasteAndDropHelper.fittedStickerSize(
            naturalSize: CGSize(width: max(48, w), height: max(48, h)),
            maxEdge: 210
        )
    }
}

private struct StickerSearchEnvelope: Codable {
    let ok: Bool?
    let items: [StickerSearchResult]?
}

private struct StickerCatalogDocument: Codable {
    let packId: String?
    let stickers: [StickerCatalogEntry]

    enum CodingKeys: String, CodingKey {
        case packId = "pack_id"
        case stickers
    }
}

/// Loads the open-DATA viral sticker packs (`y2k-chrome-3d` and `unhinged-meme-stickers`) directly from
/// staged `Bundle.main.resourceURL/brain/tools/place-stickers-and-gifs-on-a-layer/read-data/`
/// (with repo fallback `tools/place-stickers-and-gifs-on-a-layer/read-data/`) + caches raw bytes & decoded images.
public enum StickerCatalog {
    public static let starterPackID = "viral-stickers-v2"
    public static let y2kPackID = "y2k-chrome-3d"
    public static let unhingedPackID = "unhinged-meme-stickers"
    public static let relativeReadDataPath = "tools/place-stickers-and-gifs-on-a-layer/read-data"
    public static let bundledBrainReadDataPath = "brain/tools/place-stickers-and-gifs-on-a-layer/read-data"

    private static let lock = NSLock()
    private static var cachedEntries: [StickerCatalogEntry]?
    private static var imageCache: [String: NSImage] = [:]
    private static var dataCache: [String: Data] = [:]

    /// Resolves the canonical `place-stickers-and-gifs-on-a-layer/read-data/` directory in priority order:
    /// 1. Explicit `XDIVE_STICKERS_READ_DATA_DIR` environment override
    /// 2. Packaged `.app` staged brain dir (`Bundle.main.resourceURL/brain/tools/place-stickers-and-gifs-on-a-layer/read-data/`)
    /// 3. Injected `bundle.resourceURL/brain/tools/place-stickers-and-gifs-on-a-layer/read-data/`
    /// 4. Repo checkout fallback (`tools/place-stickers-and-gifs-on-a-layer/read-data/`) discovered upward from CWD / bundle paths
    public static func resolveReadDataDirectory(
        bundle: Bundle? = nil,
        mainBundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> URL? {
        let resolvedBundle = bundle ?? .module
        let fm = FileManager.default
        func isValidReadDataDir(_ dir: URL) -> Bool {
            fm.fileExists(atPath: dir.appendingPathComponent("sticker-catalog.json").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("catalog.json").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("stretchy-arm-physics.json").path)
        }

        if let raw = environment["XDIVE_STICKERS_READ_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let envURL = URL(fileURLWithPath: raw, isDirectory: true)
            if isValidReadDataDir(envURL) {
                return envURL
            }
        }

        var directCandidates: [URL] = []
        if let mainRes = mainBundle.resourceURL {
            directCandidates.append(mainRes.appendingPathComponent(bundledBrainReadDataPath, isDirectory: true))
            directCandidates.append(mainRes.appendingPathComponent(relativeReadDataPath, isDirectory: true))
        }
        if let bundleRes = resolvedBundle.resourceURL {
            directCandidates.append(bundleRes.appendingPathComponent(bundledBrainReadDataPath, isDirectory: true))
            directCandidates.append(bundleRes.appendingPathComponent(relativeReadDataPath, isDirectory: true))
        }
        for dir in directCandidates where isValidReadDataDir(dir) {
            return dir
        }

        // Walk upward from CWD, SwiftPM module bundle URL, and main bundle URL to locate repo `tools/.../read-data/`
        let anchorURLs: [URL] = [
            URL(fileURLWithPath: currentDirectory, isDirectory: true),
            resolvedBundle.bundleURL,
            mainBundle.bundleURL,
        ]
        for anchor in anchorURLs {
            var cursor = anchor.standardizedFileURL
            for _ in 0..<8 {
                let candidate = cursor.appendingPathComponent(relativeReadDataPath, isDirectory: true)
                if isValidReadDataDir(candidate) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path {
                    break
                }
                cursor = parent
            }
        }
        return nil
    }

    public static var entries: [StickerCatalogEntry] {
        lock.lock()
        if let cached = cachedEntries {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let loaded = load(from: .module)
        lock.lock()
        cachedEntries = loaded
        lock.unlock()
        return loaded
    }

    public static func entries(forPack packID: String) -> [StickerCatalogEntry] {
        entries.filter { $0.pack == packID }
    }

    public static func load(from bundle: Bundle) -> [StickerCatalogEntry] {
        var candidateURLs: [URL] = []
        if let readDataDir = resolveReadDataDirectory(bundle: bundle) {
            candidateURLs.append(readDataDir.appendingPathComponent("sticker-catalog.json"))
            candidateURLs.append(readDataDir.appendingPathComponent("catalog.json"))
        }
        let bundleURLs: [URL?] = [
            bundle.url(forResource: "sticker-catalog", withExtension: "json", subdirectory: "Stickers"),
            bundle.url(forResource: "catalog", withExtension: "json", subdirectory: "Stickers"),
            bundle.url(forResource: "sticker-catalog", withExtension: "json"),
            bundle.url(forResource: "catalog", withExtension: "json"),
        ]
        candidateURLs.append(contentsOf: bundleURLs.compactMap { $0 })
        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONDecoder().decode(StickerCatalogDocument.self, from: data) {
                return doc.stickers
            }
        }
        return []
    }

    public static func entry(idOrSlug: String) -> StickerCatalogEntry? {
        let needle = idOrSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        return entries.first { $0.id == needle || $0.slug == needle }
    }

    /// Resolves raw image bytes synchronously from bundle resources, local file path, or data URI.
    public static func rawImageData(for src: String, bundle: Bundle? = nil) -> Data? {
        let resolvedBundle = bundle ?? .module
        let key = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }

        lock.lock()
        if let hit = dataCache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let resolved: Data? = {
            if key.lowercased().hasPrefix("data:image/"),
               let comma = key.firstIndex(of: ",") {
                let meta = key[..<comma].lowercased()
                let body = String(key[key.index(after: comma)...])
                if meta.contains(";base64") {
                    return Data(base64Encoded: body, options: .ignoreUnknownCharacters)
                }
            }
            if let entry = entry(idOrSlug: key) {
                if !entry.dataURI.isEmpty, let d = rawImageData(for: entry.dataURI, bundle: resolvedBundle) {
                    return d
                }
                if let file = entry.file, let d = bundledFileData(relFile: file, bundle: resolvedBundle) {
                    return d
                }
            }
            if key.hasPrefix("/"), FileManager.default.fileExists(atPath: key) {
                return try? Data(contentsOf: URL(fileURLWithPath: key))
            }
            // Match `/api/stickers/asset/<pack>/<file>` or `http://127.0.0.1:.../api/stickers/asset/<pack>/<file>` against local bundle first
            if let range = key.range(of: "/api/stickers/asset/") {
                let rel = String(key[range.upperBound...])
                if let d = bundledFileData(relFile: rel, bundle: resolvedBundle) {
                    return d
                }
            }
            // Match `~/.xdive/sticker-cache/<file>` when URL points to `/api/stickers/cache/<file>`
            if let range = key.range(of: "/api/stickers/cache/") {
                let fname = String(key[range.upperBound...])
                if !fname.contains("..") && !fname.contains("/") {
                    let cachePath = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".xdive/sticker-cache/\(fname)")
                    if let d = try? Data(contentsOf: cachePath) {
                        return d
                    }
                }
            }
            if let d = bundledFileData(relFile: key, bundle: resolvedBundle) {
                return d
            }
            return nil
        }()

        if let resolved {
            storeCachedData(resolved, forKey: key)
        }
        return resolved
    }

    private static func storeCachedData(_ data: Data, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if dataCache.count > 128 { dataCache.removeAll() }
        dataCache[key] = data
    }

    /// Asynchronously resolves raw image bytes (bundle/local cache first, else HTTP fetch with in-memory cache).
    public static func fetchImageData(for src: String) async -> Data? {
        if let local = rawImageData(for: src) {
            return local
        }
        let key = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: key),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        storeCachedData(data, forKey: key)
        return data
    }

    private static func bundledFileData(relFile: String, bundle: Bundle) -> Data? {
        let clean = relFile.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty, !clean.contains("..") else { return nil }

        if let readDataDir = resolveReadDataDirectory(bundle: bundle) {
            let directCandidates = [
                readDataDir.appendingPathComponent("stickers").appendingPathComponent(clean),
                readDataDir.appendingPathComponent(clean),
            ]
            for url in directCandidates {
                if let d = try? Data(contentsOf: url) {
                    return d
                }
            }
        }

        let fileURL = URL(fileURLWithPath: clean)
        let base = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        guard !base.isEmpty else { return nil }

        let candidates: [URL?] = [
            bundle.url(forResource: base, withExtension: ext.isEmpty ? "png" : ext, subdirectory: "Stickers"),
            bundle.url(forResource: base, withExtension: ext.isEmpty ? "png" : ext),
        ]
        for url in candidates.compactMap({ $0 }) {
            if let d = try? Data(contentsOf: url) {
                return d
            }
        }
        return nil
    }

    public static func image(for entry: StickerCatalogEntry) -> NSImage? {
        if let file = entry.file, let data = bundledFileData(relFile: file, bundle: .module), let img = NSImage(data: data) {
            return img
        }
        if !entry.dataURI.isEmpty {
            return image(for: entry.dataURI)
        }
        return image(for: entry.id)
    }

    public static func image(for src: String) -> NSImage? {
        let key = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }

        lock.lock()
        if let hit = imageCache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let decoded: NSImage? = {
            if let data = rawImageData(for: key) {
                return NSImage(data: data)
            }
            return nil
        }()

        if let decoded {
            lock.lock()
            if imageCache.count > 96 { imageCache.removeAll() }
            imageCache[key] = decoded
            lock.unlock()
        }
        return decoded
    }
}

// MARK: - Multi-Frame Animated GIF / WebP Decoder + CALayer CAKeyframeAnimation Renderer

/// Decoded animation frame sequence extracted via `ImageIO` (`CGImageSource`).
public struct AnimatedImageFrames: @unchecked Sendable {
    public let frames: [CGImage]
    public let delays: [Double]
    public let totalDuration: Double
    public let keyTimes: [NSNumber]

    public var isAnimated: Bool { frames.count > 1 && totalDuration > 0 }

    /// Extracts all frames and exact frame delays from animated GIF/WebP (or single-frame PNG/JPEG) data.
    public static func extract(from data: Data, maxFrames: Int = 120) -> AnimatedImageFrames? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        let step = max(1, count / max(1, maxFrames))
        var frames: [CGImage] = []
        var delays: [Double] = []
        frames.reserveCapacity(min(count, maxFrames))
        delays.reserveCapacity(min(count, maxFrames))

        var idx = 0
        while idx < count {
            if let cg = CGImageSourceCreateImageAtIndex(source, idx, nil) {
                frames.append(cg)
                let delay = frameDelay(source: source, index: idx) * Double(step)
                delays.append(delay)
            }
            idx += step
        }
        guard !frames.isEmpty else { return nil }

        let total = max(0.04, delays.reduce(0, +))
        var cursor: Double = 0
        var keyTimes: [NSNumber] = []
        keyTimes.reserveCapacity(frames.count)
        for d in delays {
            keyTimes.append(NSNumber(value: min(1.0, cursor / total)))
            cursor += d
        }
        return AnimatedImageFrames(frames: frames, delays: delays, totalDuration: total, keyTimes: keyTimes)
    }

    private static func frameDelay(source: CGImageSource, index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.08
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped >= 0.015 {
                return unclamped
            }
            if let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double, clamped >= 0.015 {
                return clamped
            }
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let unclamped = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double, unclamped >= 0.015 {
                return unclamped
            }
            if let clamped = webp[kCGImagePropertyWebPDelayTime] as? Double, clamped >= 0.015 {
                return clamped
            }
        }
        return 0.08
    }

    /// Builds a rock-solid `CAKeyframeAnimation` on `CALayer.contents` that runs smoothly even inside
    /// transparent, borderless, non-activating macOS overlay `NSPanel`s where `NSImageView.animates` can stall.
    public func makeContentsAnimation() -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.values = frames
        anim.keyTimes = keyTimes
        anim.duration = totalDuration
        anim.calculationMode = .discrete
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        return anim
    }
}

/// Hardware-accelerated `CALayer` view that plays animated GIFs/WebPs smoothly on transparent desktop panels
/// and falls back cleanly to static `CGImage` rendering for single-frame PNGs/JPEGs.
public final class AnimatedCALayerNSView: NSView {
    private var currentKey: String = ""
    private var loadTask: Task<Void, Never>?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setSource(_ src: String, contentGravity: CALayerContentsGravity = .resizeAspect) {
        layer?.contentsGravity = contentGravity
        let key = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key != currentKey else { return }
        currentKey = key
        loadTask?.cancel()

        if let localData = StickerCatalog.rawImageData(for: key) {
            applyImageData(localData)
            return
        }

        layer?.removeAnimation(forKey: "xdive.gif.frames")
        layer?.contents = nil
        loadTask = Task { [weak self] in
            guard let data = await StickerCatalog.fetchImageData(for: key) else { return }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentKey == key else { return }
                self.applyImageData(data)
            }
        }
    }

    private func applyImageData(_ data: Data) {
        guard let targetLayer = layer else { return }
        targetLayer.removeAnimation(forKey: "xdive.gif.frames")
        guard let decoded = AnimatedImageFrames.extract(from: data) else {
            if let ns = NSImage(data: data), let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                targetLayer.contents = cg
            }
            return
        }
        targetLayer.contents = decoded.frames.first
        if decoded.isAnimated {
            targetLayer.add(decoded.makeContentsAnimation(), forKey: "xdive.gif.frames")
        }
    }

    deinit {
        loadTask?.cancel()
    }
}

/// SwiftUI wrapper around `AnimatedCALayerNSView` for true multi-frame GIF & transparent PNG rendering.
public struct AnimatedMediaLayerView: NSViewRepresentable {
    public let src: String
    public var contentGravity: CALayerContentsGravity

    public init(src: String, contentGravity: CALayerContentsGravity = .resizeAspect) {
        self.src = src
        self.contentGravity = contentGravity
    }

    public func makeNSView(context: Context) -> AnimatedCALayerNSView {
        let view = AnimatedCALayerNSView(frame: .zero)
        view.setSource(src, contentGravity: contentGravity)
        return view
    }

    public func updateNSView(_ nsView: AnimatedCALayerNSView, context: Context) {
        nsView.setSource(src, contentGravity: contentGravity)
    }
}

// MARK: - Canonical PlacedItem Sticker Projection (Zero Duplicate Store)

/// Lightweight projection over a canonical `PlacedItem` (`kind == "sticker"`).
/// All persistence and live room synchronization stays owned by `placed_items_engine`.
public struct StickerPlacement: Identifiable, Equatable, Sendable {
    public static let minEdge: CGFloat = 48
    public static let maxEdge: CGFloat = 960
    public static let defaultMaxDropEdge: CGFloat = 180

    public var id: String
    public var title: String
    public var src: String
    public var layer: String
    public var madeBy: String
    public var origin: CGPoint
    public var size: CGSize
    public var rotationDegrees: Double
    public var stickerID: String?
    public var mime: String

    public init(
        id: String = "sticker-\(UUID().uuidString.prefix(8).lowercased())",
        title: String = "Sticker",
        src: String,
        layer: String = "overlay",
        madeBy: String = "actor:me",
        origin: CGPoint = CGPoint(x: 180, y: 180),
        size: CGSize = CGSize(width: 168, height: 168),
        rotationDegrees: Double = 0,
        stickerID: String? = nil,
        mime: String = "image/png"
    ) {
        self.id = id
        self.title = title
        self.src = src
        self.layer = layer
        self.madeBy = madeBy
        self.origin = CGPoint(
            x: origin.x.isFinite ? origin.x : 180,
            y: origin.y.isFinite ? origin.y : 180
        )
        self.size = Self.clampedSize(size)
        self.rotationDegrees = rotationDegrees.isFinite ? rotationDegrees : 0
        self.stickerID = stickerID
        self.mime = mime
    }

    public static let directEditableKinds: Set<String> = ["sticker", "gif", "meme", "image"]

    public init?(placedItem item: PlacedItem) {
        guard Self.directEditableKinds.contains(item.kind.lowercased()) else { return nil }
        let src = item.payload["src"]?.string
            ?? item.payload["data_uri"]?.string
            ?? item.payload["url"]?.string
            ?? ""
        guard !src.isEmpty else { return nil }
        let width = item.payload["width"]?.double ?? 168
        let height = item.payload["height"]?.double ?? 168
        let rot = item.payload["rotation_deg"]?.double ?? 0
        self.init(
            id: item.item_id,
            title: item.payload["title"]?.string ?? "Sticker",
            src: src,
            layer: item.layer,
            madeBy: item.made_by,
            origin: CGPoint(x: item.at?.x ?? 180, y: item.at?.y ?? 180),
            size: CGSize(width: width, height: height),
            rotationDegrees: rot,
            stickerID: item.payload["sticker_id"]?.string,
            mime: item.payload["mime"]?.string ?? "image/png"
        )
    }

    /// Parses a canonical board/placed item dictionary returned by daemon `GET /api/items`
    /// (covering both user-placed and agent-placed stickers, GIFs, and memes).
    public init?(daemonItem dict: [String: Any]) {
        func doubleValue(_ raw: Any?) -> Double? {
            if let d = raw as? Double { return d }
            if let i = raw as? Int { return Double(i) }
            if let n = raw as? NSNumber { return n.doubleValue }
            return nil
        }

        let kind = (dict["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard Self.directEditableKinds.contains(kind) else { return nil }

        let id = ((dict["id"] as? String) ?? (dict["item_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }

        let dataObj = (dict["data"] as? [String: Any]) ?? (dict["payload"] as? [String: Any]) ?? [:]
        let src = (dataObj["src"] as? String)
            ?? (dataObj["data_uri"] as? String)
            ?? (dataObj["url"] as? String)
            ?? (dict["src"] as? String)
            ?? (dict["url"] as? String)
            ?? ""
        guard !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let atObj = dict["at"] as? [String: Any]
        let x = doubleValue(dict["x"]) ?? doubleValue(atObj?["x"]) ?? 180
        let y = doubleValue(dict["y"]) ?? doubleValue(atObj?["y"]) ?? 180
        let width = doubleValue(dict["width"]) ?? doubleValue(dataObj["width"]) ?? 168
        let height = doubleValue(dict["height"]) ?? doubleValue(dataObj["height"]) ?? 168
        let rot = doubleValue(dict["rotation_deg"]) ?? doubleValue(dataObj["rotation_deg"]) ?? 0
        let title = (dict["title"] as? String) ?? (dataObj["title"] as? String) ?? "Sticker"
        let layer = (dict["layer_path"] as? String) ?? (dict["layer"] as? String) ?? "overlay"
        let madeBy = (dict["made_by"] as? String) ?? "actor:me"
        let stickerID = (dataObj["sticker_id"] as? String) ?? (dict["sticker_id"] as? String)
        let mime = (dataObj["mime"] as? String) ?? (kind == "gif" ? "image/gif" : "image/png")

        self.init(
            id: id,
            title: title,
            src: src,
            layer: layer,
            madeBy: madeBy,
            origin: CGPoint(x: x, y: y),
            size: CGSize(width: width, height: height),
            rotationDegrees: rot,
            stickerID: stickerID,
            mime: mime
        )
    }

    public static func clampedSize(_ size: CGSize) -> CGSize {
        let w = size.width.isFinite ? min(maxEdge, max(minEdge, size.width)) : 168
        let h = size.height.isFinite ? min(maxEdge, max(minEdge, size.height)) : 168
        return CGSize(width: w, height: h)
    }

    /// Converts back to the canonical `PlacedItem` record owned by `placed_items_engine`.
    public func toPlacedItem(space: String = "screen", placedAt: String = "") -> PlacedItem {
        var payload: [String: JSONValue] = [
            "src": .string(src),
            "title": .string(title),
            "width": .number(Double(size.width)),
            "height": .number(Double(size.height)),
            "rotation_deg": .number(rotationDegrees),
            "transparent": .bool(true),
            "mime": .string(mime),
        ]
        if let stickerID, !stickerID.isEmpty {
            payload["sticker_id"] = .string(stickerID)
        }
        return PlacedItem(
            item_id: id,
            space: space,
            kind: "sticker",
            layer: layer,
            persistence: "persistent",
            made_by: madeBy,
            at: PlacedPoint(x: Double(origin.x), y: Double(origin.y)),
            payload: payload,
            placed_at: placedAt
        )
    }

    /// Canonical control-socket `place_sticker` payload routed into `placed_items_engine`.
    public func toSocketPlacePayload(space: String = "screen") -> [String: Any] {
        var payload: [String: Any] = [
            "op": "place_sticker",
            "item_id": id,
            "space": space,
            "kind": "sticker",
            "layer": layer,
            "made_by": madeBy,
            "title": title,
            "src": src,
            "x": Double(origin.x),
            "y": Double(origin.y),
            "width": Double(size.width),
            "height": Double(size.height),
            "rotation_deg": rotationDegrees,
            "mime": mime,
            "transparent": true,
        ]
        if let stickerID, !stickerID.isEmpty {
            payload["sticker_id"] = stickerID
        }
        return payload
    }

    /// Payload passed to `ScreenLayerHostController.placeSticker(...)`.
    public func toBridgePayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "src": src,
            "title": title,
            "x": Double(origin.x),
            "y": Double(origin.y),
            "width": Double(size.width),
            "height": Double(size.height),
            "rotation_deg": rotationDegrees,
            "layer_path": layer,
            "made_by": madeBy,
        ]
        if let stickerID, !stickerID.isEmpty {
            payload["sticker_id"] = stickerID
        }
        return payload
    }
}

// MARK: - Drag-Drop & Cmd+V Clipboard Extraction

public struct ExtractedStickerAsset: Equatable, Sendable {
    public let dataURI: String
    public let title: String
    public let size: CGSize
    public let mime: String

    public init(dataURI: String, title: String, size: CGSize, mime: String) {
        self.dataURI = dataURI
        self.title = title
        self.size = size
        self.mime = mime
    }
}

public enum StickerPasteAndDropHelper {
    public static let supportedExtensions: Set<String> = ["png", "webp", "jpg", "jpeg", "gif", "svg"]
    public static let maxByteSize = 12 * 1024 * 1024

    public static func isSupportedImageExtension(_ ext: String) -> Bool {
        supportedExtensions.contains(ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased())
    }

    public static func isSupportedImageURL(_ url: URL) -> Bool {
        url.isFileURL && isSupportedImageExtension(url.pathExtension)
    }

    public static func mimeType(forExtension ext: String) -> String {
        switch ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() {
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        default: return "image/png"
        }
    }

    /// Fits an arbitrary image's natural dimensions proportionally into a clean sticker bounding box.
    public static func fittedStickerSize(
        naturalSize: CGSize,
        maxEdge: CGFloat = StickerPlacement.defaultMaxDropEdge,
        minEdge: CGFloat = StickerPlacement.minEdge
    ) -> CGSize {
        let nw = naturalSize.width.isFinite && naturalSize.width > 1 ? naturalSize.width : maxEdge
        let nh = naturalSize.height.isFinite && naturalSize.height > 1 ? naturalSize.height : maxEdge
        let longest = max(nw, nh)
        let scale = longest > maxEdge ? (maxEdge / longest) : 1.0
        var w = nw * scale
        var h = nh * scale
        if min(w, h) < minEdge {
            let up = minEdge / max(1, min(w, h))
            w = min(maxEdge, w * up)
            h = min(maxEdge, h * up)
        }
        return CGSize(width: round(w), height: round(h))
    }

    /// Extracts a transparent-preserving sticker data URI from a local `.png`/`.webp`/`.jpg`/`.gif`/`.svg` file.
    public static func extractStickerPayload(from fileURL: URL) -> ExtractedStickerAsset? {
        guard isSupportedImageURL(fileURL),
              let raw = try? Data(contentsOf: fileURL),
              !raw.isEmpty,
              raw.count <= maxByteSize else {
            return nil
        }
        let ext = fileURL.pathExtension.lowercased()
        let mime = mimeType(forExtension: ext)
        let title = fileURL.deletingPathExtension().lastPathComponent
        let natural = NSImage(data: raw)?.size ?? CGSize(width: 168, height: 168)
        let fitted = fittedStickerSize(naturalSize: natural)
        let dataURI = "data:\(mime);base64,\(raw.base64EncodedString())"
        return ExtractedStickerAsset(
            dataURI: dataURI,
            title: title.isEmpty ? "Sticker" : title,
            size: fitted,
            mime: mime
        )
    }

    /// Extracts a transparent sticker or animated GIF image from `NSPasteboard` (GIF, PNG, WebP, TIFF, or copied file URL).
    public static func extractStickerPayload(from pasteboard: NSPasteboard) -> ExtractedStickerAsset? {
        let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")
        if let gifData = pasteboard.data(forType: gifType), !gifData.isEmpty, gifData.count <= maxByteSize {
            let natural = NSImage(data: gifData)?.size ?? CGSize(width: 168, height: 168)
            return ExtractedStickerAsset(
                dataURI: "data:image/gif;base64,\(gifData.base64EncodedString())",
                title: "Pasted GIF",
                size: fittedStickerSize(naturalSize: natural),
                mime: "image/gif"
            )
        }

        if let pngData = pasteboard.data(forType: .png), !pngData.isEmpty, pngData.count <= maxByteSize {
            let natural = NSImage(data: pngData)?.size ?? CGSize(width: 168, height: 168)
            return ExtractedStickerAsset(
                dataURI: "data:image/png;base64,\(pngData.base64EncodedString())",
                title: "Pasted Sticker",
                size: fittedStickerSize(naturalSize: natural),
                mime: "image/png"
            )
        }

        let webpType = NSPasteboard.PasteboardType("org.webmproject.webp")
        if let webpData = pasteboard.data(forType: webpType), !webpData.isEmpty, webpData.count <= maxByteSize {
            let natural = NSImage(data: webpData)?.size ?? CGSize(width: 168, height: 168)
            return ExtractedStickerAsset(
                dataURI: "data:image/webp;base64,\(webpData.base64EncodedString())",
                title: "Pasted Sticker",
                size: fittedStickerSize(naturalSize: natural),
                mime: "image/webp"
            )
        }

        if let tiffData = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiffData),
           let pngData = rep.representation(using: .png, properties: [:]),
           !pngData.isEmpty,
           pngData.count <= maxByteSize {
            let natural = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            return ExtractedStickerAsset(
                dataURI: "data:image/png;base64,\(pngData.base64EncodedString())",
                title: "Pasted Sticker",
                size: fittedStickerSize(naturalSize: natural),
                mime: "image/png"
            )
        }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls where isSupportedImageURL(url) {
                if let asset = extractStickerPayload(from: url) {
                    return asset
                }
            }
        }
        return nil
    }
}

// MARK: - SwiftUI Frameless Transparent Sticker / Animated GIF View (Screen Look Tokenized)

/// Transparent, draggable, resizable, deletable sticker or animated GIF rendered over a live spatial layer.
/// Uses `AnimatedMediaLayerView` (`CAKeyframeAnimation` on `CALayer.contents`) for true multi-frame GIF playback.
public struct TransparentStickerView: View {
    public let sticker: StickerPlacement
    public var selected: Bool
    public var interactive: Bool
    /// When `false`, renders a transparent hit-test & hover-chrome shell directly over a WebView-rendered
    /// sticker so users can hover, drag-move, resize, right-click, or click `✕` without Draw Mode and
    /// without duplicating drop shadows.
    public var rendersMediaContent: Bool
    public var onSelect: (() -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?
    public var onMove: ((CGPoint) -> Void)?
    public var onMoveEnded: ((CGPoint) -> Void)?
    public var onResize: ((CGSize) -> Void)?
    public var onResizeEnded: ((CGSize) -> Void)?
    public var onDelete: (() -> Void)?
    public var onInteractionActiveChanged: ((Bool) -> Void)?

    @ViewState private var hovered = false
    @ViewState private var deleteHovered = false
    @ViewState private var dragStartOrigin: CGPoint?
    @ViewState private var resizeStartSize: CGSize?

    public init(
        sticker: StickerPlacement,
        selected: Bool = false,
        interactive: Bool = true,
        rendersMediaContent: Bool = true,
        onSelect: (() -> Void)? = nil,
        onHoverChanged: ((Bool) -> Void)? = nil,
        onMove: ((CGPoint) -> Void)? = nil,
        onMoveEnded: ((CGPoint) -> Void)? = nil,
        onResize: ((CGSize) -> Void)? = nil,
        onResizeEnded: ((CGSize) -> Void)? = nil,
        onDelete: (() -> Void)? = nil,
        onInteractionActiveChanged: ((Bool) -> Void)? = nil
    ) {
        self.sticker = sticker
        self.selected = selected
        self.interactive = interactive
        self.rendersMediaContent = rendersMediaContent
        self.onSelect = onSelect
        self.onHoverChanged = onHoverChanged
        self.onMove = onMove
        self.onMoveEnded = onMoveEnded
        self.onResize = onResize
        self.onResizeEnded = onResizeEnded
        self.onDelete = onDelete
        self.onInteractionActiveChanged = onInteractionActiveChanged
    }

    private var isAnimatedMedia: Bool {
        let lowerMime = sticker.mime.lowercased()
        let lowerSrc = sticker.src.lowercased()
        return lowerMime == "image/gif"
            || lowerMime == "image/webp"
            || lowerSrc.hasSuffix(".gif")
            || lowerSrc.hasPrefix("data:image/gif")
            || lowerSrc.hasPrefix("http://")
            || lowerSrc.hasPrefix("https://")
    }

    public var body: some View {
        let showChrome = interactive && (hovered || selected || dragStartOrigin != nil || resizeStartSize != nil)

        ZStack {
            if rendersMediaContent {
                if isAnimatedMedia {
                    AnimatedMediaLayerView(src: sticker.src, contentGravity: .resizeAspect)
                        .shadow(color: Color.black.opacity(0.22), radius: 10, y: 5)
                } else if let nsImage = StickerCatalog.image(for: sticker.src) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .shadow(color: Color.black.opacity(0.22), radius: 10, y: 5)
                } else {
                    AnimatedMediaLayerView(src: sticker.src, contentGravity: .resizeAspect)
                }
            } else {
                // Micro-alpha hit backing ensures macOS delivers hover & pointer events across the sticker frame
                // while remaining visually invisible over the underlying rendered sticker.
                Color.black.opacity(0.001)
            }
        }
        .frame(width: sticker.size.width, height: sticker.size.height)
        .background(Color.clear)
        .rotationEffect(.degrees(sticker.rotationDegrees))
        .overlay {
            if showChrome {
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .strokeBorder(
                        Theme.Palette.ink2.opacity(selected ? 0.72 : 0.42),
                        style: StrokeStyle(lineWidth: selected ? 1.5 : 1.0, dash: [5, 4])
                    )
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showChrome, let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(deleteHovered ? Color.white : Theme.Palette.ink)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(deleteHovered ? Theme.Palette.cutaway : Theme.Palette.surface)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    deleteHovered ? Theme.Palette.cutaway : Theme.Palette.glassBorder,
                                    lineWidth: 0.75
                                )
                        )
                        .shadow(color: Color.black.opacity(0.22), radius: 4, y: 2)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .onHover { deleteHovered = $0 }
                .offset(x: 8, y: -8)
                .help("Remove \(sticker.title)")
                .accessibilityLabel("Remove \(sticker.title) sticker")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showChrome, let onResize {
                Circle()
                    .fill(Theme.Palette.surface)
                    .overlay(Circle().strokeBorder(Theme.Palette.ink2, lineWidth: 1.5))
                    .frame(width: 14, height: 14)
                    .shadow(color: Color.black.opacity(0.20), radius: 3, y: 1)
                    .offset(x: 5, y: 5)
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                if resizeStartSize == nil {
                                    resizeStartSize = sticker.size
                                    onSelect?()
                                    onInteractionActiveChanged?(true)
                                }
                                if let base = resizeStartSize {
                                    let delta = max(value.translation.width, value.translation.height)
                                    let aspect = max(0.25, base.width / max(1, base.height))
                                    let nextW = base.width + delta
                                    let nextH = nextW / aspect
                                    onResize(StickerPlacement.clampedSize(CGSize(width: nextW, height: nextH)))
                                }
                            }
                            .onEnded { value in
                                if let base = resizeStartSize {
                                    let delta = max(value.translation.width, value.translation.height)
                                    let aspect = max(0.25, base.width / max(1, base.height))
                                    let nextW = base.width + delta
                                    let nextH = nextW / aspect
                                    let finalSize = StickerPlacement.clampedSize(CGSize(width: nextW, height: nextH))
                                    onResize(finalSize)
                                    onResizeEnded?(finalSize)
                                }
                                resizeStartSize = nil
                                onInteractionActiveChanged?(false)
                            }
                    )
                    .accessibilityLabel("Resize \(sticker.title) sticker")
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            guard interactive else { return }
            hovered = inside
            onHoverChanged?(inside)
        }
        .simultaneousGesture(
            TapGesture().onEnded {
                guard interactive else { return }
                onSelect?()
            }
        )
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    guard interactive, let onMove else { return }
                    if dragStartOrigin == nil {
                        dragStartOrigin = sticker.origin
                        onSelect?()
                        onInteractionActiveChanged?(true)
                    }
                    if let base = dragStartOrigin {
                        onMove(CGPoint(x: base.x + value.translation.width, y: base.y + value.translation.height))
                    }
                }
                .onEnded { value in
                    if let base = dragStartOrigin {
                        let finalOrigin = CGPoint(x: base.x + value.translation.width, y: base.y + value.translation.height)
                        onMove?(finalOrigin)
                        onMoveEnded?(finalOrigin)
                    }
                    dragStartOrigin = nil
                    onInteractionActiveChanged?(false)
                }
        )
        .contextMenu {
            if interactive, let onDelete {
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label("Remove", systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - Direct On-Screen Sticker Manipulation Without Entering Draw Mode (`StickerOverlayWindow`)

/// Pure, deterministic hit-testing & API routing contract for direct manipulation of placed stickers/memes
/// without entering Draw Mode. Empty screen areas ALWAYS remain 100% click-through (`ignoresMouseEvents = true`).
public enum StickerOverlayHitTest {
    /// Generous margin around each sticker frame so hovering onto the corner `✕` delete pill or resize handle
    /// never drops pointer capture.
    public static let defaultChromeMargin: CGFloat = 14

    /// Interactive hit rect for a placed sticker/meme in display-local top-left coordinates.
    public static func interactiveRect(
        for sticker: StickerPlacement,
        chromeMargin: CGFloat = defaultChromeMargin
    ) -> CGRect {
        let m = max(0, chromeMargin)
        return CGRect(origin: sticker.origin, size: sticker.size).insetBy(dx: -m, dy: -m)
    }

    /// Topmost placed sticker/meme hit at `pointer` (reverse array order = highest z-order first), or `nil` on empty screen.
    public static func hitStickerID(
        at pointer: CGPoint,
        stickers: [StickerPlacement],
        chromeMargin: CGFloat = defaultChromeMargin
    ) -> String? {
        guard pointer.x.isFinite, pointer.y.isFinite else { return nil }
        for sticker in stickers.reversed() {
            if interactiveRect(for: sticker, chromeMargin: chromeMargin).contains(pointer) {
                return sticker.id
            }
        }
        return nil
    }

    /// True ONLY when `StickerOverlayWindow` should capture mouse events:
    /// - Yields completely (`false`) while full Draw Mode is active.
    /// - Returns `false` whenever there are no placed stickers or the pointer is over empty desktop pixels.
    /// - Returns `true` when hovering over a placed sticker/meme (or its corner `✕`/resize chrome),
    ///   actively dragging/resizing a sticker, or holding a sticker context menu open.
    public static func shouldCaptureMouseEvents(
        pointer: CGPoint,
        stickers: [StickerPlacement],
        isDraggingOrResizing: Bool,
        isDrawModeActive: Bool,
        hasContextMenuOpen: Bool = false,
        chromeMargin: CGFloat = defaultChromeMargin
    ) -> Bool {
        if isDrawModeActive { return false }
        guard !stickers.isEmpty else { return false }
        if isDraggingOrResizing || hasContextMenuOpen { return true }
        return hitStickerID(at: pointer, stickers: stickers, chromeMargin: chromeMargin) != nil
    }

    /// Converts AppKit global screen coordinates (bottom-left origin) into display-local top-left coordinates
    /// matching `StickerPlacement.origin`.
    public static func localPointer(appKitMouseLocation: CGPoint, windowFrame: CGRect) -> CGPoint {
        CGPoint(
            x: appKitMouseLocation.x - windowFrame.minX,
            y: windowFrame.maxY - appKitMouseLocation.y
        )
    }

    /// Canonical `DELETE /api/items/:id` URL with safe percent-encoding for item IDs (including `:` and `/`).
    public static func deleteItemURL(daemonBaseURL: String, itemID: String) -> URL? {
        let trimmedBase = daemonBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty, !trimmedID.isEmpty else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = trimmedID.addingPercentEncoding(withAllowedCharacters: allowed) ?? trimmedID
        return URL(string: "\(trimmedBase)/api/items/\(encoded)")
    }
}

/// Transparent, non-activating, per-display `NSPanel` enabling direct hover, drag-move, resize,
/// corner `✕` deletion, right-click Remove, and Delete/Backspace removal on placed stickers & memes
/// WITHOUT entering Draw Mode. Empty desktop pixels remain 100% click-through at all times.
public final class StickerOverlayWindow: NSPanel {
    /// Sits directly above `ScreenLayerPanel.restingLevel` (`screenSaver - 1`) and strictly below
    /// `ScreenLayerPanel.interactiveLevel` (`screenSaver + 1`) so direct sticker chrome works at rest
    /// while full Draw Mode cleanly takes over whenever activated.
    public static let directOverlayLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue)

    public let display: DisplayGeometry
    public var allowKeyFocus: Bool = false
    public var onDeleteKey: (() -> Void)?
    public var onEscapeKey: (() -> Void)?

    public init(display d: DisplayGeometry, mainHeight: Double) {
        self.display = d
        let frame = OverlayGeometry.appKitFrame(of: d, mainHeight: mainHeight)
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = Self.directOverlayLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        acceptsMouseMovedEvents = true
        sharingType = .readOnly
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(frame, display: false)
    }

    public func applyPointerCapture(_ capture: Bool) {
        if ignoresMouseEvents == capture {
            ignoresMouseEvents = !capture
        }
        allowKeyFocus = capture
        becomesKeyOnlyIfNeeded = !capture
    }

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }

    public override var ignoresMouseEvents: Bool {
        didSet { OwnWindows.set(windowNumber, ignoresMouseEvents: ignoresMouseEvents) }
    }

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: // Backspace / Forward Delete
            onDeleteKey?()
        case 53: // Escape
            onEscapeKey?()
        default:
            super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        onEscapeKey?()
    }
}

/// Manages direct on-screen sticker/meme manipulation (`StickerOverlayWindow`) across all displays,
/// keeping empty desktop areas 100% click-through and synchronizing moves, resizes, and deletions
/// (`DELETE /api/items/:id`) with `xdive-daemon` and `ScreenLayerHostController`.
@MainActor
public final class StickerDirectOverlayController: ObservableObject {
    public typealias HTTPTransport = (_ request: URLRequest) async throws -> (Data, Int)

    public static let shared = StickerDirectOverlayController()

    @Published public var stickers: [StickerPlacement] = []
    @Published public var selectedStickerID: String?
    @Published public var hoveredStickerID: String?
    @Published public var isInteracting: Bool = false

    public var daemonBaseURL: String = "http://127.0.0.1:8765"
    public var actorID: String = "actor:me"
    public var isDrawModeActive: () -> Bool = { false }
    public var onLocalRemove: ((String) -> Void)?
    public var onLocalMove: ((String, CGPoint) -> Void)?
    public var onLocalResize: ((String, CGSize) -> Void)?

    public private(set) var windows: [StickerOverlayWindow] = []
    private let transport: HTTPTransport
    private var hitTestTimer: Timer?
    private var syncTimer: Timer?
    private var isStarted: Bool = false
    private var screenObserver: NSObjectProtocol?

    public init(
        daemonBaseURL: String = "http://127.0.0.1:8765",
        transport: HTTPTransport? = nil
    ) {
        self.daemonBaseURL = daemonBaseURL
        self.transport = transport ?? { req in
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (data, status)
        }
    }

    public func configure(
        daemonBaseURL: String,
        actorID: String? = nil,
        isDrawModeActive: (() -> Bool)? = nil,
        onLocalRemove: ((String) -> Void)? = nil,
        onLocalMove: ((String, CGPoint) -> Void)? = nil,
        onLocalResize: ((String, CGSize) -> Void)? = nil
    ) {
        self.daemonBaseURL = daemonBaseURL
        if let actorID, !actorID.isEmpty {
            self.actorID = actorID
        }
        if let isDrawModeActive {
            self.isDrawModeActive = isDrawModeActive
        }
        if let onLocalRemove {
            self.onLocalRemove = onLocalRemove
        }
        if let onLocalMove {
            self.onLocalMove = onLocalMove
        }
        if let onLocalResize {
            self.onLocalResize = onLocalResize
        }
    }

    public func start() {
        guard !isStarted else {
            Task { [weak self] in await self?.refreshFromDaemon() }
            return
        }
        isStarted = true
        rebuildWindows()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.rebuildWindows()
            }
        }

        // 30Hz lightweight pointer hit-test; stays idle & 100% click-through whenever `stickers` is empty.
        hitTestTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePointerCapture()
            }
        }
        if let hitTestTimer {
            RunLoop.main.add(hitTestTimer, forMode: .common)
        }

        // Periodic sync picks up agent-placed stickers & memes automatically without requiring Draw Mode.
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshFromDaemon()
            }
        }
        if let syncTimer {
            RunLoop.main.add(syncTimer, forMode: .common)
        }

        Task { [weak self] in
            await self?.refreshFromDaemon()
        }
    }

    public func stop() {
        isStarted = false
        hitTestTimer?.invalidate()
        hitTestTimer = nil
        syncTimer?.invalidate()
        syncTimer = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for win in windows {
            win.orderOut(nil)
            OwnWindows.set(win.windowNumber, ignoresMouseEvents: false)
        }
        windows = []
    }

    public func rebuildWindows() {
        for win in windows {
            win.orderOut(nil)
            OwnWindows.set(win.windowNumber, ignoresMouseEvents: false)
        }
        let displays = Displays.all()
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        windows = displays.map { display in
            let win = StickerOverlayWindow(display: display, mainHeight: mainH)
            win.onDeleteKey = { [weak self] in
                Task { @MainActor [weak self] in
                    _ = await self?.deleteSelectedSticker()
                }
            }
            win.onEscapeKey = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.selectedStickerID = nil
                }
            }
            let root = StickerDirectOverlaySurfaceView(controller: self, display: display)
            let hosting = NSHostingView(rootView: root)
            hosting.autoresizingMask = [.width, .height]
            hosting.frame = CGRect(origin: .zero, size: win.frame.size)
            win.contentView = hosting
            win.orderFrontRegardless()
            OwnWindows.set(win.windowNumber, ignoresMouseEvents: win.ignoresMouseEvents)
            return win
        }
    }

    public func upsertLocalSticker(_ sticker: StickerPlacement) {
        if let idx = stickers.firstIndex(where: { $0.id == sticker.id }) {
            stickers[idx] = sticker
        } else {
            stickers.append(sticker)
        }
        updatePointerCapture()
    }

    public func moveSticker(id: String, to origin: CGPoint, commitToDaemon: Bool = false) {
        guard let idx = stickers.firstIndex(where: { $0.id == id }) else { return }
        let clamped = CGPoint(
            x: origin.x.isFinite ? origin.x : stickers[idx].origin.x,
            y: origin.y.isFinite ? origin.y : stickers[idx].origin.y
        )
        stickers[idx].origin = clamped
        onLocalMove?(id, clamped)
        if commitToDaemon {
            Task { [weak self] in
                await self?.sendMoveToDaemon(id: id, origin: clamped)
            }
        }
    }

    public func resizeSticker(id: String, to size: CGSize, commitToDaemon: Bool = false) {
        guard let idx = stickers.firstIndex(where: { $0.id == id }) else { return }
        let clamped = StickerPlacement.clampedSize(size)
        stickers[idx].size = clamped
        onLocalResize?(id, clamped)
        if commitToDaemon {
            Task { [weak self] in
                await self?.sendResizeToDaemon(id: id, size: clamped)
            }
        }
    }

    /// Removes the sticker/meme locally AND sends `DELETE /api/items/:id` to `xdive-daemon`
    /// so all surfaces (overlay, WebView, remote peers) stay in sync.
    @discardableResult
    public func deleteSticker(id: String) async -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        stickers.removeAll { $0.id == trimmed }
        if selectedStickerID == trimmed { selectedStickerID = nil }
        if hoveredStickerID == trimmed { hoveredStickerID = nil }
        isInteracting = false
        onLocalRemove?(trimmed)
        updatePointerCapture()

        guard let url = StickerOverlayHitTest.deleteItemURL(daemonBaseURL: daemonBaseURL, itemID: trimmed) else {
            return false
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": trimmed, "actor": actorID])
        do {
            let (_, status) = try await transport(req)
            return (200..<300).contains(status) || status == 404
        } catch {
            return false
        }
    }

    @discardableResult
    public func deleteSelectedSticker() async -> Bool {
        guard let target = selectedStickerID ?? hoveredStickerID else { return false }
        return await deleteSticker(id: target)
    }

    /// Syncs all placed stickers/memes (including agent-placed items) from daemon `GET /api/items`.
    public func refreshFromDaemon() async {
        guard !isInteracting else { return }
        let base = daemonBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/items") else { return }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "GET"
        do {
            let (data, status) = try await transport(req)
            guard (200..<300).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawItems = json["items"] as? [[String: Any]] else {
                return
            }
            let parsed = rawItems.compactMap(StickerPlacement.init(daemonItem:))
            if !isInteracting && parsed != stickers {
                stickers = parsed
                if let sel = selectedStickerID, !parsed.contains(where: { $0.id == sel }) {
                    selectedStickerID = nil
                }
                updatePointerCapture()
            }
        } catch {
            // Daemon temporarily offline; preserve local state without disrupting user.
        }
    }

    public func sendMoveToDaemon(id: String, origin: CGPoint) async {
        let base = daemonBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/items") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "action": "move",
            "id": id,
            "x": Double(origin.x),
            "y": Double(origin.y),
            "actor": actorID,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await transport(req)
    }

    public func sendResizeToDaemon(id: String, size: CGSize) async {
        let base = daemonBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/items") else { return }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "action": "resize",
            "id": id,
            "width": Double(size.width),
            "height": Double(size.height),
            "actor": actorID,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await transport(req)
    }

    public func updatePointerCapture(appKitMouseLocation: CGPoint = NSEvent.mouseLocation) {
        if isInteracting && NSEvent.pressedMouseButtons == 0 {
            isInteracting = false
        }
        let drawActive = isDrawModeActive()
        for win in windows {
            let localPt = StickerOverlayHitTest.localPointer(
                appKitMouseLocation: appKitMouseLocation,
                windowFrame: win.frame
            )
            let capture = StickerOverlayHitTest.shouldCaptureMouseEvents(
                pointer: localPt,
                stickers: stickers,
                isDraggingOrResizing: isInteracting,
                isDrawModeActive: drawActive
            )
            win.applyPointerCapture(capture)
            if !capture && win.isKeyWindow {
                win.resignKey()
            }
        }
    }
}

private struct StickerDirectOverlaySurfaceView: View {
    @ObservedObject var controller: StickerDirectOverlayController
    let display: DisplayGeometry

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .allowsHitTesting(false)

            ForEach(controller.stickers) { sticker in
                let localOrigin = CGPoint(
                    x: sticker.origin.x - display.x,
                    y: sticker.origin.y - display.y
                )
                TransparentStickerView(
                    sticker: sticker,
                    selected: controller.selectedStickerID == sticker.id,
                    interactive: !controller.isDrawModeActive(),
                    rendersMediaContent: false,
                    onSelect: {
                        controller.selectedStickerID = sticker.id
                        if let win = controller.windows.first(where: { $0.display.id == display.id }) {
                            win.applyPointerCapture(true)
                            win.makeKey()
                        }
                    },
                    onHoverChanged: { inside in
                        if inside {
                            controller.hoveredStickerID = sticker.id
                        } else if controller.hoveredStickerID == sticker.id {
                            controller.hoveredStickerID = nil
                        }
                    },
                    onMove: { nextOrigin in
                        controller.moveSticker(id: sticker.id, to: nextOrigin, commitToDaemon: false)
                    },
                    onMoveEnded: { finalOrigin in
                        controller.moveSticker(id: sticker.id, to: finalOrigin, commitToDaemon: true)
                    },
                    onResize: { nextSize in
                        controller.resizeSticker(id: sticker.id, to: nextSize, commitToDaemon: false)
                    },
                    onResizeEnded: { finalSize in
                        controller.resizeSticker(id: sticker.id, to: finalSize, commitToDaemon: true)
                    },
                    onDelete: {
                        Task { @MainActor in
                            _ = await controller.deleteSticker(id: sticker.id)
                        }
                    },
                    onInteractionActiveChanged: { active in
                        controller.isInteracting = active
                        controller.updatePointerCapture()
                    }
                )
                .position(
                    x: localOrigin.x + sticker.size.width * 0.5,
                    y: localOrigin.y + sticker.size.height * 0.5
                )
            }
        }
        .frame(width: display.widthPt, height: display.heightPt, alignment: .topLeading)
        .background(Color.clear)
    }
}

// MARK: - 4-Tab Native Sticker / Live GIF / Viral Meme Picker (Screen Look Quality)

public enum StickerMediaPickerTab: String, CaseIterable, Identifiable, Sendable {
    case gifs = "gif"
    case memes = "meme"
    case y2k = "y2k-chrome-3d"
    case unhinged = "unhinged-meme-stickers"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gifs: return "GIFs"
        case .memes: return "Memes"
        case .y2k: return "Y2K 3D"
        case .unhinged: return "Unhinged"
        }
    }

    public var isRemoteTab: Bool {
        self == .gifs || self == .memes
    }
}

@MainActor
public final class StickerMediaPickerModel: ObservableObject {
    @Published public var selectedTab: StickerMediaPickerTab = .gifs
    @Published public var searchQuery: String = ""
    @Published public var remoteResults: [StickerSearchResult] = []
    @Published public var isLoading: Bool = false
    @Published public var errorMessage: String?

    public let daemonBaseURL: String
    private let dataLoader: (URL) async throws -> (Data, URLResponse)
    private var debounceTask: Task<Void, Never>?
    private var fetchGeneration: Int = 0

    public init(
        daemonBaseURL: String = "http://127.0.0.1:8765",
        dataLoader: @escaping (URL) async throws -> (Data, URLResponse) = { url in
            try await URLSession.shared.data(from: url)
        }
    ) {
        self.daemonBaseURL = daemonBaseURL
        self.dataLoader = dataLoader
    }

    public func selectTab(_ tab: StickerMediaPickerTab) {
        let changed = selectedTab != tab
        selectedTab = tab
        if changed {
            scheduleFetch(immediate: true, clearExisting: true)
        } else {
            scheduleFetch(immediate: true, clearExisting: false)
        }
    }

    public func scheduleFetch(immediate: Bool = false, clearExisting: Bool = true) {
        debounceTask?.cancel()
        fetchGeneration += 1
        let generation = fetchGeneration
        guard selectedTab.isRemoteTab else {
            remoteResults = []
            isLoading = false
            errorMessage = nil
            return
        }
        let tab = selectedTab
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if clearExisting {
            remoteResults = []
        }
        errorMessage = nil
        isLoading = true
        debounceTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, let self, self.fetchGeneration == generation else { return }
            await self.fetchRemote(kind: tab.rawValue, query: query, generation: generation)
        }
    }

    private func fetchRemote(kind: String, query: String, generation: Int) async {
        var comps = URLComponents(string: "\(daemonBaseURL)/api/stickers/\(query.isEmpty ? "trending" : "search")")
        var qItems: [URLQueryItem] = [
            URLQueryItem(name: "kind", value: kind),
            URLQueryItem(name: "limit", value: "24"),
        ]
        if !query.isEmpty {
            qItems.insert(URLQueryItem(name: "q", value: query), at: 0)
        }
        comps?.queryItems = qItems
        guard let url = comps?.url else {
            if fetchGeneration == generation {
                remoteResults = []
                isLoading = false
            }
            return
        }

        do {
            let (data, resp) = try await dataLoader(url)
            guard !Task.isCancelled, fetchGeneration == generation else { return }
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                remoteResults = []
                isLoading = false
                errorMessage = "Could not load live \(kind)s right now."
                return
            }
            let decoded = try JSONDecoder().decode(StickerSearchEnvelope.self, from: data)
            remoteResults = decoded.items ?? []
            errorMessage = nil
            isLoading = false
        } catch {
            if !Task.isCancelled, fetchGeneration == generation {
                remoteResults = []
                isLoading = false
                errorMessage = "Live \(kind) search unavailable."
            }
        }
    }

    public func filteredLocalEntries() -> [StickerCatalogEntry] {
        let pack = selectedTab.rawValue
        let list = StickerCatalog.entries(forPack: pack)
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        let tokens = q.split(separator: " ").map(String.init)
        return list.filter { entry in
            let hay = "\(entry.label) \(entry.slug) \((entry.tags ?? []).joined(separator: " "))".lowercased()
            return tokens.allSatisfy { hay.contains($0) }
        }
    }
}

/// Native 4-tab GIF, Meme, Y2K 3D & Unhinged Sticker picker styled with canonical Screen Look segmented control
/// (matching `SettingsSegmentedControl` in `Live share`: recessed neutral track + lifted `TactileButtonFace` thumb,
/// exact concentric radii, zero bright-red accent fill, zero unexpected synthetic click sounds).
public struct StickerGifMemePickerView: View {
    /// Canonical Screen Look segmented-control geometry matching `SettingsSegmentedControl` verbatim.
    public enum MediaPickerTabBarMetrics {
        public static let trackInset: CGFloat = 2
        public static let segmentSpacing: CGFloat = 2
        public static let trackHeight: CGFloat = 28
        public static let thumbHeight: CGFloat = 24
        public static var trackCornerRadius: CGFloat { Theme.Radius.button }
        public static var thumbCornerRadius: CGFloat {
            Theme.Radius.concentricInner(outer: trackCornerRadius, inset: trackInset)
        }
        public static let usesRedAccentFill: Bool = false
    }

    @StateObject private var model: StickerMediaPickerModel
    public let onSelectSticker: (StickerCatalogEntry) -> Void
    public let onSelectRemoteMedia: (StickerSearchResult) -> Void

    @ViewState private var hoveredTab: StickerMediaPickerTab?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    private let columns = [
        GridItem(.adaptive(minimum: 74, maximum: 92), spacing: 8),
    ]

    public init(
        daemonBaseURL: String = "http://127.0.0.1:8765",
        onSelectSticker: @escaping (StickerCatalogEntry) -> Void,
        onSelectRemoteMedia: @escaping (StickerSearchResult) -> Void
    ) {
        _model = StateObject(wrappedValue: StickerMediaPickerModel(daemonBaseURL: daemonBaseURL))
        self.onSelectSticker = onSelectSticker
        self.onSelectRemoteMedia = onSelectRemoteMedia
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let trackInset = MediaPickerTabBarMetrics.trackInset
        let trackShape = RoundedRectangle(cornerRadius: MediaPickerTabBarMetrics.trackCornerRadius, style: .continuous)
        let thumbRadius = MediaPickerTabBarMetrics.thumbCornerRadius
        let tileMediaRadius = Theme.Radius.concentricInner(outer: Theme.Radius.button, inset: 5)

        VStack(alignment: .leading, spacing: 10) {
            // Canonical Screen Look 4-tab segmented control: GIFs | Memes | Y2K 3D | Unhinged
            // Matches `Live share` (`SettingsSegmentedControl`) verbatim: recessed neutral track +
            // lifted obsidian `TactileButtonFace(primary: false)` selected thumb, zero bright-red fill.
            HStack(spacing: MediaPickerTabBarMetrics.segmentSpacing) {
                ForEach(StickerMediaPickerTab.allCases) { tab in
                    let isSelected = model.selectedTab == tab
                    let isHovered = hoveredTab == tab
                    Button {
                        withAnimation(Theme.Motion.snappy) {
                            model.selectTab(tab)
                        }
                    } label: {
                        Text(tab.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Theme.Palette.ink : Theme.Palette.ink2)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: MediaPickerTabBarMetrics.thumbHeight)
                            .background {
                                if isSelected {
                                    TactileButtonFace(primary: false, pressed: false, cornerRadius: thumbRadius)
                                } else if isHovered && isEnabled {
                                    RoundedRectangle(cornerRadius: thumbRadius, style: .continuous)
                                        .fill(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: thumbRadius, style: .continuous))
                    }
                    .buttonStyle(TactilePressStyle())
                    .onHover { over in
                        hoveredTab = over ? tab : (hoveredTab == tab ? nil : hoveredTab)
                    }
                    .accessibilityLabel("Media picker: \(tab.title)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(trackInset)
            .frame(height: MediaPickerTabBarMetrics.trackHeight)
            .background(
                trackShape.fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055))
            )
            .overlay(
                trackShape.strokeBorder(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.06), lineWidth: 0.5)
            )
            .opacity(isEnabled ? 1.0 : 0.5)
            .animation(Theme.Motion.snappy, value: model.selectedTab)

            // Live search input
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.ink3)
                TextField("Search GIFs, memes, stickers...", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.Palette.ink)
                    .onChange(of: model.searchQuery) { _, _ in
                        model.scheduleFetch(immediate: false)
                    }
                if !model.searchQuery.isEmpty {
                    Button {
                        model.searchQuery = ""
                        model.scheduleFetch(immediate: true)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.Palette.ink3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .fill(Theme.Palette.glassWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                    .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
            )

            // Content grid
            ScrollView(.vertical, showsIndicators: true) {
                if model.selectedTab.isRemoteTab {
                    if model.isLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading \(model.selectedTab == .gifs ? "animated GIFs" : "viral memes")...")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.Palette.ink3)
                        }
                        .frame(maxWidth: .infinity, minHeight: 120)
                    } else if model.remoteResults.isEmpty {
                        let q = model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                        Text(model.errorMessage ?? (q.isEmpty ? "No results." : "No results for \"\(q)\"."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.Palette.ink3)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(model.remoteResults) { item in
                                Button {
                                    onSelectRemoteMedia(item)
                                } label: {
                                    VStack(spacing: 4) {
                                        AnimatedMediaLayerView(
                                            src: item.previewURL.isEmpty ? item.url : item.previewURL,
                                            contentGravity: item.kind == "gif" ? .resizeAspectFill : .resizeAspect
                                        )
                                        .frame(height: 60)
                                        .clipShape(RoundedRectangle(cornerRadius: tileMediaRadius, style: .continuous))
                                        Text(item.title)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(Theme.Palette.ink2)
                                            .lineLimit(1)
                                    }
                                    .padding(5)
                                    .background(
                                        RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                            .fill(Theme.Palette.glassWell)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                            .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
                                    )
                                }
                                .buttonStyle(.plain)
                                .xdiveTooltip("Drop \"\(item.title)\" onto active layer")
                            }
                        }
                    }
                } else {
                    let items = model.filteredLocalEntries()
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(items) { entry in
                            Button {
                                onSelectSticker(entry)
                            } label: {
                                VStack(spacing: 4) {
                                    if let img = StickerCatalog.image(for: entry) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .interpolation(.high)
                                            .aspectRatio(contentMode: .fit)
                                            .frame(width: 54, height: 54)
                                    }
                                    Text(entry.label)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(Theme.Palette.ink2)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                        .fill(Theme.Palette.glassWell)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                        .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .xdiveTooltip("Drop \"\(entry.label)\" onto active layer")
                        }
                    }
                }
            }
            .frame(height: 236)

            Text("1-click drop onto live layer · Hover any sticker on screen to drag, resize, or click ✕ · Drag .gif/.png/.webp or ⌘V")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.Palette.ink3)
        }
        .onAppear {
            model.scheduleFetch(immediate: true)
        }
    }
}

/// Compact 1-click starter sticker bar retained for lightweight call sites.
public struct StarterStickerStrip: View {
    public let entries: [StickerCatalogEntry]
    public let onSelect: (StickerCatalogEntry) -> Void

    public init(
        entries: [StickerCatalogEntry] = StickerCatalog.entries,
        onSelect: @escaping (StickerCatalogEntry) -> Void
    ) {
        self.entries = entries
        self.onSelect = onSelect
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(entries) { entry in
                    Button {
                        onSelect(entry)
                    } label: {
                        VStack(spacing: 4) {
                            if let img = StickerCatalog.image(for: entry) {
                                Image(nsImage: img)
                                    .resizable()
                                    .interpolation(.high)
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: 42, height: 42)
                            }
                            Text(entry.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Theme.Palette.ink2)
                                .lineLimit(1)
                        }
                        .frame(width: 68, height: 66)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                .fill(Theme.Palette.glassWell)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                                .strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .xdiveTooltip("Drop \"\(entry.label)\" sticker on active layer")
                    .accessibilityLabel("Drop \(entry.label) sticker")
                }
            }
            .padding(.vertical, 2)
        }
    }
}
