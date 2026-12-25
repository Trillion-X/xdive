import AppKit
import Foundation
import SwiftUI
import XdiveCore

/// Open, DATA-driven provider & harness brand identifier wrapping a normalized string ID.
///
/// Its logo is a PNG of `ProviderLogos/*.png` (`<id>-dark.png`, `<id>-light.png` or `<id>.png`), else a mark of the logos all
/// tools share. Any name is a brand, with a logo or without: a new one needs no new code.
public struct ProviderBrand: RawRepresentable, Hashable, Sendable, Equatable, Codable, CustomStringConvertible {
    public let rawValue: String

    public var description: String { rawValue }

    // Canonical well-known provider/harness IDs (convenience constants — never a closed set).
    public static let openai = ProviderBrand("openai")
    public static let anthropic = ProviderBrand("anthropic")
    public static let gemini = ProviderBrand("gemini")
    public static let antigravity = ProviderBrand("antigravity")
    public static let opencode = ProviderBrand("opencode")
    public static let pi = ProviderBrand("pi")
    public static let hermes = ProviderBrand("hermes")
    public static let cursor = ProviderBrand("cursor")
    public static let t3Code = ProviderBrand("t3-code")
    public static let windsurf = ProviderBrand("windsurf")
    public static let aider = ProviderBrand("aider")
    public static let goose = ProviderBrand("goose")
    public static let zed = ProviderBrand("zed")
    public static let ollama = ProviderBrand("ollama")
    public static let mlx = ProviderBrand("mlx")
    public static let openrouter = ProviderBrand("openrouter")
    public static let deepseek = ProviderBrand("deepseek")
    public static let groq = ProviderBrand("groq")
    public static let local = ProviderBrand("local")
    public static let custom = ProviderBrand("custom")

    /// Dynamically discovered bundled brands from `ProviderLogos/*.png` plus `.custom`.
    /// Preserves source compatibility for callers/tests inspecting bundled brands without a closed enum.
    public static var allCases: [ProviderBrand] {
        let discovered = ProviderLogoAssets.discoveredBrandIds().map { ProviderBrand($0) }
        if discovered.isEmpty {
            return [.custom]
        }
        return discovered.contains(.custom) ? discovered : (discovered + [.custom])
    }

    public init(_ id: String) {
        let normalized = Self.normalizeSlug(id)
        self.rawValue = normalized.isEmpty ? "custom" : normalized
    }

    public init?(rawValue: String) {
        let normalized = Self.normalizeSlug(rawValue)
        guard !normalized.isEmpty else { return nil }
        self.rawValue = normalized
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Normalizes arbitrary user/config provider strings into a canonical lowercase slug.
    public static func normalizeSlug(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "" }
        var out = ""
        var prevDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    // MARK: - Data-driven metadata tables (extensible, never closing the type)

    private static let exactAliases: [String: String] = [
        "openai": "openai",
        "chatgpt": "openai",
        "chatgpt plan": "openai",
        "chatgpt-plan": "openai",
        "codex": "openai",
        "gpt": "openai",
        "anthropic": "anthropic",
        "claude": "anthropic",
        "claude-code": "anthropic",
        "claude code": "anthropic",
        "claudeagent": "anthropic",
        "claude-agent": "anthropic",
        "claude_agent": "anthropic",
        "gemini": "gemini",
        "google": "gemini",
        "google-gemini": "gemini",
        "google gemini": "gemini",
        "antigravity": "antigravity",
        "agy": "antigravity",
        "opencode": "opencode",
        "open-code": "opencode",
        "pi": "pi",
        "pi-agent": "pi",
        "hermes": "hermes",
        "cursor": "cursor",
        "cursor-agent": "cursor",
        "t3": "t3-code",
        "t3-code": "t3-code",
        "t3 code": "t3-code",
        "t3code": "t3-code",
        "xdive": "xdive",
        "x-dive": "xdive",
        "windsurf": "windsurf",
        "codeium": "windsurf",
        "aider": "aider",
        "goose": "goose",
        "zed": "zed",
        "zed-acp": "zed",
        "zed (acp)": "zed",
        "ollama": "ollama",
        "mlx": "mlx",
        "mlx-local": "mlx",
        "mlx local": "mlx",
        "apple-mlx": "mlx",
        "openrouter": "openrouter",
        "open-router": "openrouter",
        "deepseek": "deepseek",
        "groq": "groq",
        "local": "local",
        "lm-studio": "local",
        "lm studio": "local",
        "lmstudio": "local",
        "muse-glimmer-local": "local",
        "muse-glimmer": "local",
        "muse-glimmer-1.5-30b": "local",
        "on-device": "local",
        "demo": "local",
        "custom": "custom",
        "custom-mcp": "custom",
        "custom-acp": "custom",
        "custom-openai-compatible": "custom",
        "cline": "custom",
        "roo-code": "custom",
        "mastra": "custom",
    ]

    private static let tokenAliases: [(tokens: Set<String>, canonical: String)] = [
        (["antigravity", "agy"], "antigravity"),
        (["claude", "claudeagent", "anthropic", "sonnet", "opus", "haiku"], "anthropic"),
        (["openai", "chatgpt", "codex", "gpt"], "openai"),
        (["gemini", "google"], "gemini"),
        (["qwen", "qwen2", "qwen3", "qwen4", "splash"], "qwen"),
        (["opencode"], "opencode"),
        (["hermes"], "hermes"),
        (["cursor"], "cursor"),
        (["windsurf", "codeium"], "windsurf"),
        (["aider"], "aider"),
        (["goose"], "goose"),
        (["zed"], "zed"),
        (["ollama"], "ollama"),
        (["mlx"], "mlx"),
        (["openrouter"], "openrouter"),
        (["deepseek"], "deepseek"),
        (["groq"], "groq"),
        (["t3", "t3code"], "t3-code"),
        (["pi"], "pi"),
        (["lmstudio", "glimmer"], "local"),
        (["mcp", "acp", "custom", "cline", "roo", "mastra"], "custom"),
    ]

    private static let displayNames: [String: String] = [
        "openai": "OpenAI",
        "anthropic": "Claude",
        "gemini": "Gemini",
        "antigravity": "Antigravity",
        "opencode": "OpenCode",
        "pi": "Pi",
        "hermes": "Hermes",
        "cursor": "Cursor",
        "t3-code": "T3 Code",
        "xdive": "xdive",
        "windsurf": "Windsurf",
        "aider": "Aider",
        "goose": "Goose",
        "zed": "Zed",
        "ollama": "Ollama",
        "mlx": "MLX",
        "openrouter": "OpenRouter",
        "deepseek": "DeepSeek",
        "qwen": "Qwen",
        "groq": "Groq",
        "local": "Local",
        "custom": "Custom",
        "xai": "xAI",
        "vllm": "vLLM",
        "together": "Together AI",
        "fireworks": "Fireworks AI",
        "mistral": "Mistral",
    ]

    private static let templateTintedIds: Set<String> = [
        "openai", "opencode", "pi", "cursor", "windsurf", "goose", "zed",
        "ollama", "mlx", "openrouter", "groq", "local",
    ]

    private static let originalColorAppIconIds: Set<String> = [
        "t3-code", "aider", "xdive",
    ]

    /// Multi-provider container IDE/harnesses that host arbitrary AI model providers.
    /// Never allowed to override a more specific model/provider inferred from actor metadata.
    public static let hostHarnessIds: Set<String> = [
        "t3-code",
    ]

    public var isHostHarness: Bool {
        Self.hostHarnessIds.contains(rawValue)
    }

    /// Human-readable brand label (uses curated casing when known, else clean title-case of the slug).
    public var displayName: String {
        if let known = Self.displayNames[rawValue] {
            return known
        }
        let words = rawValue
            .split(separator: "-")
            .map { part -> String in
                let s = String(part)
                if s.count <= 2 && s != "by" && s != "of" && s != "to" {
                    return s.uppercased()
                }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
        return words.isEmpty ? "Custom" : words.joined(separator: " ")
    }

    /// Official bundled PNG resource stem for this brand in dark mode, or `nil` when no PNG asset exists.
    public var assetName: String? {
        assetName(isDark: true)
    }

    /// Dynamically resolves a bundled PNG resource stem for the given color scheme (`<id>-dark`,
    /// `<id>-light`, or `<id>`), returning `nil` if no matching PNG is bundled.
    public func assetName(isDark: Bool) -> String? {
        guard self != .custom, !rawValue.isEmpty else { return nil }
        let themedStem = "\(rawValue)-\(isDark ? "dark" : "light")"
        if ProviderLogoAssets.url(forAsset: themedStem) != nil {
            return themedStem
        }
        if ProviderLogoAssets.url(forAsset: rawValue) != nil {
            return rawValue
        }
        return nil
    }

    /// Monochrome vector marks rendered as tinted templates so they stay crisp on both dark and light surfaces.
    public var usesTemplateTinting: Bool {
        Self.templateTintedIds.contains(rawValue) || assetName == nil && ProviderLogoAssets.sharedMarks[rawValue]?.oneColour == true
    }

    /// Whether a real logo of it exists here.
    public var hasLogo: Bool {
        self != .custom && (assetName != nil || ProviderLogoAssets.sharedMarks[rawValue] != nil)
    }

    /// Full-bleed rounded-square app icons that must retain original colors even on tinted/selected tiles.
    public var preservesOriginalIconColors: Bool {
        Self.originalColorAppIconIds.contains(rawValue)
    }

    /// Resolves ONLY known aliases, tokens, or discovered bundled assets (used for passive inference
    /// from arbitrary `actorId`/`actorName` strings so names like `"MysteryBot"` return `nil`).
    private static func resolveKnown(_ raw: String?) -> ProviderBrand? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }

        if let canonical = exactAliases[cleaned] {
            return ProviderBrand(canonical)
        }
        let slug = normalizeSlug(cleaned)
        if let canonical = exactAliases[slug] {
            return ProviderBrand(canonical)
        }

        // Dynamic match against ANY bundled PNG stem discovered at runtime (zero code change for new PNGs).
        let discovered = ProviderLogoAssets.discoveredBrandIdSet()
        if discovered.contains(slug) {
            return ProviderBrand(slug)
        }

        let tokens = cleaned.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        let tokenSet = Set(tokens)
        for entry in tokenAliases where !tokenSet.isDisjoint(with: entry.tokens) {
            return ProviderBrand(entry.canonical)
        }
        for token in tokens where token != "local" && discovered.contains(token) {
            return ProviderBrand(token)
        }
        return nil
    }

    /// Resolves ANY provider name, harness id, model name, or CLI slug into an open `ProviderBrand`.
    /// Known aliases map to canonical slugs; unseen providers keep their normalized string ID
    /// (never collapsed into `.custom`) so newly added `byo-providers.json` entries work immediately.
    public static func resolve(_ raw: String?) -> ProviderBrand? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }

        if let known = resolveKnown(cleaned) {
            return known
        }
        let slug = normalizeSlug(cleaned)
        return slug.isEmpty ? nil : ProviderBrand(slug)
    }

    /// Infers a provider brand from an explicit provider tag (open: accepts ANY unseen provider ID),
    /// else passively from known tokens/assets in `actorId` or `actorName`.
    /// Container host harnesses (such as `t3-code`) never override a known model/provider present
    /// in `actorId` or `actorName`.
    public static func infer(actorId: String, actorName: String? = nil, explicitProvider: String? = nil) -> ProviderBrand? {
        if let explicit = resolve(explicitProvider) {
            if !explicit.isHostHarness {
                return explicit
            }
            if let fromId = resolveKnown(actorId), !fromId.isHostHarness, fromId != .custom {
                return fromId
            }
            if let fromName = resolveKnown(actorName), !fromName.isHostHarness, fromName != .custom {
                return fromName
            }
            return explicit
        }
        if let fromId = resolveKnown(actorId), !fromId.isHostHarness, fromId != .custom {
            return fromId
        }
        if let fromName = resolveKnown(actorName), !fromName.isHostHarness, fromName != .custom {
            return fromName
        }
        if let fromId = resolveKnown(actorId) { return fromId }
        if let fromName = resolveKnown(actorName) { return fromName }
        return nil
    }
}

/// Thread-safe loader for official bundled provider logo assets across `swift test`,
/// `swift run`, and packaged `xdive.app` bundles.
public enum ProviderLogoAssets {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var cache: [String: NSImage] = [:]
    private static nonisolated(unsafe) var cachedBrandIds: [String]?
    private static nonisolated(unsafe) var cachedBrandIdSet: Set<String>?

    /// Dynamically discovers all bundled brand IDs from `ProviderLogos/*.png` (or the `.png` files at the top of the
    /// bundle, where SwiftPM puts them), folding `<id>-dark.png` / `<id>-light.png` theme pairs into `<id>`.
    public static func discoveredBrandIds() -> [String] {
        lock.lock()
        if let hit = cachedBrandIds {
            lock.unlock()
            return hit
        }
        lock.unlock()

        var ids = Set<String>()
        let pictures = ["ProviderLogos", nil].lazy
            .compactMap { Bundle.xdiveClient.urls(forResourcesWithExtension: "png", subdirectory: $0) }
            .first { !$0.isEmpty }
        for url in pictures ?? [] {
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            guard !stem.isEmpty else { continue }
            if stem.hasSuffix("-dark") {
                ids.insert(String(stem.dropLast(5)))
            } else if stem.hasSuffix("-light") {
                ids.insert(String(stem.dropLast(6)))
            } else {
                ids.insert(stem)
            }
        }
        let sorted = ids.sorted()
        lock.lock()
        cachedBrandIds = sorted
        cachedBrandIdSet = ids
        lock.unlock()
        return sorted
    }

    static func discoveredBrandIdSet() -> Set<String> {
        lock.lock()
        if let hit = cachedBrandIdSet {
            lock.unlock()
            return hit
        }
        lock.unlock()
        _ = discoveredBrandIds()
        lock.lock()
        let out = cachedBrandIdSet ?? []
        lock.unlock()
        return out
    }

    /// Resolves the URL of a bundled logo PNG by stem name.
    public static func url(forAsset named: String) -> URL? {
        Bundle.xdiveClient.file("\(named).png", in: "ProviderLogos")
    }

    /// Loads and caches the real `NSImage` for a `ProviderBrand`.
    public static func image(for brand: ProviderBrand, isDark: Bool = true) -> NSImage? {
        guard let name = brand.assetName(isDark: isDark) else { return sharedMarks[brand.rawValue]?.image }
        return image(named: name)
    }

    /// The logos all tools share (`tools/screens/read-data/provider-icons.json`), for a name the app has no PNG of.
    nonisolated(unsafe) static let sharedMarks: [String: (image: NSImage, oneColour: Bool)] = {
        struct File: Decodable {
            struct Mark: Decodable { let svg: String; let mono: Bool? }
            let icons: [String: Mark]
        }
        guard let data = XdiveDataRegistry.discoverJSON(relativePath: "tools/screens/read-data/provider-icons.json"),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        return file.icons.compactMapValues { mark in
            // A size of "1em" means nothing outside a web page.
            let svg = mark.svg.replacingOccurrences(of: "=\"1em\"", with: "=\"96\"")
            guard let image = NSImage(data: Data(svg.utf8)), image.isValid else { return nil }
            return (image, mark.mono == true)
        }
    }()

    /// Loads and caches a bundled logo `NSImage` by resource stem name.
    public static func image(named: String) -> NSImage? {
        lock.lock()
        if let hit = cache[named] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        guard let url = url(forAsset: named), let img = NSImage(contentsOf: url) else {
            return nil
        }

        lock.lock()
        cache[named] = img
        lock.unlock()
        return img
    }
}

/// Where the icon of an app or a program comes from.
public enum AppIconSource: Equatable, Sendable {
    /// The app is on this computer: its own icon, as macOS knows it.
    case app(path: String)
    /// A command-line program, or an app that isn't here: its real logo.
    case logo(ProviderBrand)
    /// Nothing real exists anywhere: a plain symbol, never letters.
    case symbol
}

/// The one rule for the icon of an app or a program. Every place that shows one asks here.
///
/// An app's own icon is read once for each size, off the main thread, and kept.
public final class AppIcons: ObservableObject, @unchecked Sendable {
    public static let shared = AppIcons()

    private struct Row: Decodable {
        let id: String
        let name: String?
        let aliases: [String]?
        let category: String?
        let bundle_ids: [String]?
        let app_bundles: [String]?
    }

    /// The rows of `agent-harnesses.json` (harnesses and terminal apps), by id, else by another name they go by.
    private let rows: [String: Row] = {
        struct File: Decodable { let harnesses: [Row]?; let terminal_apps: [Row]? }
        guard let data = XdiveDataRegistry.discoverJSON(relativePath: "tools/route-model-calls/read-data/agent-harnesses.json"),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [:] }
        let all = (file.harnesses ?? []) + (file.terminal_apps ?? [])
        var byName: [String: Row] = [:]
        let names: [(Row) -> [String]] = [{ [$0.id] }, { ($0.aliases ?? []) + [$0.name].compactMap { $0 } }]
        for said in names {
            for row in all {
                for name in said(row).map(ProviderBrand.normalizeSlug) where byName[name] == nil { byName[name] = row }
            }
        }
        return byName
    }()

    private let lock = NSLock()
    private var sources: [[String?]: AppIconSource] = [:]
    private var pictures: [String: NSImage] = [:]
    private var asked: Set<String> = []
    private let reading = DispatchGroup()
    private let reader = DispatchQueue(label: "ai.xdive.app-icons", qos: .userInitiated)

    /// `name` is what a place knows the app by: a row of `agent-harnesses.json`, a bundle id, or the name of a program or a
    /// model. `maker` is whose it is, `bundleID` and `appPath` what the daemon found of it.
    public func source(of name: String, maker: String? = nil, bundleID: String? = nil, appPath: String? = nil) -> AppIconSource {
        let key = [name, maker, bundleID, appPath]
        lock.lock()
        let kept = sources[key]
        lock.unlock()
        if let kept { return kept }
        let found = find(name, maker: maker, bundleID: bundleID, appPath: appPath)
        lock.lock()
        sources[key] = found
        lock.unlock()
        return found
    }

    private func find(_ name: String, maker: String?, bundleID: String?, appPath: String?) -> AppIconSource {
        let row = rows[ProviderBrand.normalizeSlug(name)]
        // Reversed domain names, as "com.apple.Safari" or "notion.id". A model's name starts with more than letters.
        let isBundleID = name.wholeMatch(of: #/[A-Za-z]{2,}(\.[A-Za-z0-9_-]+)+/#) != nil
        // A command-line program has no app of its own: what its row names are other apps it can be opened in.
        if !(row?.category == "cli" && row?.app_bundles?.isEmpty != false) {
            if let appPath, appPath.hasSuffix(".app"), FileManager.default.fileExists(atPath: appPath) { return .app(path: appPath) }
            for id in [bundleID, isBundleID ? name : nil].compactMap({ $0 }) + (row?.bundle_ids ?? []) {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return .app(path: url.path) }
            }
        }
        // A bundle id is not a name to guess a maker from: "com.google.…" need not be Gemini.
        for said in [maker, isBundleID ? nil : name] {
            if let brand = ProviderBrand.resolve(said), brand.hasLogo { return .logo(brand) }
        }
        return .symbol
    }

    /// Whether `name` is an app or a program with an icon, not only something that sounds like a maker.
    public func isApp(_ name: String) -> Bool {
        switch source(of: name) {
        case .app: true
        case .logo: rows[ProviderBrand.normalizeSlug(name)] != nil
        case .symbol: false
        }
    }

    /// The app's own icon at `size` points, or nil while it is being read.
    public func picture(ofAppAt path: String, size: CGFloat) -> NSImage? {
        let key = "\(size) \(path)"
        lock.lock()
        defer { lock.unlock() }
        if let kept = pictures[key] { return kept }
        if asked.insert(key).inserted {
            reading.enter()
            reader.async {
                let picture = Self.read(path, size: size)
                self.lock.lock()
                self.pictures[key] = picture
                self.lock.unlock()
                DispatchQueue.main.async {
                    self.objectWillChange.send()
                    self.reading.leave()
                }
            }
        }
        return nil
    }

    /// Waits until every icon asked for has been read: for tests and still pictures.
    public func settle() async {
        await withCheckedContinuation { done in reading.notify(queue: .main) { done.resume() } }
    }

    /// The app's icon as macOS has it. Safari in the Applications folder is only a link, and a link's icon has an arrow on it.
    public static func icon(ofAppAt path: String) -> NSImage {
        NSWorkspace.shared.icon(forFile: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
    }

    /// Drawn at the very pixels it is shown at, from the icon's own drawing for that size: sharp, and nothing is left to
    /// decode on the screen.
    private static func read(_ path: String, size: CGFloat) -> NSImage {
        let icon = icon(ofAppAt: path)
        let pixels = Int((size * 2).rounded(.up))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return icon }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        bitmap.size = NSSize(width: size, height: size)
        let picture = NSImage(size: bitmap.size)
        picture.addRepresentation(bitmap)
        return picture
    }
}

/// The icon of an app, a program or a maker of models, as `AppIcons` decides it.
public struct ProviderLogoView: View {
    public let brand: ProviderBrand
    public let size: CGFloat
    public let monochrome: Bool
    public let foreground: Color?
    private let name: String
    private var maker: String?
    private var bundleID: String?
    private var appPath: String?

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var icons = AppIcons.shared

    public init(
        provider: String,
        maker: String? = nil,
        size: CGFloat = 18,
        monochrome: Bool = false,
        foreground: Color? = nil
    ) {
        self.brand = ProviderBrand.resolve(provider) ?? .custom
        self.name = provider
        self.maker = maker
        self.size = size
        self.monochrome = monochrome
        self.foreground = foreground
    }

    public init(
        brand: ProviderBrand,
        size: CGFloat = 18,
        monochrome: Bool = false,
        foreground: Color? = nil
    ) {
        self.brand = brand
        self.name = brand.rawValue
        self.size = size
        self.monochrome = monochrome
        self.foreground = foreground
    }

    /// An app of the "Open in" list, with what the daemon found of it.
    public init(harness item: InstalledHarnessItem, size: CGFloat = 18) {
        self.init(provider: item.id, maker: item.provider, size: size)
        bundleID = item.bundleId
        appPath = item.app_path
    }

    private var isDark: Bool { colorScheme == .dark }

    private static func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }

    private static let brandAccentHex: [String: (dark: UInt32, light: UInt32)] = [
        "anthropic": (0xD97757, 0xD97757),
        "gemini": (0x5B8DEF, 0x5B8DEF),
        "antigravity": (0x5C7CFA, 0x5C7CFA),
        "t3-code": (0xA855F7, 0xA855F7),
        "aider": (0x22C55E, 0x22C55E),
        "zed": (0x4B8BFF, 0x084CCF),
        "deepseek": (0x4D6BFE, 0x4D6BFE),
        "groq": (0xF55036, 0xF55036),
    ]

    private func tint(of logo: ProviderBrand) -> Color {
        if let foreground { return foreground }
        if !monochrome, let pair = Self.brandAccentHex[logo.rawValue] {
            return Self.srgb(isDark ? pair.dark : pair.light)
        }
        return isDark ? Color.white.opacity(0.94) : Self.srgb(0x18181B)
    }

    @ViewBuilder
    private func picture(of logo: ProviderBrand) -> some View {
        if let image = ProviderLogoAssets.image(for: logo, isDark: isDark) {
            let asTemplate = !logo.preservesOriginalIconColors && (logo.usesTemplateTinting || monochrome || foreground != nil)
            Image(nsImage: image)
                .renderingMode(asTemplate ? .template : .original)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(tint(of: logo))
        } else {
            Color.clear
        }
    }

    public var body: some View {
        ZStack {
            switch icons.source(of: name, maker: maker, bundleID: bundleID, appPath: appPath) {
            case .app(let path):
                if let own = icons.picture(ofAppAt: path, size: size) {
                    Image(nsImage: own).resizable().interpolation(.high)
                } else {
                    picture(of: brand)
                }
            case .logo(let logo):
                picture(of: logo)
            case .symbol:
                Image(systemName: "app.dashed")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(size * 0.08)
                    .foregroundStyle(foreground ?? Theme.Palette.ink3)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
/// Full-bleed razor-sharp circular provider badge anchored at `.bottomTrailing` of a `LivingActorAvatar`.
/// Lets the official bundled mark fill 90% of the circle with only a crisp 1pt cutout halo matching
/// `Theme.Palette.popoverGlassBacking` (zero thick border ring or wasteful inner padding).
public struct ProviderCornerBadge: View {
    public static let logoFillFraction: CGFloat = 0.90

    public let brand: ProviderBrand
    public let badgeSize: CGFloat

    public init(brand: ProviderBrand, badgeSize: CGFloat) {
        self.brand = brand
        self.badgeSize = badgeSize
    }

    public var body: some View {
        let logoSize = badgeSize * Self.logoFillFraction

        ZStack {
            Circle()
                .fill(Theme.Palette.surface)
            ProviderLogoView(brand: brand, size: logoSize)
        }
        .frame(width: badgeSize, height: badgeSize)
        .clipShape(Circle())
        .background(
            // Centered 2pt stroke behind the opaque badge circle yields an exact 1pt outer cutout halo.
            Circle()
                .stroke(Theme.Palette.popoverGlassBacking, lineWidth: 2)
        )
        .accessibilityHidden(true)
    }
}
