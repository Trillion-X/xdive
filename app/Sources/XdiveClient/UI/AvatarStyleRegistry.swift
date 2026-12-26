import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XdiveCore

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
        public let madeBy: String?
        public let made: String?
        /// Whether people may send these pictures to one another.
        public let mayPassOn: Bool?

        enum CodingKeys: String, CodingKey {
            case name
            case url
            case creditLine = "credit_line"
            case madeBy = "made_by"
            case made
            case mayPassOn = "may_pass_on"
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

/// A set's pictures by their lowercase names, made once when the set is read, and what each face that was drawn turned
/// out to be, so that a moving face only looks itself up. It says nothing the set's own folder and files don't, so
/// comparing two sets never walks it.
public final class AvatarPictures: Hashable, @unchecked Sendable {
    let byName: [String: URL]
    private let lock = NSLock()
    private var faces: [String: ResolvedImagePackAvatar] = [:]

    init(_ files: [URL]) {
        byName = Dictionary(files.map { ($0.deletingPathExtension().lastPathComponent.lowercased(), $0) },
                            uniquingKeysWith: { first, _ in first })
    }

    func face(_ actorId: String, or workOut: () -> ResolvedImagePackAvatar?) -> ResolvedImagePackAvatar? {
        if let known = lock.withLock({ faces[actorId] }) { return known }
        let found = workOut()
        lock.withLock { faces[actorId] = found }
        return found
    }

    public static func == (_: AvatarPictures, _: AvatarPictures) -> Bool { true }
    public func hash(into _: inout Hasher) {}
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
    /// The same pictures, found by name.
    let pictures: AvatarPictures
    /// Resolved URL to `eye-blink-overlay.json` (if present) for live eyelid blinking over portrait packs.
    public let blinkOverlayURL: URL?
    /// True when auto-discovered from `~/.xdive/avatar-styles/<slug>/`.
    public let isUserCustomPack: Bool
    /// The set draws every emoji: its own pictures, and the system's for the rest.
    public let everyEmoji: Bool
    /// How much of the circle a picture takes.
    public let pictureScale: CGFloat
    /// Its `style.json` says that people may send these pictures to one another.
    public let mayPassOn: Bool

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
        isUserCustomPack: Bool = false,
        everyEmoji: Bool = false,
        pictureScale: CGFloat = 1.04,
        mayPassOn: Bool = false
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
        self.pictures = AvatarPictures(packAvatarURLs)
        self.blinkOverlayURL = blinkOverlayURL
        self.isUserCustomPack = isUserCustomPack
        self.everyEmoji = everyEmoji
        self.pictureScale = pictureScale
        self.mayPassOn = mayPassOn
    }
}

/// One of the styles in `AvatarStyleRegistry` (never a hardcoded 2-case enum).
/// Preserves legacy `"notion"` persistence compatibility by mapping it cleanly to `"illustrated-character"`.
public struct AvatarStylePreference: RawRepresentable, Hashable, Identifiable, Sendable, Equatable, Codable {
    public let rawValue: String

    public var id: String { rawValue }
    public var canonicalId: String { Self.normalize(rawValue) }

    /// Where the one family for everybody is kept. Nothing there: everybody's character comes from any family.
    public static let storageKey = "xdive.avatarFamily"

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
        // What was saved for the one set of pictures there used to be.
        if trimmed == "dimensional" { return "dimensional-studio" }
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
    ) -> AvatarStylePreference? {
        guard let raw = defaults.string(forKey: storageKey) else { return nil }
        let parsed = AvatarStylePreference(rawValue: raw)
        if let matched = registry.matchingDefinition(for: parsed) {
            return matched.preference
        }
        // Accept custom pack IDs even before a custom pack is reloaded, falling back only if blank.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .illustratedCharacter : parsed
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
        self._styles = Self.buildUnifiedDefinitions(from: entries, shippedPacks: [], userPacks: [])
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

        let discoveredPacks = discoverPacks(in: userCustomPacksDirectoryURL, own: true)
        let existingIds = Set(loadedEntries.map { $0.id.lowercased() })
        for pack in discoveredPacks where !existingIds.contains(pack.entry.id.lowercased()) {
            loadedEntries.append(pack.entry)
        }

        let unified = buildUnifiedDefinitions(
            from: loadedEntries,
            shippedPacks: discoverPacks(in: bundledPacksDirectoryURL(in: bundle), own: false).map(\.definition),
            userPacks: discoveredPacks.map(\.definition)
        )
        return LoadedSnapshot(rawEntries: loadedEntries, styles: unified)
    }

    public static func loadBundledStylesJSON(from bundle: Bundle? = nil) -> Data? {
        (bundle ?? .xdiveClient).file("styles.json", in: "AvatarStyles").flatMap { try? Data(contentsOf: $0) }
    }

    /// Where the sets that ship with the app are (`AvatarPacks/`), one folder each with its `style.json`.
    public static func bundledPacksDirectoryURL(in bundle: Bundle? = nil) -> URL? {
        let folder = (bundle ?? .xdiveClient).resourceURL?.appendingPathComponent("AvatarPacks", isDirectory: true)
        return folder.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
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
        let everyEmoji: Bool?
        let pictureScale: Double?

        enum CodingKeys: String, CodingKey {
            case id, name, description, subtitle, kind, avatars, licence
            case everyEmoji = "every_emoji"
            case pictureScale = "picture_scale"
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
            self.everyEmoji = try? c.decode(Bool.self, forKey: .everyEmoji)
            self.pictureScale = try? c.decode(Double.self, forKey: .pictureScale)
        }
    }

    /// Every set in a folder of sets: a folder with `style.json` and `avatars/*`, or with pictures alone. The app's own
    /// (`AvatarPacks/`) and the person's (`~/.xdive/avatar-styles/`, where `own` is true) are read the same way.
    private static func discoverPacks(in directoryURL: URL?, own: Bool) -> [DiscoveredUserPack] {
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
                isUserCustomPack: own,
                everyEmoji: manifest?.everyEmoji == true,
                pictureScale: manifest?.pictureScale.map { CGFloat($0) } ?? 1.04,
                mayPassOn: manifest?.licence?.mayPassOn == true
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

    /// Builds the one ordered list of styles:
    /// 1. the hand-drawn `illustrated-character` everybody starts with,
    /// 2. every set of pictures that ships with the app, by its folder's name (the person's own of the same name replaces it),
    /// 3. `globs`, `agent-shape` and the `vrm` rows of `styles.json`,
    /// 4. any other row, and the person's own sets.
    private static func buildUnifiedDefinitions(
        from entries: [AvatarStyleEntry],
        shippedPacks: [AvatarStyleDefinition],
        userPacks: [AvatarStyleDefinition]
    ) -> [AvatarStyleDefinition] {
        var result: [AvatarStyleDefinition] = []
        var seenIds = Set<String>()
        let userPacksById = Dictionary(userPacks.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

        func appendIfNew(_ def: AvatarStyleDefinition) {
            guard !seenIds.contains(def.id) else { return }
            seenIds.insert(def.id)
            result.append(def)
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

        // 2. The sets of pictures.
        shippedPacks.forEach { appendIfNew(userPacksById[$0.id.lowercased()] ?? $0) }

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

        // 6. Any other row, then the person's own sets.
        for entry in entries where entry.parsedKind != .vrm {
            let normalizedId = entry.id.lowercased()
            appendIfNew(userPacksById[normalizedId] ?? AvatarStyleDefinition(
                id: normalizedId,
                kind: entry.parsedKind,
                title: entry.name.isEmpty ? normalizedId.capitalized : entry.name,
                subtitle: entry.subtitle ?? entry.description ?? entry.licence?.creditLine ?? "Custom \(entry.kind) style",
                creditLine: entry.licence?.creditLine,
                variantIds: [normalizedId],
                defaultEmotion: entry.defaultEmotion ?? "neutral",
                isStageStreamed: false
            ))
        }
        userPacks.forEach(appendIfNew)

        return result
    }
}

/// The picture one AI has: a set and one picture in it, written "set/name". `identities.rs` keeps it with who the AI is.
public struct AvatarCharacter: Hashable, Sendable {
    public let set: String
    public let name: String

    public init(set: String, name: String) {
        self.set = set
        self.name = name
    }

    public init?(_ text: String?) {
        guard let parts = text?.split(separator: "/"), parts.count == 2 else { return nil }
        self.init(set: String(parts[0]), name: String(parts[1]))
    }

    public var text: String { "\(set)/\(name)" }
    public var style: AvatarStylePreference { AvatarStylePreference(rawValue: set) }
}

/// A family of characters is a list of names, and an AI can have any of any list.
struct Family {
    let id: String
    let names: [String]

    /// Everybody's characters come from these. The emoji are mostly things, bare shapes have no eyes and the 3D figures need a
    /// stage of their own, so those are only there to choose.
    static func all(of styles: [AvatarStyleDefinition]) -> [Family] {
        styles.compactMap { style in
            switch style.kind {
            case .imagePack where !style.everyEmoji: Family(id: style.id, names: style.packAvatarURLs.map { $0.deletingPathExtension().lastPathComponent })
            // Drawn by a number, as many as look different.
            case .illustratedCharacter, .globs: Family(id: style.id, names: numbers(in: style))
            default: nil
            }
        }
        .filter { !$0.names.isEmpty }
    }

    static func numbers(in style: AvatarStyleDefinition) -> [String] {
        var looks = Set<String>()
        return (1 ... 48).map(String.init).filter { looks.insert(AvatarStyleStore.look(of: $0, in: style)).inserted }
    }

    /// A character for somebody: from a family that few of the others have, and one that none of them has. Without the others it is
    /// always the same.
    static func pick(for key: String, of families: [Family], besides others: [AvatarCharacter]) -> AvatarCharacter? {
        func order(_ words: String) -> UInt32 { LivingCharacterTraits.fnv1a32("\(words) \(key)") }
        let count = Dictionary(grouping: others, by: \.set).mapValues(\.count), taken = Set(others.map(\.name))
        let ranked = families.map { (family: $0, count: count[$0.id] ?? 0, order: order($0.id)) }
        guard let family = ranked.min(by: { ($0.count, $0.order) < ($1.count, $1.order) })?.family else { return nil }
        let start = Int(order("one") % UInt32(family.names.count)), names = family.names[start...] + family.names[..<start]
        return (names.first { !taken.contains($0) } ?? names.first).map { AvatarCharacter(set: family.id, name: $0) }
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

    /// One family for everybody without a character of their own. Nil, as everybody starts: each has one from any family.
    @Published public var style: AvatarStylePreference? {
        didSet {
            guard style != oldValue else { return }
            instanceDefaults.set(style?.rawValue, forKey: AvatarStylePreference.storageKey)
            giveAnew()
        }
    }

    @Published public private(set) var availableStyles: [AvatarStyleDefinition] {
        didSet {
            families = Family.all(of: availableStyles)
            if style == nil { giveAnew() }
        }
    }

    /// The pictures AIs have, under every name a view may draw one by. Every face watches this store.
    @Published public private(set) var characters: [String: AvatarCharacter] = [:]
    /// The picture under the pointer in the panel, shown on that AI until the pointer moves on.
    @Published private var tryingOn: [String: AvatarCharacter] = [:]
    /// Sends a choice to whoever keeps who each AI is; no words take it back. Without it a face can't be changed here.
    public var keepCharacter: ((ActorSeen, String) -> Void)?
    /// Asks the person for a picture file of their own.
    public var askForPicture: @MainActor (@escaping (URL) -> Void) -> Void = askThePersonForAPicture
    /// Sends a picture, or an emoji, to whomever the person picks.
    public var passOn: @MainActor (Any) -> Void = showTheMacsShareMenu

    public init(defaults: UserDefaults = .standard, registry: AvatarStyleRegistry = .shared) {
        self.instanceDefaults = defaults
        self.registry = registry
        self.availableStyles = registry.styles
        families = Family.all(of: registry.styles)
        self.style = AvatarStylePreference.load(from: defaults, registry: registry)
        readFaces()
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
        readFaces()
    }

    /// Re-scans `~/.xdive/avatar-styles/<slug>/` and updates `availableStyles` immediately with zero recompile.
    /// It looks at every file there, so call it off the main thread.
    public func refreshAvailableStyles() {
        let isAnyNew = ImagePackAvatarCache.shared.forgetChangedFiles()
        let refreshed = registry.reload()
        let apply = { [weak self] in
            guard let self else { return }
            if self.availableStyles != refreshed {
                self.availableStyles = refreshed
            } else if isAnyNew {
                self.objectWillChange.send()  // the same files, with other pictures in them
            }
            self.startWatchingUserPacksDirectoryIfPresent()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    // MARK: One AI's own picture

    /// Views draw an AI by its row's id, its lasting key or its name.
    private static func ids(of actor: ActorSeen) -> [String] {
        [actor.id, actor.canonicalKey].compactMap { $0?.lowercased() }
    }

    private static func names(of actor: ActorSeen) -> [String] {
        [actor.name, ActiveActors.shortName(for: actor.name)].map { $0.lowercased() }
    }

    /// Takes each row's picture from the list, and gives a face to whoever is new.
    public func know(_ actors: [ActorSeen]) {
        here = actors
        let known = Self.under(characters, actors) { AvatarCharacter($0.character) }
        if known != characters { characters = known }
        let keys = actors.map(\.lastingKey), all = giving(keys)
        if all.count > own.count { keep(all, of: keys) }
        let drawn = Self.under(faces, actors) { all[$0.lastingKey] }
        if drawn != faces { (faces, given) = (drawn, [:]) }
    }

    /// One more, or one of them anew.
    public func know(_ actor: ActorSeen) { know(here.filter { $0.id != actor.id } + [actor]) }

    /// What every name a view may use stands for. A name that two rows share for different things names neither.
    private static func under<T: Hashable>(_ before: [String: T], _ actors: [ActorSeen], _ thing: (ActorSeen) -> T?) -> [String: T] {
        var known = before
        var byName: [String: Set<T?>] = [:]
        for actor in actors {
            ids(of: actor).forEach { known[$0] = thing(actor) }
            names(of: actor).forEach { byName[$0, default: []].insert(thing(actor)) }
        }
        for (name, things) in byName { known[name] = things.count == 1 ? things.first ?? nil : nil }
        return known
    }

    // MARK: One face for each AI

    /// The face of each AI, under every name a view may draw one by: its lasting key, with its character behind it
    /// ("#flat-cool-animals/fox"), or in one family "#v3" when somebody here already looked like that. It is the same in the menu,
    /// at its cursor and in the bell, after it connects anew and tomorrow.
    @Published private var faces: [String: String] = [:]
    /// The faces of everybody who was ever here, oldest first, and the same by lasting key. Each style has its own: two that
    /// differ in one can be alike in another.
    private var met: [String] = []
    private var own: [String: String] = [:]
    private var here: [ActorSeen] = []
    private static let facesKey = "xdive.faces", mostFaces = 500, anyFamily = "any-family"

    /// The face to draw for whatever name a view has.
    public func face(for actorId: String) -> String { faces[actorId.lowercased()] ?? own[actorId] ?? actorId }

    /// The face each of these has, or would get, by row.
    public func faces(of actors: [ActorSeen]) -> [String: String] {
        let keys = actors.map(\.lastingKey), all = giving(keys)
        return Dictionary(zip(actors, keys).map { ($0.id, all[$1] ?? $1) }, uniquingKeysWith: { first, _ in first })
    }

    /// Where the key ends and what it was given begins. "Codex #2" is a name and nothing was given to it.
    private static func mark(in face: String) -> String.Index? {
        face.indices.last { at in
            guard face[at] == "#" else { return false }
            let given = face[face.index(after: at)...]
            return given.first == "v" && Int(given.dropFirst()) != nil || AvatarCharacter(String(given)) != nil
        }
    }

    private static func key(ofFace face: String) -> String { mark(in: face).map { String(face[..<$0]) } ?? face }

    private static func character(ofFace face: String) -> AvatarCharacter? {
        mark(in: face).flatMap { AvatarCharacter(String(face[face.index(after: $0)...])) }
    }

    /// Everybody's faces, with one for each of these who has none: unlike those of the others here, while there are enough.
    private func giving(_ keys: [String]) -> [String: String] {
        var all = own
        guard keys.contains(where: { all[$0] == nil }) else { return all }
        guard let style = style.map(registry.definition(for:)) else {
            var worn = keys.compactMap { characters[$0.lowercased()] ?? all[$0].flatMap(Self.character(ofFace:)) }
            for key in keys where all[key] == nil {
                guard let one = Family.pick(for: key, of: families, besides: worn) else { break }
                all[key] = "\(key)#\(one.text)"
                worn.append(one)
            }
            return all
        }
        var looks = Set(keys.compactMap { all[$0] }.map { Self.look(of: $0, in: style) })
        for key in keys where all[key] == nil {
            let face = (0 ... 48).lazy.map { $0 == 0 ? key : "\(key)#v\($0)" }.first { !looks.contains(Self.look(of: $0, in: style)) } ?? key
            all[key] = face
            looks.insert(Self.look(of: face, in: style))
        }
        return all
    }

    /// What tells two faces of a style apart at a glance.
    fileprivate static func look(of face: String, in style: AvatarStyleDefinition) -> String {
        switch style.kind {
        case .imagePack: return ImagePackAvatarRenderer.resolve(actorId: face, definition: style)?.characterId ?? face
        case .vrm: return "\(VrmActorTraits.forActor(face).paletteIndex)"
        case .globs: return "\(GlobCharacterTraits.forActor(face).kind)"
        case .generated:
            let one = GeometricActorTraits.forActor(face)
            return one.shape.id + " " + one.colour.id
        case .illustratedCharacter, .custom:
            let one = LivingCharacterTraits.forActor(face)
            return "\(one.backdrop) \(one.topper)"
        }
    }

    private func keep(_ all: [String: String], of keys: [String]) {
        var new = Set<String>()
        met += keys.filter { own[$0] == nil && new.insert($0).inserted }.compactMap { all[$0] }
        // Whoever came first and isn't here is forgotten first.
        var extra = met.count - Self.mostFaces
        if extra > 0 {
            let present = Set(keys)
            met.removeAll { face in
                guard extra > 0, !present.contains(Self.key(ofFace: face)) else { return false }
                extra -= 1
                return true
            }
        }
        own = Dictionary(met.map { (Self.key(ofFace: $0), $0) }, uniquingKeysWith: { first, _ in first })
        var kept = instanceDefaults.dictionary(forKey: Self.facesKey) ?? [:]
        kept[style?.canonicalId ?? Self.anyFamily] = met
        instanceDefaults.set(kept, forKey: Self.facesKey)
    }

    private func readFaces() {
        met = instanceDefaults.dictionary(forKey: Self.facesKey)?[style?.canonicalId ?? Self.anyFamily] as? [String] ?? []
        // Whose family is gone gets another.
        if style == nil { met.removeAll { face in !families.contains { $0.id == Self.character(ofFace: face)?.set } } }
        own = Dictionary(met.map { (Self.key(ofFace: $0), $0) }, uniquingKeysWith: { first, _ in first })
        (faces, given) = ([:], [:])
    }

    private func giveAnew() {
        readFaces()
        know(here)
    }

    /// The one place where the name a view draws an AI by becomes that AI's set and picture. `nil`: the one family for everybody.
    public func character(for actorId: String) -> AvatarCharacter? {
        if !tryingOn.isEmpty, let tried = tryingOn[Self.key(ofFace: actorId).lowercased()] { return tried }
        return worn(by: actorId)
    }

    /// The same without what is only tried on now: the one somebody chose, or else the one it was given.
    public func worn(by actorId: String) -> AvatarCharacter? {
        if !characters.isEmpty, let chosen = characters[Self.key(ofFace: actorId).lowercased()], registry.matchingDefinition(for: chosen.style) != nil { return chosen }
        guard style == nil else { return nil }
        if let known = given[actorId] { return known }
        // Somebody nobody here knows has one too, always the same.
        let one = Self.character(ofFace: face(for: actorId)) ?? Family.pick(for: Self.key(ofFace: actorId), of: families, besides: [])
        given[actorId] = one
        return one
    }

    /// The families characters are given from, and what each name was given, so that a moving face only looks it up.
    private var families: [Family]
    private var given: [String: AvatarCharacter] = [:]

    /// Shows a picture on an AI without keeping it. `nil` puts its own back.
    public func tryOn(_ character: AvatarCharacter?, for actor: ActorSeen) {
        let next = character.map { worn in
            Dictionary((Self.ids(of: actor) + Self.names(of: actor)).map { ($0, worn) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]
        if next != tryingOn { tryingOn = next }
    }

    /// The pointer left this one. It may already be on the next.
    public func stopTrying(_ character: AvatarCharacter) {
        if tryingOn.values.contains(character) { tryingOn = [:] }
    }

    /// Gives an AI its picture, or with `nil` takes it back.
    public func choose(_ character: AvatarCharacter?, for actor: ActorSeen) {
        var row = actor
        row.character = character?.text
        know(row)
        tryOn(nil, for: actor)
        keepCharacter?(actor, character?.text ?? "")
    }

    /// What can be sent of a character: only one from a set that says people may pass it on.
    public func itemToPassOn(_ character: AvatarCharacter) -> Any? {
        guard let style = registry.matchingDefinition(for: character.style), style.mayPassOn,
              let found = ImagePackAvatarRenderer.resolve(actorId: character.name, definition: style) else { return nil }
        if let file = found.imageURL { return file }
        return found.emoji
    }

    /// Keeps a picture of the person's own in a set of their own, so it is chosen and drawn like any other. It is cut
    /// square and made small, and the file it came from can move or go.
    public func addOwnPicture(_ file: URL) -> AvatarCharacter? {
        let side = 384
        guard let folder = registry.userCustomPacksDirectoryURL,
              let data = try? Data(contentsOf: file),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int,
              let height = size[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) > 0,
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: side * max(width, height) / min(width, height),
              ] as CFDictionary) else { return nil }
        let edge = min(small.width, small.height)
        let middle = CGRect(x: (small.width - edge) / 2, y: (small.height - edge) / 2, width: edge, height: edge)
        let set = "your-pictures"
        let pack = folder.appendingPathComponent(set, isDirectory: true)
        let avatars = pack.appendingPathComponent("avatars", isDirectory: true)
        // Named by what is in it too, so two files of one name stay two pictures.
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
            .map { $0 == " " || $0 == "_" ? "-" : $0 }.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let name = "\(String(stem.prefix(40)))-" + SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: avatars, withIntermediateDirectories: true)
        let manifest = pack.appendingPathComponent("style.json")
        if !FileManager.default.fileExists(atPath: manifest.path) {
            try? Data(#"{"name": "Your pictures"}"#.utf8).write(to: manifest)
        }
        let written = avatars.appendingPathComponent("\(name).png")
        guard let cut = small.cropping(to: middle),
              let out = CGImageDestinationCreateWithURL(written as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, cut, nil)
        guard CGImageDestinationFinalize(out) else { return nil }
        refreshAvailableStyles()
        return AvatarCharacter(set: set, name: name)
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
