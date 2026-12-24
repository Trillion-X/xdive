import AppKit
import Foundation
import SwiftUI

/// Open, DATA-driven provider & harness brand identifier wrapping a normalized string ID.
///
/// Resolves bundled PNG assets dynamically from `ProviderLogos/*.png` (supporting `<id>-dark.png`,
/// `<id>-light.png`, and `<id>.png`) and renders a clean deterministic monogram badge for ANY
/// unseen provider added to `byo-providers.json` — zero closed enum and zero Swift code changes
/// required when new providers appear.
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

    /// 1–2 uppercase character monogram used for the clean fallback badge on unseen providers.
    public var monogram: String {
        let parts = displayName
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
            .filter { !$0.isEmpty }
        if parts.count >= 2 {
            let a = parts[0].prefix(1).uppercased()
            let b = parts[1].prefix(1).uppercased()
            return a + b
        }
        if let first = parts.first {
            if first.count >= 2 {
                return String(first.prefix(2)).uppercased()
            }
            return first.uppercased()
        }
        return "?"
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
        Self.templateTintedIds.contains(rawValue)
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
    private static let bundleName = "xdive_XdiveClient.bundle"
    private static let lock = NSLock()
    private static nonisolated(unsafe) var cache: [String: NSImage] = [:]
    private static nonisolated(unsafe) var cachedBrandIds: [String]?
    private static nonisolated(unsafe) var cachedBrandIdSet: Set<String>?

    private final class BundleToken {}

    /// Candidate resource bundles searched in priority order:
    /// 1. `xdive.app/Contents/Resources/xdive_XdiveClient.bundle`
    /// 2. Sibling `xdive_XdiveClient.bundle` next to executable / test bundle
    /// 3. SwiftPM `Bundle.module`
    /// 4. `Bundle.main` fallback
    ///
    /// They are found once: every logo that is drawn asks for them.
    static let candidateBundles: [Bundle] = {
        var urls: [URL] = []
        if let res = Bundle.main.resourceURL {
            urls.append(res.appendingPathComponent(bundleName))
        }
        urls.append(Bundle.main.bundleURL.appendingPathComponent(bundleName))
        let classBundle = Bundle(for: BundleToken.self)
        if let res = classBundle.resourceURL {
            urls.append(res.appendingPathComponent(bundleName))
        }
        urls.append(classBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName))

        var out: [Bundle] = []
        var seen = Set<String>()
        for url in urls {
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted, let bundle = Bundle(url: url) {
                out.append(bundle)
            }
        }
        #if DEBUG
        let modulePath = Bundle.module.bundleURL.standardizedFileURL.path
        if seen.insert(modulePath).inserted {
            out.append(Bundle.module)
        }
        #endif
        let mainPath = Bundle.main.bundleURL.standardizedFileURL.path
        if seen.insert(mainPath).inserted {
            out.append(Bundle.main)
        }
        return out
    }()

    /// Dynamically discovers all bundled brand IDs from `ProviderLogos/*.png` (or flattened `.png`
    /// resources inside `xdive_XdiveClient.bundle`), folding `<id>-dark.png` / `<id>-light.png`
    /// theme pairs into `<id>`.
    public static func discoveredBrandIds() -> [String] {
        lock.lock()
        if let hit = cachedBrandIds {
            lock.unlock()
            return hit
        }
        lock.unlock()

        var ids = Set<String>()
        for bundle in candidateBundles {
            let subURLs = bundle.urls(forResourcesWithExtension: "png", subdirectory: "ProviderLogos") ?? []
            let rootURLs: [URL] = {
                guard subURLs.isEmpty else { return [] }
                // Only scan flattened root PNGs in the XdiveClient resource bundle (never arbitrary app icons in Bundle.main).
                let path = bundle.bundleURL.lastPathComponent
                guard path == bundleName || path.contains("XdiveClient") else { return [] }
                return bundle.urls(forResourcesWithExtension: "png", subdirectory: nil) ?? []
            }()
            for url in (subURLs + rootURLs) {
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
            if !ids.isEmpty { break }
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
        for bundle in candidateBundles {
            if let url = bundle.url(forResource: named, withExtension: "png", subdirectory: "ProviderLogos") {
                return url
            }
            if let url = bundle.url(forResource: named, withExtension: "png") {
                return url
            }
        }
        return nil
    }

    /// Loads and caches the real bundled `NSImage` for a `ProviderBrand`.
    public static func image(for brand: ProviderBrand, isDark: Bool = true) -> NSImage? {
        guard let name = brand.assetName(isDark: isDark) else { return nil }
        return image(named: name)
    }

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

/// Renders official bundled brand logos for all AI providers and local agent harnesses, plus a clean
/// deterministic monogram badge for ANY unseen provider from `byo-providers.json` with no bundled PNG.
public struct ProviderLogoView: View {
    public let brand: ProviderBrand
    public let size: CGFloat
    public let monochrome: Bool
    public let foreground: Color?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        provider: String,
        size: CGFloat = 18,
        monochrome: Bool = false,
        foreground: Color? = nil
    ) {
        self.brand = ProviderBrand.resolve(provider) ?? .custom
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
        self.size = size
        self.monochrome = monochrome
        self.foreground = foreground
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
        "custom": (0xA1A1AA, 0x52525B),
    ]

    private static let fallbackBadgePalette: [(dark: UInt32, light: UInt32)] = [
        (0x3B82F6, 0x2563EB), // cobalt
        (0x10B981, 0x059669), // emerald
        (0xF59E0B, 0xD97706), // amber
        (0xEC4899, 0xDB2777), // rose
        (0x8B5CF6, 0x7C3AED), // violet
        (0x06B6D4, 0x0891B2), // cyan
        (0xEF4444, 0xDC2626), // crimson
        (0x6366F1, 0x4F46E5), // indigo
    ]

    private var resolvedTintColor: Color {
        if let foreground { return foreground }
        if monochrome { return isDark ? Color.white.opacity(0.92) : Self.srgb(0x18181B) }
        if let pair = Self.brandAccentHex[brand.rawValue] {
            return Self.srgb(isDark ? pair.dark : pair.light)
        }
        if brand.usesTemplateTinting {
            return isDark ? Color.white.opacity(0.94) : Self.srgb(0x18181B)
        }
        let h = LivingCharacterTraits.fnv1a32(brand.rawValue)
        let pair = Self.fallbackBadgePalette[Int(h % UInt32(Self.fallbackBadgePalette.count))]
        return Self.srgb(isDark ? pair.dark : pair.light)
    }

    public var body: some View {
        ZStack {
            if let nsImage = ProviderLogoAssets.image(for: brand, isDark: isDark) {
                let renderAsTemplate = !brand.preservesOriginalIconColors
                    && (brand.usesTemplateTinting || monochrome || foreground != nil)
                if renderAsTemplate {
                    Image(nsImage: nsImage)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: .fit)
                        .foregroundStyle(resolvedTintColor)
                } else {
                    Image(nsImage: nsImage)
                        .renderingMode(.original)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: .fit)
                }
            } else if brand == .custom {
                Image(systemName: "puzzlepiece.extension.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(size * 0.12)
                    .foregroundStyle(resolvedTintColor)
            } else {
                // Clean deterministic monogram badge for ANY unseen provider (zero code change needed).
                let badgeColor = resolvedTintColor
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .fill(badgeColor.opacity(isDark ? 0.24 : 0.16))
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(badgeColor.opacity(isDark ? 0.55 : 0.42), lineWidth: max(0.75, size * 0.05))
                    Text(brand.monogram)
                        .font(.system(size: max(6.5, size * (brand.monogram.count > 1 ? 0.42 : 0.50)), weight: .bold, design: .rounded))
                        .foregroundStyle(badgeColor)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                }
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
