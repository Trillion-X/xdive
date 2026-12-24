import Foundation
import SwiftUI

/// Canonical rendering family of a style row loaded from `styles.json`
/// (`Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/read-data/styles.json`)
/// or a user-installed avatar style pack.
public enum AvatarStyleKind: Hashable, Sendable, Equatable {
    case illustratedCharacter
    case imagePack
    case globs
    case generated
    case vrm
    case custom(String)

    public init(rawKind: String) {
        let normalized = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "illustrated-character", "illustrated_character", "character", "notion":
            self = .illustratedCharacter
        case "image-pack", "image_pack", "dimensional", "dimensional-studio", "portrait-pack", "portraits", "pack", "photo-pack":
            self = .imagePack
        case "globs":
            self = .globs
        case "generated", "agent-shape", "geometric":
            self = .generated
        case "vrm", "vrm1", "3d-vrm":
            self = .vrm
        default:
            self = .custom(normalized.isEmpty ? "custom" : normalized)
        }
    }

    public var rawValue: String {
        switch self {
        case .illustratedCharacter: return "illustrated-character"
        case .imagePack: return "image-pack"
        case .globs: return "globs"
        case .generated: return "generated"
        case .vrm: return "vrm"
        case .custom(let raw): return raw
        }
    }
}

/// Raw JSON row decoded directly from `styles.json`.
public struct AvatarStyleEntry: Codable, Hashable, Identifiable, Sendable, Equatable {
    public struct Source: Codable, Hashable, Sendable, Equatable {
        public let url: String?
        public let page: String?
        public let sha256: String?
        public let bytes: Int?
    }

    public struct Licence: Codable, Hashable, Sendable, Equatable {
        public let name: String?
        public let url: String?
        public let creditLine: String?

        enum CodingKeys: String, CodingKey {
            case name
            case url
            case creditLine = "credit_line"
        }
    }

    public let id: String
    public let name: String
    public let kind: String
    public let table: String?
    public let engine: String?
    public let svgDir: String?
    public let packDir: String?
    public let avatars: [String]?
    public let blinkOverlay: String?
    public let defaultGlob: String?
    public let defaultEmotion: String?
    public let emotions: [String]?
    public let source: Source?
    public let licence: Licence?
    public let subtitle: String?
    public let description: String?

    public var parsedKind: AvatarStyleKind {
        AvatarStyleKind(rawKind: kind)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case table
        case engine
        case svgDir = "svg_dir"
        case packDir = "pack_dir"
        case avatars
        case blinkOverlay = "blink_overlay"
        case defaultGlob = "default_glob"
        case defaultEmotion = "default_emotion"
        case emotions
        case source
        case licence
        case subtitle
        case description
    }

    public init(
        id: String,
        name: String,
        kind: String,
        table: String? = nil,
        engine: String? = nil,
        svgDir: String? = nil,
        packDir: String? = nil,
        avatars: [String]? = nil,
        blinkOverlay: String? = nil,
        defaultGlob: String? = nil,
        defaultEmotion: String? = nil,
        emotions: [String]? = nil,
        source: Source? = nil,
        licence: Licence? = nil,
        subtitle: String? = nil,
        description: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.table = table
        self.engine = engine
        self.svgDir = svgDir
        self.packDir = packDir
        self.avatars = avatars
        self.blinkOverlay = blinkOverlay
        self.defaultGlob = defaultGlob
        self.defaultEmotion = defaultEmotion
        self.emotions = emotions
        self.source = source
        self.licence = licence
        self.subtitle = subtitle
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = (try? c.decode(String.self, forKey: .name)) ?? id.capitalized
        self.kind = (try? c.decode(String.self, forKey: .kind)) ?? "image-pack"
        self.table = try? c.decode(String.self, forKey: .table)
        self.engine = try? c.decode(String.self, forKey: .engine)
        self.svgDir = try? c.decode(String.self, forKey: .svgDir)
        self.packDir = try? c.decode(String.self, forKey: .packDir)
        self.avatars = try? c.decode([String].self, forKey: .avatars)
        // Accept either `"blink_overlay": "eye-blink-overlay.json"` or an inline JSON object (handled during pack load).
        self.blinkOverlay = try? c.decode(String.self, forKey: .blinkOverlay)
        self.defaultGlob = try? c.decode(String.self, forKey: .defaultGlob)
        self.defaultEmotion = try? c.decode(String.self, forKey: .defaultEmotion)
        self.emotions = try? c.decode([String].self, forKey: .emotions)
        self.source = try? c.decode(Source.self, forKey: .source)
        self.licence = try? c.decode(Licence.self, forKey: .licence)
        self.subtitle = try? c.decode(String.self, forKey: .subtitle)
        self.description = try? c.decode(String.self, forKey: .description)
    }
}

/// First-class DATA-driven avatar style definition surfaced in Settings and rendered across `xdive`.
public struct AvatarStyleDefinition: Hashable, Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: AvatarStyleKind
    public let title: String
    public let subtitle: String
    public let creditLine: String?
    public let variantIds: [String]
    public let defaultEmotion: String
    public let isStageStreamed: Bool
    /// Resolved directory holding `avatars/*.png` (and optional `eye-blink-overlay.json`) for `.imagePack` styles.
    public let packDirectoryURL: URL?
    /// Resolved absolute file URLs for portrait PNG/JPG/WebP assets inside an `.imagePack` style.
    public let packAvatarURLs: [URL]
    /// Resolved URL to `eye-blink-overlay.json` (if present) for live eyelid blinking over portrait packs.
    public let blinkOverlayURL: URL?
    /// True when auto-discovered from `~/.xdive/avatar-styles/<slug>/`.
    public let isUserCustomPack: Bool

    public var preference: AvatarStylePreference {
        AvatarStylePreference(rawValue: id)
    }

    public func matches(_ preference: AvatarStylePreference) -> Bool {
        let target = preference.canonicalId
        return id == target || variantIds.contains(target)
    }

    public init(
        id: String,
        kind: AvatarStyleKind,
        title: String,
        subtitle: String,
        creditLine: String? = nil,
        variantIds: [String] = [],
        defaultEmotion: String = "neutral",
        isStageStreamed: Bool = false,
        packDirectoryURL: URL? = nil,
        packAvatarURLs: [URL] = [],
        blinkOverlayURL: URL? = nil,
        isUserCustomPack: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.creditLine = creditLine
        self.variantIds = variantIds
        self.defaultEmotion = defaultEmotion
        self.isStageStreamed = isStageStreamed
        self.packDirectoryURL = packDirectoryURL
        self.packAvatarURLs = packAvatarURLs
        self.blinkOverlayURL = blinkOverlayURL
        self.isUserCustomPack = isUserCustomPack
    }
}

/// DATA-driven user avatar style preference backed by `AvatarStyleRegistry` (never a hardcoded 2-case enum).
/// Preserves legacy `"notion"` persistence compatibility by mapping it cleanly to `"illustrated-character"`.
public struct AvatarStylePreference: RawRepresentable, Hashable, Identifiable, Sendable, Equatable, Codable {
    public let rawValue: String

    public var id: String { rawValue }
    public var canonicalId: String { Self.normalize(rawValue) }

    /// Storage key persisted in `UserDefaults`.
    public static let storageKey = "xdive.avatarStyle"

    // Canonical built-in & bundled DATA style IDs
    public static let illustratedCharacter = AvatarStylePreference(rawValue: "illustrated-character")
    /// Legacy alias preserved for existing call sites and saved preferences (`"notion"` -> `"illustrated-character"`).
    public static let notion = illustratedCharacter
    public static let dimensionalStudio = AvatarStylePreference(rawValue: "dimensional-studio")
    public static let globs = AvatarStylePreference(rawValue: "globs")
    public static let agentShape = AvatarStylePreference(rawValue: "agent-shape")
    public static let vrm = AvatarStylePreference(rawValue: "vrm")

    /// Dynamic list of all registered style preferences loaded from `AvatarStyleRegistry.shared`.
    public static var allCases: [AvatarStylePreference] {
        AvatarStyleRegistry.shared.styles.map(\.preference)
    }

    public init(rawValue: String) {
        self.rawValue = Self.normalize(rawValue)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.rawValue = Self.normalize(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "notion" || trimmed == "illustrated_character" {
            return "illustrated-character"
        }
        return trimmed
    }

    public var definition: AvatarStyleDefinition {
        AvatarStyleRegistry.shared.definition(for: self)
    }

    public var title: String { definition.title }
    public var subtitle: String { definition.subtitle }

    public static func load(
        from defaults: UserDefaults = AvatarStyleStore.defaults,
        registry: AvatarStyleRegistry = .shared
    ) -> AvatarStylePreference {
        guard let raw = defaults.string(forKey: storageKey) else {
            return .illustratedCharacter
        }
        let parsed = AvatarStylePreference(rawValue: raw)
        if let matched = registry.matchingDefinition(for: parsed) {
            return matched.preference
        }
        // Accept custom pack IDs even before a custom pack is reloaded, falling back only if blank.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .illustratedCharacter : parsed
    }

    public func save(to defaults: UserDefaults = AvatarStyleStore.defaults) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

/// Canonical DATA-driven registry loaded from bundled `Resources/AvatarStyles/styles.json`
/// (synced from `Trillion-X/tool-registry/tools/show-an-ai-as-a-living-face/read-data/styles.json`),
/// bundled portrait packs (`AvatarPacks/<slug>/`), plus auto-discovered user custom packs in
/// `~/.xdive/avatar-styles/<slug>/` (`style.json` + `avatars/*.png`) and legacy `styles.json`.
public final class AvatarStyleRegistry: @unchecked Sendable {
    public static let shared = AvatarStyleRegistry()

    public static let builtInIllustratedCharacter = AvatarStyleDefinition(
        id: "illustrated-character",
        kind: .illustratedCharacter,
        title: "Characters",
        subtitle: "Hand-drawn ink portraits",
        creditLine: "Illustrated Character, original work of Trillion-X",
        variantIds: ["notion", "illustrated-character"],
        defaultEmotion: "neutral",
        isStageStreamed: false
    )

    private static let supportedImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp"]

    private let lock = NSLock()
    private let bundle: Bundle?
    private let userCustomPackURL: URL?
    public let userCustomPacksDirectoryURL: URL?
    private let isStaticEntrySnapshot: Bool

    private var _rawEntries: [AvatarStyleEntry]
    private var _styles: [AvatarStyleDefinition]
    private var _vrmEntries: [AvatarStyleEntry]

    /// Raw rows decoded from `styles.json` (plus any user-installed pack entries).
    public var rawEntries: [AvatarStyleEntry] {
        lock.lock()
        defer { lock.unlock() }
        return _rawEntries
    }

    /// Unified first-class styles surfaced in the single Avatar Styles picker.
    public var styles: [AvatarStyleDefinition] {
        lock.lock()
        defer { lock.unlock() }
        return _styles
    }

    /// All VRM model rows decoded from `styles.json` (`seed-san`, `vrm1-constraint-twist`, etc.).
    public var vrmEntries: [AvatarStyleEntry] {
        lock.lock()
        defer { lock.unlock() }
        return _vrmEntries
    }

    public convenience init(
        bundle: Bundle? = nil,
        userCustomPackURL: URL? = AvatarStyleRegistry.defaultUserCustomPackURL,
        userCustomPacksDirectoryURL: URL? = AvatarStyleRegistry.defaultUserCustomPacksDirectoryURL
    ) {
        let snapshot = Self.loadAll(
            bundle: bundle,
            userCustomPackURL: userCustomPackURL,
            userCustomPacksDirectoryURL: userCustomPacksDirectoryURL
        )
        self.init(
            bundle: bundle,
            userCustomPackURL: userCustomPackURL,
            userCustomPacksDirectoryURL: userCustomPacksDirectoryURL,
            isStaticEntrySnapshot: false,
            rawEntries: snapshot.rawEntries,
            styles: snapshot.styles
        )
    }

    public convenience init(jsonData: Data) throws {
        let decoded = try JSONDecoder().decode([AvatarStyleEntry].self, from: jsonData)
        self.init(entries: decoded)
    }

    public init(entries: [AvatarStyleEntry]) {
        self.bundle = nil
        self.userCustomPackURL = nil
        self.userCustomPacksDirectoryURL = nil
        self.isStaticEntrySnapshot = true
        self._rawEntries = entries
        self._vrmEntries = entries.filter { $0.parsedKind == .vrm }
        self._styles = Self.buildUnifiedDefinitions(from: entries, bundle: nil, discoveredUserPacks: [])
    }

    private init(
        bundle: Bundle?,
        userCustomPackURL: URL?,
        userCustomPacksDirectoryURL: URL?,
        isStaticEntrySnapshot: Bool,
        rawEntries: [AvatarStyleEntry],
        styles: [AvatarStyleDefinition]
    ) {
        self.bundle = bundle
        self.userCustomPackURL = userCustomPackURL
        self.userCustomPacksDirectoryURL = userCustomPacksDirectoryURL
        self.isStaticEntrySnapshot = isStaticEntrySnapshot
        self._rawEntries = rawEntries
        self._vrmEntries = rawEntries.filter { $0.parsedKind == .vrm }
        self._styles = styles
    }

    /// Re-scans bundled `styles.json` and `~/.xdive/avatar-styles/<slug>/` live so newly dropped
    /// user avatar packs appear immediately with zero recompile or restart.
    @discardableResult
    public func reload() -> [AvatarStyleDefinition] {
        guard !isStaticEntrySnapshot else { return styles }
        let snapshot = Self.loadAll(
            bundle: bundle,
            userCustomPackURL: userCustomPackURL,
            userCustomPacksDirectoryURL: userCustomPacksDirectoryURL
        )
        lock.lock()
        _rawEntries = snapshot.rawEntries
        _vrmEntries = snapshot.rawEntries.filter { $0.parsedKind == .vrm }
        _styles = snapshot.styles
        let updated = _styles
        lock.unlock()
        return updated
    }

    public static var defaultUserCustomPacksDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".xdive/avatar-styles", isDirectory: true)
    }

    public static var defaultUserCustomPackURL: URL {
        defaultUserCustomPacksDirectoryURL
            .appendingPathComponent("styles.json")
    }

    private struct LoadedSnapshot {
        let rawEntries: [AvatarStyleEntry]
        let styles: [AvatarStyleDefinition]
    }

    private static func loadAll(
        bundle: Bundle?,
        userCustomPackURL: URL?,
        userCustomPacksDirectoryURL: URL?
    ) -> LoadedSnapshot {
        var loadedEntries: [AvatarStyleEntry] = []
        if let data = Self.loadBundledStylesJSON(from: bundle),
           let decoded = try? JSONDecoder().decode([AvatarStyleEntry].self, from: data) {
            loadedEntries.append(contentsOf: decoded)
        }
        if let customURL = userCustomPackURL,
           FileManager.default.fileExists(atPath: customURL.path),
           let customData = try? Data(contentsOf: customURL),
           let customDecoded = try? JSONDecoder().decode([AvatarStyleEntry].self, from: customData) {
            let existingIds = Set(loadedEntries.map { $0.id.lowercased() })
            for entry in customDecoded where !existingIds.contains(entry.id.lowercased()) {
                loadedEntries.append(entry)
            }
        }

        let discoveredPacks = discoverUserPacks(in: userCustomPacksDirectoryURL)
        let existingIds = Set(loadedEntries.map { $0.id.lowercased() })
        for pack in discoveredPacks where !existingIds.contains(pack.entry.id.lowercased()) {
            loadedEntries.append(pack.entry)
        }

        let unified = buildUnifiedDefinitions(
            from: loadedEntries,
            bundle: bundle,
            discoveredUserPacks: discoveredPacks.map(\.definition)
        )
        return LoadedSnapshot(rawEntries: loadedEntries, styles: unified)
    }

    public static func loadBundledStylesJSON(from bundle: Bundle? = nil) -> Data? {
        let bundles: [Bundle] = bundle.map { [$0] } ?? ProviderLogoAssets.candidateBundles
        for resolved in bundles {
            let candidates: [URL?] = [
                resolved.url(forResource: "styles", withExtension: "json", subdirectory: "AvatarStyles"),
                resolved.url(forResource: "styles", withExtension: "json"),
            ]
            for url in candidates.compactMap({ $0 }) {
                if let data = try? Data(contentsOf: url) {
                    return data
                }
            }
        }
        return nil
    }

    /// Resolves a bundled image pack directory (`AvatarPacks/<slug>/`) from SwiftPM resources.
    public static func resolveBundledPackDirectory(slug: String, from bundle: Bundle? = nil) -> URL? {
        let safeSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !safeSlug.isEmpty else { return nil }
        let fm = FileManager.default
        let bundles: [Bundle] = bundle.map { [$0] } ?? ProviderLogoAssets.candidateBundles
        for resolved in bundles {
            if let base = resolved.resourceURL {
                let candidate = base.appendingPathComponent("AvatarPacks/\(safeSlug)", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return candidate
                }
            }
        }
        return nil
    }

    private struct DiscoveredUserPack {
        let entry: AvatarStyleEntry
        let definition: AvatarStyleDefinition
    }

    private struct UserPackStyleManifest: Decodable {
        let id: String?
        let name: String?
        let description: String?
        let subtitle: String?
        let kind: String?
        let avatars: [String]?
        let blinkOverlay: String?
        let defaultEmotion: String?
        let licence: AvatarStyleEntry.Licence?

        enum CodingKeys: String, CodingKey {
            case id, name, description, subtitle, kind, avatars, licence
            case blinkOverlay = "blink_overlay"
            case defaultEmotion = "default_emotion"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try? c.decode(String.self, forKey: .id)
            self.name = try? c.decode(String.self, forKey: .name)
            self.description = try? c.decode(String.self, forKey: .description)
            self.subtitle = try? c.decode(String.self, forKey: .subtitle)
            self.kind = try? c.decode(String.self, forKey: .kind)
            self.avatars = try? c.decode([String].self, forKey: .avatars)
            self.blinkOverlay = try? c.decode(String.self, forKey: .blinkOverlay)
            self.defaultEmotion = try? c.decode(String.self, forKey: .defaultEmotion)
            self.licence = try? c.decode(AvatarStyleEntry.Licence.self, forKey: .licence)
        }
    }

    /// Auto-discovers any custom user avatar pack directory at `~/.xdive/avatar-styles/<slug>/`
    /// containing `style.json` + `avatars/*.png` (or direct portrait PNGs).
    private static func discoverUserPacks(in directoryURL: URL?) -> [DiscoveredUserPack] {
        guard let directoryURL else { return [] }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let children = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var packs: [DiscoveredUserPack] = []
        for folder in children.sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
            let values = try? folder.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let slug = folder.lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !slug.isEmpty else { continue }

            let manifestURL = folder.appendingPathComponent("style.json")
            let manifest: UserPackStyleManifest? = {
                guard fm.fileExists(atPath: manifestURL.path),
                      let data = try? Data(contentsOf: manifestURL) else { return nil }
                return try? JSONDecoder().decode(UserPackStyleManifest.self, from: data)
            }()

            let resolvedImages = resolvePackAvatarURLs(in: folder, declaredAvatars: manifest?.avatars)
            guard !resolvedImages.isEmpty else { continue }

            let resolvedId = (manifest?.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? slug
            let fallbackTitle = slug
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .map { $0.capitalized }
                .joined(separator: " ")
            let resolvedTitle = (manifest?.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
            let resolvedSubtitle = [manifest?.subtitle, manifest?.description]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
                ?? "\(resolvedImages.count) custom portrait\(resolvedImages.count == 1 ? "" : "s")"
            let blinkURL = resolveBlinkOverlayURL(in: folder, declaredPath: manifest?.blinkOverlay)

            let relativeAvatars = resolvedImages.map { url in
                url.path.replacingOccurrences(of: folder.path + "/", with: "")
            }

            let entry = AvatarStyleEntry(
                id: resolvedId,
                name: resolvedTitle,
                kind: manifest?.kind ?? "image-pack",
                packDir: folder.path,
                avatars: relativeAvatars,
                blinkOverlay: blinkURL?.lastPathComponent,
                defaultEmotion: manifest?.defaultEmotion ?? "neutral",
                licence: manifest?.licence,
                subtitle: resolvedSubtitle,
                description: manifest?.description
            )
            let definition = AvatarStyleDefinition(
                id: resolvedId,
                kind: .imagePack,
                title: resolvedTitle,
                subtitle: resolvedSubtitle,
                creditLine: manifest?.licence?.creditLine,
                variantIds: Array(Set([resolvedId, slug])),
                defaultEmotion: manifest?.defaultEmotion ?? "neutral",
                isStageStreamed: false,
                packDirectoryURL: folder,
                packAvatarURLs: resolvedImages,
                blinkOverlayURL: blinkURL,
                isUserCustomPack: true
            )
            packs.append(DiscoveredUserPack(entry: entry, definition: definition))
        }
        return packs
    }

    /// Resolves portrait image URLs inside a pack directory, preferring declared order in `style.json`
    /// and falling back to scanning `avatars/` (or pack root) for PNG/JPG/WebP files.
    public static func resolvePackAvatarURLs(in packDirectory: URL, declaredAvatars: [String]?) -> [URL] {
        let fm = FileManager.default
        var ordered: [URL] = []
        var seenPaths = Set<String>()

        func appendIfValidImage(_ candidate: URL) {
            let ext = candidate.pathExtension.lowercased()
            guard supportedImageExtensions.contains(ext) else { return }
            let standardized = candidate.standardizedFileURL
            guard !seenPaths.contains(standardized.path),
                  fm.fileExists(atPath: standardized.path) else { return }
            seenPaths.insert(standardized.path)
            ordered.append(standardized)
        }

        if let declaredAvatars {
            for rel in declaredAvatars {
                let cleaned = rel.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty, !cleaned.contains("..") else { continue }
                let direct = packDirectory.appendingPathComponent(cleaned)
                if fm.fileExists(atPath: direct.path) {
                    appendIfValidImage(direct)
                } else {
                    let underAvatars = packDirectory.appendingPathComponent("avatars").appendingPathComponent(cleaned)
                    appendIfValidImage(underAvatars)
                }
            }
        }

        let avatarsSubdir = packDirectory.appendingPathComponent("avatars", isDirectory: true)
        let scanDirs: [URL] = fm.fileExists(atPath: avatarsSubdir.path)
            ? [avatarsSubdir]
            : [packDirectory]

        for dir in scanDirs {
            if let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for file in files.sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
                    appendIfValidImage(file)
                }
            }
        }

        return ordered
    }

    private static func resolveBlinkOverlayURL(in packDirectory: URL, declaredPath: String?) -> URL? {
        let fm = FileManager.default
        if let declared = declaredPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !declared.isEmpty, !declared.contains("..") {
            let url = packDirectory.appendingPathComponent(declared)
            if fm.fileExists(atPath: url.path) {
                return url
            }
        }
        let defaultOverlay = packDirectory.appendingPathComponent("eye-blink-overlay.json")
        if fm.fileExists(atPath: defaultOverlay.path) {
            return defaultOverlay
        }
        return nil
    }

    /// Resolves a matching style definition, or nil if unknown.
    public func matchingDefinition(for preference: AvatarStylePreference) -> AvatarStyleDefinition? {
        let current = styles
        if let direct = current.first(where: { $0.matches(preference) }) {
            return direct
        }
        return nil
    }

    /// Resolves a style definition, falling back cleanly to `illustrated-character` if unrecognized.
    public func definition(for preference: AvatarStylePreference) -> AvatarStyleDefinition {
        matchingDefinition(for: preference) ?? styles.first ?? Self.builtInIllustratedCharacter
    }

    /// Builds ONE unified, ordered, zero-splintering list of styles from `styles.json` + bundled/user packs:
    /// 1. Built-in `illustrated-character` (Characters) unless already supplied in `styles.json`
    /// 2. Bundled `dimensional-studio` (Dimensional — 24 studio 3D portraits + eye-blink overlay) when present
    /// 3. `globs` (Globs)
    /// 4. `agent-shape` (Geometric)
    /// 5. `vrm` (3D VRM — grouping `seed-san`, `vrm1-constraint-twist`, and any added VRM rows)
    /// 6. Any additional custom style rows or auto-discovered `~/.xdive/avatar-styles/<slug>/` packs — automatically!
    private static func buildUnifiedDefinitions(
        from entries: [AvatarStyleEntry],
        bundle: Bundle?,
        discoveredUserPacks: [AvatarStyleDefinition]
    ) -> [AvatarStyleDefinition] {
        var result: [AvatarStyleDefinition] = []
        var seenIds = Set<String>()
        let userPacksById = Dictionary(uniqueKeysWithValues: discoveredUserPacks.map { ($0.id.lowercased(), $0) })

        func appendIfNew(_ def: AvatarStyleDefinition) {
            guard !seenIds.contains(def.id) else { return }
            seenIds.insert(def.id)
            result.append(def)
        }

        func makeImagePackDefinition(from entry: AvatarStyleEntry) -> AvatarStyleDefinition {
            let normalizedId = entry.id.lowercased()
            if let userPack = userPacksById[normalizedId] {
                return userPack
            }
            let packDir = resolveBundledPackDirectory(slug: normalizedId, from: bundle)
            let avatarURLs = packDir.map { resolvePackAvatarURLs(in: $0, declaredAvatars: entry.avatars) } ?? []
            let blinkURL = packDir.flatMap { resolveBlinkOverlayURL(in: $0, declaredPath: entry.blinkOverlay) }
            let defaultSubtitle = avatarURLs.isEmpty
                ? "Studio 3D portraits"
                : "\(avatarURLs.count) studio 3D portraits"
            let subtitleText = [entry.subtitle, entry.description]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
                ?? defaultSubtitle
            var variants = [normalizedId]
            if normalizedId == "dimensional-studio" {
                variants.append("dimensional")
            }
            return AvatarStyleDefinition(
                id: normalizedId,
                kind: .imagePack,
                title: entry.name.isEmpty ? normalizedId.capitalized : entry.name,
                subtitle: subtitleText,
                creditLine: entry.licence?.creditLine,
                variantIds: Array(Set(variants)),
                defaultEmotion: entry.defaultEmotion ?? "neutral",
                isStageStreamed: false,
                packDirectoryURL: packDir,
                packAvatarURLs: avatarURLs,
                blinkOverlayURL: blinkURL,
                isUserCustomPack: false
            )
        }

        // 1. Characters (illustrated-character)
        if let explicitChar = entries.first(where: { $0.parsedKind == .illustratedCharacter }) {
            appendIfNew(AvatarStyleDefinition(
                id: "illustrated-character",
                kind: .illustratedCharacter,
                title: explicitChar.name.isEmpty ? "Characters" : explicitChar.name,
                subtitle: explicitChar.subtitle ?? "Hand-drawn ink portraits",
                creditLine: explicitChar.licence?.creditLine,
                variantIds: Array(Set(["illustrated-character", "notion", explicitChar.id.lowercased()])),
                defaultEmotion: explicitChar.defaultEmotion ?? "neutral",
                isStageStreamed: false
            ))
        } else {
            appendIfNew(builtInIllustratedCharacter)
        }

        // 2. Dimensional (`dimensional-studio` bundled 24-character pack from styles.json)
        if let dimensional = entries.first(where: { $0.id.lowercased() == "dimensional-studio" }) {
            appendIfNew(makeImagePackDefinition(from: dimensional))
        }

        // 3. Globs (from styles.json)
        if let globs = entries.first(where: { $0.parsedKind == .globs }) {
            appendIfNew(AvatarStyleDefinition(
                id: globs.id.lowercased(),
                kind: .globs,
                title: globs.name.isEmpty ? "Globs" : globs.name,
                subtitle: globs.subtitle ?? "Expressive soft blobs",
                creditLine: globs.licence?.creditLine,
                variantIds: [globs.id.lowercased()],
                defaultEmotion: globs.defaultEmotion ?? "neutral",
                isStageStreamed: false
            ))
        }

        // 4. Geometric Shapes (`agent-shape` from styles.json)
        if let generated = entries.first(where: { $0.parsedKind == .generated }) {
            appendIfNew(AvatarStyleDefinition(
                id: generated.id.lowercased(),
                kind: .generated,
                title: "Geometric",
                subtitle: generated.subtitle ?? "Procedural living shapes",
                creditLine: generated.licence?.creditLine,
                variantIds: [generated.id.lowercased(), "generated", "geometric"],
                defaultEmotion: generated.defaultEmotion ?? "relaxed",
                isStageStreamed: false
            ))
        }

        // 5. 3D VRM (`seed-san`, `vrm1-constraint-twist`, plus any additional VRM rows in styles.json)
        let vrmRows = entries.filter { $0.parsedKind == .vrm }
        if !vrmRows.isEmpty {
            let vrmIds = vrmRows.map { $0.id.lowercased() }
            let previewNames = vrmRows.prefix(2).map(\.name).joined(separator: " & ")
            let subtitleText = vrmRows.count == 1
                ? "\(vrmRows[0].name) · 3D stage"
                : "3D humanoid stage (\(vrmRows.count))"
            appendIfNew(AvatarStyleDefinition(
                id: "vrm",
                kind: .vrm,
                title: "3D VRM",
                subtitle: subtitleText,
                creditLine: vrmRows.compactMap { $0.licence?.creditLine }.joined(separator: " · ").isEmpty
                    ? previewNames
                    : vrmRows.compactMap { $0.licence?.creditLine }.joined(separator: " · "),
                variantIds: ["vrm"] + vrmIds,
                defaultEmotion: vrmRows.first?.defaultEmotion ?? "relaxed",
                isStageStreamed: true
            ))
        }

        // 6. Extensible custom rows & auto-discovered `~/.xdive/avatar-styles/<slug>/` packs!
        for entry in entries {
            let normalizedId = entry.id.lowercased()
            let parsedKind = entry.parsedKind
            if parsedKind == .illustratedCharacter || parsedKind == .globs || parsedKind == .generated || parsedKind == .vrm {
                if parsedKind == .vrm || seenIds.contains(normalizedId) {
                    continue
                }
            }
            if seenIds.contains(normalizedId) {
                continue
            }
            if parsedKind == .imagePack || userPacksById[normalizedId] != nil {
                appendIfNew(makeImagePackDefinition(from: entry))
                continue
            }
            let displaySubtitle = entry.subtitle
                ?? entry.description
                ?? entry.licence?.creditLine
                ?? "Custom \(entry.kind) style"
            appendIfNew(AvatarStyleDefinition(
                id: normalizedId,
                kind: parsedKind,
                title: entry.name.isEmpty ? normalizedId.capitalized : entry.name,
                subtitle: displaySubtitle,
                creditLine: entry.licence?.creditLine,
                variantIds: [normalizedId],
                defaultEmotion: entry.defaultEmotion ?? "neutral",
                isStageStreamed: false
            ))
        }

        // Ensure any remaining auto-discovered user packs appear even if not mirrored in entries
        for pack in discoveredUserPacks {
            appendIfNew(pack)
        }

        return result
    }
}

/// Reactive preference store so switching avatar styles in Settings updates every live
/// `LivingActorAvatar` and `ActorIdentityStack` instantaneously across the entire app,
/// and dropping new custom packs into `~/.xdive/avatar-styles/<slug>/` surfaces them live.
public final class AvatarStyleStore: ObservableObject {
    public static let shared = AvatarStyleStore(defaults: .standard, registry: .shared)

    private var instanceDefaults: UserDefaults
    public let registry: AvatarStyleRegistry
    public static var defaults: UserDefaults { shared.instanceDefaults }

    private var directoryWatcherSource: DispatchSourceFileSystemObject?
    private var watchedDirectoryFD: CInt = -1

    @Published public var style: AvatarStylePreference {
        didSet {
            guard style != oldValue else { return }
            style.save(to: instanceDefaults)
        }
    }

    @Published public private(set) var availableStyles: [AvatarStyleDefinition]

    public init(defaults: UserDefaults = .standard, registry: AvatarStyleRegistry = .shared) {
        self.instanceDefaults = defaults
        self.registry = registry
        self.availableStyles = registry.styles
        self.style = AvatarStylePreference.load(from: defaults, registry: registry)
        startWatchingUserPacksDirectoryIfPresent()
    }

    deinit {
        stopWatchingUserPacksDirectory()
    }

    /// Redirects persistence of the shared store to an isolated `UserDefaults` suite (used by `--shot`).
    public static func setDefaults(_ store: UserDefaults) {
        shared.instanceDefaults = store
        shared.reloadFromDefaults()
    }

    public func reloadFromDefaults() {
        let loaded = AvatarStylePreference.load(from: instanceDefaults, registry: registry)
        if style != loaded {
            style = loaded
        }
    }

    /// Re-scans `~/.xdive/avatar-styles/<slug>/` and updates `availableStyles` immediately with zero recompile.
    /// It looks at every file there, so call it off the main thread.
    public func refreshAvailableStyles() {
        ImagePackAvatarCache.shared.forgetChangedFiles()
        let refreshed = registry.reload()
        let apply = { [weak self] in
            guard let self else { return }
            if self.availableStyles != refreshed {
                self.availableStyles = refreshed
            }
            self.startWatchingUserPacksDirectoryIfPresent()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func startWatchingUserPacksDirectoryIfPresent() {
        guard directoryWatcherSource == nil,
              let dirURL = registry.userCustomPacksDirectoryURL,
              FileManager.default.fileExists(atPath: dirURL.path) else {
            return
        }
        let fd = open(dirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            self?.refreshAvailableStyles()
        }
        source.setCancelHandler {
            close(fd)
        }
        watchedDirectoryFD = fd
        directoryWatcherSource = source
        source.resume()
    }

    private func stopWatchingUserPacksDirectory() {
        directoryWatcherSource?.cancel()
        directoryWatcherSource = nil
        watchedDirectoryFD = -1
    }
}
