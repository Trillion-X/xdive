import AppKit
import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveCore

// MARK: - Canonical Open DATA Contract (`tools/capture-the-screen/read-data/surface-providers.json`)

/// Open DATA descriptor for one demand-driven capture tier (`dormant`, `glance`, `live`, or custom rows).
public struct ActorSurfaceDemandTier: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let maxFPS: Int
    public let maxEdgePx: Int
    public let captureEnabled: Bool
    public let dirtyFrameCache: Bool
    public let zeroCopySurface: Bool
    public let purpose: String

    enum CodingKeys: String, CodingKey {
        case id
        case maxFPS = "max_fps"
        case maxEdgePx = "max_edge_px"
        case captureEnabled = "capture_enabled"
        case dirtyFrameCache = "dirty_frame_cache"
        case zeroCopySurface = "zero_copy_surface"
        case purpose
    }

    public init(
        id: String,
        maxFPS: Int,
        maxEdgePx: Int,
        captureEnabled: Bool,
        dirtyFrameCache: Bool = false,
        zeroCopySurface: Bool = false,
        purpose: String = ""
    ) {
        self.id = id
        self.maxFPS = maxFPS
        self.maxEdgePx = maxEdgePx
        self.captureEnabled = captureEnabled
        self.dirtyFrameCache = dirtyFrameCache
        self.zeroCopySurface = zeroCopySurface
        self.purpose = purpose
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        maxFPS = try c.decode(Int.self, forKey: .maxFPS)
        maxEdgePx = try c.decodeIfPresent(Int.self, forKey: .maxEdgePx) ?? 0
        captureEnabled = try c.decodeIfPresent(Bool.self, forKey: .captureEnabled) ?? (maxFPS > 0)
        dirtyFrameCache = try c.decodeIfPresent(Bool.self, forKey: .dirtyFrameCache) ?? false
        zeroCopySurface = try c.decodeIfPresent(Bool.self, forKey: .zeroCopySurface) ?? false
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
    }
}

/// Open DATA descriptor for one uniform `ActorSurface` provider (`virtual_display`,
/// `desktop_independent_window`, `webrtc_peer`, `activity_canvas`, or custom providers).
public struct ActorSurfaceProviderDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let icon: String
    public let priority: Int
    public let locality: String
    public let requiresScreenRecording: Bool
    public let isolatesUserDesktop: Bool
    public let supportsLiveFrames: Bool
    public let supportsInputRouting: Bool
    public let platforms: [String]
    public let backendAPI: String
    public let supportedTiers: [String]
    public let description: String

    enum CodingKeys: String, CodingKey {
        case id, label, icon, priority, locality, platforms, description
        case requiresScreenRecording = "requires_screen_recording"
        case isolatesUserDesktop = "isolates_user_desktop"
        case supportsLiveFrames = "supports_live_frames"
        case supportsInputRouting = "supports_input_routing"
        case backendAPI = "backend_api"
        case supportedTiers = "supported_tiers"
    }

    public init(
        id: String,
        label: String,
        icon: String,
        priority: Int,
        locality: String,
        requiresScreenRecording: Bool,
        isolatesUserDesktop: Bool,
        supportsLiveFrames: Bool,
        supportsInputRouting: Bool,
        platforms: [String],
        backendAPI: String,
        supportedTiers: [String] = ["dormant", "glance", "live"],
        description: String = ""
    ) {
        self.id = id
        self.label = label
        self.icon = icon
        self.priority = priority
        self.locality = locality
        self.requiresScreenRecording = requiresScreenRecording
        self.isolatesUserDesktop = isolatesUserDesktop
        self.supportsLiveFrames = supportsLiveFrames
        self.supportsInputRouting = supportsInputRouting
        self.platforms = platforms
        self.backendAPI = backendAPI
        self.supportedTiers = supportedTiers
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? "rectangle"
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 100
        locality = try c.decodeIfPresent(String.self, forKey: .locality) ?? "local"
        requiresScreenRecording = try c.decodeIfPresent(Bool.self, forKey: .requiresScreenRecording) ?? false
        isolatesUserDesktop = try c.decodeIfPresent(Bool.self, forKey: .isolatesUserDesktop) ?? true
        supportsLiveFrames = try c.decodeIfPresent(Bool.self, forKey: .supportsLiveFrames) ?? false
        supportsInputRouting = try c.decodeIfPresent(Bool.self, forKey: .supportsInputRouting) ?? false
        platforms = try c.decodeIfPresent([String].self, forKey: .platforms) ?? []
        backendAPI = try c.decodeIfPresent(String.self, forKey: .backendAPI) ?? ""
        supportedTiers = try c.decodeIfPresent([String].self, forKey: .supportedTiers) ?? ["dormant", "glance", "live"]
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }
}

/// Open DATA hover-glance timing and fallback policy.
public struct ActorSurfaceHoverGlancePolicy: Codable, Equatable, Sendable {
    public let delayMs: Int
    public let dismissGraceMs: Int
    public let thumbnailMaxEdgePx: Int
    public let previewAspectRatio: Double
    public let fallbackProviderID: String
    public let hintText: String

    enum CodingKeys: String, CodingKey {
        case delayMs = "delay_ms"
        case dismissGraceMs = "dismiss_grace_ms"
        case thumbnailMaxEdgePx = "thumbnail_max_edge_px"
        case previewAspectRatio = "preview_aspect_ratio"
        case fallbackProviderID = "fallback_provider_id"
        case hintText = "hint_text"
    }

    public static let defaultPolicy = ActorSurfaceHoverGlancePolicy(
        delayMs: 180,
        dismissGraceMs: 120,
        thumbnailMaxEdgePx: 320,
        previewAspectRatio: 1.6,
        fallbackProviderID: "activity_canvas",
        hintText: "Click to focus · ⌘-click to multi-select"
    )

    public init(
        delayMs: Int = 180,
        dismissGraceMs: Int = 120,
        thumbnailMaxEdgePx: Int = 320,
        previewAspectRatio: Double = 1.6,
        fallbackProviderID: String = "activity_canvas",
        hintText: String = "Click to focus · ⌘-click to multi-select"
    ) {
        self.delayMs = delayMs
        self.dismissGraceMs = dismissGraceMs
        self.thumbnailMaxEdgePx = thumbnailMaxEdgePx
        self.previewAspectRatio = previewAspectRatio
        self.fallbackProviderID = fallbackProviderID
        self.hintText = hintText
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.defaultPolicy
        delayMs = try c.decodeIfPresent(Int.self, forKey: .delayMs) ?? d.delayMs
        dismissGraceMs = try c.decodeIfPresent(Int.self, forKey: .dismissGraceMs) ?? d.dismissGraceMs
        thumbnailMaxEdgePx = try c.decodeIfPresent(Int.self, forKey: .thumbnailMaxEdgePx) ?? d.thumbnailMaxEdgePx
        previewAspectRatio = try c.decodeIfPresent(Double.self, forKey: .previewAspectRatio) ?? d.previewAspectRatio
        fallbackProviderID = try c.decodeIfPresent(String.self, forKey: .fallbackProviderID) ?? d.fallbackProviderID
        hintText = try c.decodeIfPresent(String.self, forKey: .hintText) ?? d.hintText
    }
}

/// Forward-looking viewer layout row (`single_pip`, `multi_grid`, `spatial_canvas`) for Phase S3.
public struct ActorSurfaceViewerLayout: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let minSurfaces: Int
    public let maxSurfaces: Int
    public let defaultTier: String

    enum CodingKeys: String, CodingKey {
        case id, label
        case minSurfaces = "min_surfaces"
        case maxSurfaces = "max_surfaces"
        case defaultTier = "default_tier"
    }
}

/// Root document decoded from `tools/capture-the-screen/read-data/surface-providers.json`.
public struct ActorSurfaceProvidersDocument: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let actorSymmetry: Bool
    public let hoverGlance: ActorSurfaceHoverGlancePolicy
    public let demandTiers: [String: ActorSurfaceDemandTier]
    public let providers: [ActorSurfaceProviderDescriptor]
    public let viewerLayouts: [ActorSurfaceViewerLayout]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case actorSymmetry = "actor_symmetry"
        case hoverGlance = "hover_glance"
        case demandTiers = "demand_tiers"
        case providers
        case viewerLayouts = "viewer_layouts"
    }

    public init(
        schemaVersion: String = "1.0.0",
        actorSymmetry: Bool = true,
        hoverGlance: ActorSurfaceHoverGlancePolicy = .defaultPolicy,
        demandTiers: [String: ActorSurfaceDemandTier],
        providers: [ActorSurfaceProviderDescriptor],
        viewerLayouts: [ActorSurfaceViewerLayout] = []
    ) {
        self.schemaVersion = schemaVersion
        self.actorSymmetry = actorSymmetry
        self.hoverGlance = hoverGlance
        self.demandTiers = demandTiers
        self.providers = providers
        self.viewerLayouts = viewerLayouts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "1.0.0"
        actorSymmetry = try c.decodeIfPresent(Bool.self, forKey: .actorSymmetry) ?? true
        hoverGlance = try c.decodeIfPresent(ActorSurfaceHoverGlancePolicy.self, forKey: .hoverGlance) ?? .defaultPolicy
        demandTiers = try c.decode([String: ActorSurfaceDemandTier].self, forKey: .demandTiers)
        providers = try c.decode([ActorSurfaceProviderDescriptor].self, forKey: .providers)
        viewerLayouts = try c.decodeIfPresent([ActorSurfaceViewerLayout].self, forKey: .viewerLayouts) ?? []
    }

    public static func decode(from data: Data) throws -> ActorSurfaceProvidersDocument {
        try JSONDecoder().decode(ActorSurfaceProvidersDocument.self, from: data)
    }
}

/// Runtime DATA loader for `tools/capture-the-screen/read-data/surface-providers.json`.
/// Zero closed provider enums or human-vs-AI branches.
public final class ActorSurfaceProviderRegistry: @unchecked Sendable {
    public static let shared = ActorSurfaceProviderRegistry()

    public let document: ActorSurfaceProvidersDocument
    public let loadedFromDataFile: Bool
    public let sourceURL: URL?

    public static let compiledFallbackDocument = ActorSurfaceProvidersDocument(
        schemaVersion: "1.0.0",
        actorSymmetry: true,
        hoverGlance: .defaultPolicy,
        demandTiers: [
            "dormant": ActorSurfaceDemandTier(id: "dormant", maxFPS: 0, maxEdgePx: 0, captureEnabled: false),
            "glance": ActorSurfaceDemandTier(id: "glance", maxFPS: 2, maxEdgePx: 320, captureEnabled: true, dirtyFrameCache: true),
            "live": ActorSurfaceDemandTier(id: "live", maxFPS: 60, maxEdgePx: 1920, captureEnabled: true, zeroCopySurface: true),
        ],
        providers: [
            ActorSurfaceProviderDescriptor(
                id: "virtual_display",
                label: "Virtual Display",
                icon: "display",
                priority: 1,
                locality: "local",
                requiresScreenRecording: true,
                isolatesUserDesktop: true,
                supportsLiveFrames: true,
                supportsInputRouting: true,
                platforms: ["macos"],
                backendAPI: "CGVirtualDisplay+ScreenCaptureKit"
            ),
            ActorSurfaceProviderDescriptor(
                id: "desktop_independent_window",
                label: "App Window",
                icon: "macwindow",
                priority: 2,
                locality: "local",
                requiresScreenRecording: true,
                isolatesUserDesktop: false,
                supportsLiveFrames: true,
                supportsInputRouting: true,
                platforms: ["macos", "windows", "linux"],
                backendAPI: "SCContentFilter.desktopIndependentWindow"
            ),
            ActorSurfaceProviderDescriptor(
                id: "webrtc_peer",
                label: "Remote Screen",
                icon: "video",
                priority: 3,
                locality: "remote",
                requiresScreenRecording: false,
                isolatesUserDesktop: true,
                supportsLiveFrames: true,
                supportsInputRouting: true,
                platforms: ["macos", "windows", "linux", "ios", "web"],
                backendAPI: "share-anything.webrtc"
            ),
            ActorSurfaceProviderDescriptor(
                id: "activity_canvas",
                label: "Activity View",
                icon: "terminal",
                priority: 4,
                locality: "universal",
                requiresScreenRecording: false,
                isolatesUserDesktop: true,
                supportsLiveFrames: false,
                supportsInputRouting: false,
                platforms: ["macos", "windows", "linux", "ios", "web", "headless"],
                backendAPI: "screens.activity_projection"
            ),
        ]
    )

    public init(fileURL: URL? = nil, bundle: Bundle? = nil) {
        if let explicit = fileURL,
           let data = try? Data(contentsOf: explicit),
           let decoded = try? ActorSurfaceProvidersDocument.decode(from: data) {
            self.document = decoded
            self.loadedFromDataFile = true
            self.sourceURL = explicit
            return
        }

        if let bundled = ThemeTokens.loadBundledJSON(named: "surface-providers", from: bundle),
           let decoded = try? ActorSurfaceProvidersDocument.decode(from: bundled) {
            self.document = decoded
            self.loadedFromDataFile = true
            self.sourceURL = nil
            return
        }

        if let discovered = Self.discoverToolDataURL(),
           let data = try? Data(contentsOf: discovered),
           let decoded = try? ActorSurfaceProvidersDocument.decode(from: data) {
            self.document = decoded
            self.loadedFromDataFile = true
            self.sourceURL = discovered
            return
        }

        self.document = Self.compiledFallbackDocument
        self.loadedFromDataFile = false
        self.sourceURL = nil
    }

    public init(document: ActorSurfaceProvidersDocument) {
        self.document = document
        self.loadedFromDataFile = false
        self.sourceURL = nil
    }

    public static func discoverToolDataURL(startingFrom filePath: String? = nil) -> URL? {
        let relPath = "tools/capture-the-screen/read-data/surface-providers.json"
        let fm = FileManager.default
        var roots: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            roots.append(resURL.appendingPathComponent("brain"))
            roots.append(resURL)
        }
        if let filePath {
            roots.append(URL(fileURLWithPath: filePath).deletingLastPathComponent())
        }
        #if DEBUG
        roots.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
        #endif
        roots.append(contentsOf: [
            URL(fileURLWithPath: fm.currentDirectoryPath),
            Bundle.main.bundleURL,
        ])
        for start in roots {
            var dir = start
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relPath)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }

    /// Providers sorted in ascending priority order (fallback chain).
    public var providers: [ActorSurfaceProviderDescriptor] {
        document.providers.sorted { lhs, rhs in
            lhs.priority != rhs.priority ? lhs.priority < rhs.priority : lhs.id < rhs.id
        }
    }

    public func provider(id: String) -> ActorSurfaceProviderDescriptor? {
        document.providers.first { $0.id == id }
    }

    public func demandTier(id: String) -> ActorSurfaceDemandTier? {
        document.demandTiers[id]
    }

    public var hoverDelayMs: Int {
        max(0, document.hoverGlance.delayMs)
    }

    public var dismissGraceMs: Int {
        max(0, document.hoverGlance.dismissGraceMs)
    }

    public var glanceMaxEdgePx: Int {
        let tierEdge = demandTier(id: "glance")?.maxEdgePx ?? 0
        return tierEdge > 0 ? tierEdge : max(120, document.hoverGlance.thumbnailMaxEdgePx)
    }

    public var fallbackProviderID: String {
        document.hoverGlance.fallbackProviderID
    }

    public var hintText: String {
        document.hoverGlance.hintText
    }

    /// Uniform provider selector for any actor (human, AI, coworker, CLI subagent).
    public func selectProvider(
        hasVirtualDisplay: Bool = false,
        hasWindow: Bool = false,
        isRemotePeer: Bool = false,
        screenRecordingGranted: Bool = true
    ) -> ActorSurfaceProviderDescriptor {
        for candidate in providers {
            if candidate.requiresScreenRecording && !screenRecordingGranted {
                continue
            }
            if candidate.id == "virtual_display", hasVirtualDisplay {
                return candidate
            }
            if candidate.id == "desktop_independent_window", hasWindow {
                return candidate
            }
            if candidate.id == "webrtc_peer", isRemotePeer {
                return candidate
            }
        }
        return provider(id: fallbackProviderID)
            ?? providers.last
            ?? Self.compiledFallbackDocument.providers.last!
    }
}

// MARK: - Window Matching & Off-Main-Thread Glance Thumbnail Capture

/// Lightweight descriptor of a candidate macOS window for pure, unit-testable window matching.
public struct ActorSurfaceWindowCandidate: Equatable, Sendable {
    public let windowID: CGWindowID
    public let appName: String
    public let bundleIdentifier: String?
    public let title: String
    public let bounds: CGRect
    public let isOnScreen: Bool

    public init(
        windowID: CGWindowID,
        appName: String,
        bundleIdentifier: String? = nil,
        title: String,
        bounds: CGRect,
        isOnScreen: Bool = true
    ) {
        self.windowID = windowID
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.bounds = bounds
        self.isOnScreen = isOnScreen
    }
}

/// Pure, deterministic matcher binding an `ActorSeen` to an eligible desktop-independent window.
public enum ActorSurfaceWindowMatcher {
    private static let minimumWidth: CGFloat = 180
    private static let minimumHeight: CGFloat = 120
    private static let excludedBundlePrefixes = [
        "ai.xdive",
        "com.apple.dock",
        "com.apple.windowmanager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.wallpaper",
        "com.apple.screencaptureui",
        "com.apple.systemuiserver",
    ]
    private static let excludedAppNames: Set<String> = [
        "xdive", "xdiveapp", "window server", "dock", "control center", "wallpaper", "screencaptureui",
    ]

    /// Extracts clean repo / app / workspace context label from an actor row.
    public static func contextLabel(for actor: ActorSeen, windowAppName: String? = nil) -> String {
        if let app = windowAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            return app
        }
        let trimmed = actor.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " in ") {
            let repo = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !repo.isEmpty { return repo }
        }
        if let range = trimmed.range(of: " · ") {
            let suffix = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty { return suffix }
        }
        if let slug = ActiveActors.provider(for: actor),
           let brand = ProviderBrand.resolve(slug),
           brand != .custom {
            return brand.displayName
        }
        return "Workspace"
    }

    /// Open-DATA harness hint index lazily loaded from `agent-harnesses.json` (zero hardcoded harness switches).
    private struct HarnessCatalogHintIndex: Sendable {
        let hintsByKey: [String: [String]]

        static let shared = HarnessCatalogHintIndex.load()

        private struct CatalogDoc: Decodable {
            struct TerminalRow: Decodable {
                let id: String?
                let name: String?
                let app_bundles: [String]?
            }
            struct HarnessRow: Decodable {
                let id: String
                let aliases: [String]?
                let name: String?
                let provider: String?
                let category: String?
                let app_bundles: [String]?
                let companion_app_bundles: [String]?
                let window_match_hints: [String]?
            }
            let terminal_apps: [TerminalRow]?
            let harnesses: [HarnessRow]?
        }

        private static func bundleHint(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasSuffix(".app") { s = String(s.dropLast(4)) }
            if let paren = s.range(of: " (") {
                s = String(s[..<paren.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return s
        }

        private static func discoverCatalogURL() -> URL? {
            let relPath = "tools/route-model-calls/read-data/agent-harnesses.json"
            let fm = FileManager.default
            var roots: [URL] = []
            if let resURL = Bundle.main.resourceURL {
                roots.append(resURL.appendingPathComponent("brain"))
                roots.append(resURL)
            }
            #if DEBUG
            roots.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
            #endif
            roots.append(contentsOf: [
                URL(fileURLWithPath: fm.currentDirectoryPath),
                Bundle.main.bundleURL,
            ])
            for start in roots {
                var dir = start
                for _ in 0..<10 {
                    let candidate = dir.appendingPathComponent(relPath)
                    if fm.fileExists(atPath: candidate.path) {
                        return candidate
                    }
                    let parent = dir.deletingLastPathComponent()
                    if parent.path == dir.path { break }
                    dir = parent
                }
            }
            return nil
        }

        private static func load() -> HarnessCatalogHintIndex {
            guard let url = discoverCatalogURL(),
                  let data = try? Data(contentsOf: url),
                  let doc = try? JSONDecoder().decode(CatalogDoc.self, from: data) else {
                return HarnessCatalogHintIndex(hintsByKey: [:])
            }
            let terminalHints: [String] = (doc.terminal_apps ?? []).flatMap { term -> [String] in
                var out: [String] = []
                if let name = term.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
                    out.append(name)
                }
                for bundle in term.app_bundles ?? [] {
                    let h = bundleHint(bundle)
                    if !h.isEmpty { out.append(h) }
                }
                return out
            }
            var map: [String: [String]] = [:]
            for row in doc.harnesses ?? [] {
                var rowHints: [String] = []
                for h in row.window_match_hints ?? [] {
                    let clean = h.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty { rowHints.append(clean) }
                }
                for bundle in (row.app_bundles ?? []) + (row.companion_app_bundles ?? []) {
                    let h = bundleHint(bundle)
                    if !h.isEmpty { rowHints.append(h) }
                }
                if let name = row.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
                    rowHints.append(name)
                }
                if row.category?.lowercased() == "cli" {
                    rowHints.append(contentsOf: terminalHints)
                }
                var deduped: [String] = []
                for h in rowHints where !deduped.contains(h) {
                    deduped.append(h)
                }
                guard !deduped.isEmpty else { continue }
                var keys = [row.id.lowercased()]
                if let provider = row.provider?.lowercased(), !provider.isEmpty {
                    keys.append(provider)
                }
                for alias in row.aliases ?? [] {
                    let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty { keys.append(clean) }
                }
                for key in keys {
                    var existing = map[key] ?? []
                    for h in deduped where !existing.contains(h) {
                        existing.append(h)
                    }
                    map[key] = existing
                }
            }
            return HarnessCatalogHintIndex(hintsByKey: map)
        }
    }

    private static func appendUnique(_ value: String, into hints: inout [String]) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean.count >= 2, !hints.contains(clean) else { return }
        hints.append(clean)
    }

    /// Derives app-name and window-title search hints from actor DATA (`windowTitle`, `harnessId`,
    /// `cwd`, `agent-harnesses.json`, and generic `working_on` context) with zero hardcoded harness switches.
    public static func appHints(for actor: ActorSeen) -> [String] {
        var hints: [String] = []

        if let work = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines), !work.isEmpty {
            if let range = work.range(of: " in ", options: [.caseInsensitive, .backwards]) {
                let target = String(work[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                if !target.isEmpty, target.count <= 40 {
                    appendUnique(target, into: &hints)
                }
            }
        }

        if let windowTitle = actor.windowTitle {
            appendUnique(windowTitle, into: &hints)
        }
        if let sessionTitle = actor.sessionTitle {
            appendUnique(sessionTitle, into: &hints)
        }
        if let cwd = actor.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let folder = (cwd as NSString).lastPathComponent
            if !folder.isEmpty, folder != "/" {
                appendUnique(folder, into: &hints)
            }
        }

        let catalog = HarnessCatalogHintIndex.shared.hintsByKey
        let lookupKeys = [
            actor.harnessId,
            actor.provider,
            ActiveActors.provider(for: actor),
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "custom" }

        for key in lookupKeys {
            if let catalogHints = catalog[key] {
                for h in catalogHints {
                    appendUnique(h, into: &hints)
                }
            } else {
                appendUnique(key.replacingOccurrences(of: "-", with: " "), into: &hints)
            }
        }

        return hints
    }

    /// Filters out tiny chrome windows, xdive's own windows, and system UI windows.
    public static func eligibleCandidates(
        from candidates: [ActorSurfaceWindowCandidate]
    ) -> [ActorSurfaceWindowCandidate] {
        candidates.filter { candidate in
            guard candidate.bounds.width >= minimumWidth,
                  candidate.bounds.height >= minimumHeight else {
                return false
            }
            let appLower = candidate.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !appLower.isEmpty, !excludedAppNames.contains(appLower) else { return false }
            if let bid = candidate.bundleIdentifier?.lowercased() {
                if excludedBundlePrefixes.contains(where: { bid.hasPrefix($0) }) {
                    return false
                }
                // Finder's full-screen desktop wallpaper window has an empty title; never bind it to an actor.
                if bid == "com.apple.finder" && candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
            }
            return true
        }
    }

    /// What a window is found by: the AI's own names, and its program.
    private struct Clues {
        let context: String, short: String, chat: [String], hints: [String]

        init(_ actor: ActorSeen) {
            context = contextLabel(for: actor).lowercased()
            short = ActiveActors.shortName(for: actor.name).lowercased()
            chat = [actor.windowTitle, actor.sessionTitle, actor.activity?.title]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { $0.count >= 4 }
            hints = appHints(for: actor)
        }

        /// How much of it stands in the title, which can be about this one AI alone, and how much in the name of the app, which many may have open.
        func fit(_ candidate: ActorSurfaceWindowCandidate) -> (title: Int, app: Int) {
            let app = candidate.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), title = candidate.title.lowercased()
            var fit = (title: chat.contains(where: title.contains) ? 70 : 0, app: 0)
            if context != "workspace", context.count >= 3 {
                if title.contains(context) { fit.title += 60 }
                if app.contains(context) { fit.app += 50 }
            }
            if short.count >= 3, !ActiveActors.isBareProviderName(short) {
                if title.contains(short) { fit.title += 45 }
                if app.contains(short) { fit.app += 40 }
            }
            for (idx, hint) in hints.enumerated() where !hint.isEmpty {
                if app.contains(hint) {
                    fit.app += max(20, 42 - idx * 4)
                    break
                }
                if title.contains(hint) {
                    fit.title += max(12, 24 - idx * 3)
                    break
                }
            }
            return fit
        }

        func score(_ candidate: ActorSurfaceWindowCandidate) -> Int {
            let fit = fit(candidate), score = fit.title + fit.app
            return score > 0 && candidate.isOnScreen ? score + 6 : score
        }
    }

    /// Computes a deterministic match score between `actor` and an already-eligible `candidate` (`>= 30` qualifies).
    public static func matchScore(for actor: ActorSeen, candidate: ActorSurfaceWindowCandidate) -> Int { Clues(actor).score(candidate) }

    /// Selects the strongest matching window candidate for `actor`, or `nil` when none matches cleanly
    /// (e.g., pure CLI subagent with no GUI window — triggers the native Live Activity Projection).
    public static func bestMatch(
        for actor: ActorSeen,
        in candidates: [ActorSurfaceWindowCandidate]
    ) -> ActorSurfaceWindowCandidate? {
        var best: (candidate: ActorSurfaceWindowCandidate, score: Int)?
        for candidate in eligibleCandidates(from: candidates) {
            let score = matchScore(for: actor, candidate: candidate)
            guard score >= 30 else { continue }
            if let current = best {
                if score > current.score {
                    best = (candidate, score)
                }
            } else {
                best = (candidate, score)
            }
        }
        return best?.candidate
    }

    /// Assigns distinct eligible windows across a batch of actors (`1 / K / All` viewer),
    /// honoring explicit pinned window IDs first and greedily pairing remaining actors by strongest score
    /// so unrelated or headless actors never steal another actor's window.
    /// `everybody`: whoever else is here and may have the same window. One app can show a hundred chats in one window: then it belongs to the
    /// one its title names, or to nobody.
    public static func matchBatch(
        for actors: [ActorSeen],
        among everybody: [ActorSeen] = [],
        in candidates: [ActorSurfaceWindowCandidate],
        pinnedWindowIDs: [String: CGWindowID] = [:]
    ) -> [String: ActorSurfaceWindowCandidate] {
        let eligible = eligibleCandidates(from: candidates)
        let byWindowID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.windowID, $0) })

        var assigned: [String: ActorSurfaceWindowCandidate] = [:]
        // A window chosen for somebody is nobody else's, also while nobody asks for theirs.
        var claimedWindows = Set(pinnedWindowIDs.values)

        // 1. Explicit per-actor window pins always take precedence.
        for actor in actors {
            if let wid = pinnedWindowIDs[actor.id], let cand = byWindowID[wid] {
                assigned[actor.id] = cand
            }
        }

        // 2. Score all remaining (actor, window) pairs and greedily assign highest unique matches.
        struct ScoredPair {
            let actorIndex: Int
            let actorID: String
            let candidate: ActorSurfaceWindowCandidate
            let score: Int
        }

        var pairs: [ScoredPair] = []
        let clues = Dictionary((actors + everybody).map { ($0.id, Clues($0)) }) { first, _ in first }
        var others: [CGWindowID: [(id: String, title: Int)]] = [:]
        for (idx, actor) in actors.enumerated() where assigned[actor.id] == nil {
            // If an actor had a pinned window that no longer exists, don't silently hijack a random window.
            if pinnedWindowIDs[actor.id] != nil { continue }
            guard let its = clues[actor.id] else { continue }
            for cand in eligible where !claimedWindows.contains(cand.windowID) {
                let score = its.score(cand)
                guard score >= 30 else { continue }
                let all = others[cand.windowID] ?? clues.compactMap { id, clue in clue.score(cand) >= 30 ? (id, clue.fit(cand).title) : nil }
                others[cand.windowID] = all
                let title = its.fit(cand).title
                guard all.allSatisfy({ $0.id == actor.id || $0.title < title }) else { continue }
                pairs.append(ScoredPair(actorIndex: idx, actorID: actor.id, candidate: cand, score: score))
            }
        }

        pairs.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.actorIndex != rhs.actorIndex { return lhs.actorIndex < rhs.actorIndex }
            return lhs.candidate.windowID < rhs.candidate.windowID
        }

        for pair in pairs {
            guard assigned[pair.actorID] == nil, !claimedWindows.contains(pair.candidate.windowID) else {
                continue
            }
            assigned[pair.actorID] = pair.candidate
            claimedWindows.insert(pair.candidate.windowID)
        }

        return assigned
    }
}

/// Captured hover-glance window or virtual-display thumbnail payload.
public struct ActorGlanceSnapshot: @unchecked Sendable {
    public let image: CGImage
    public let appName: String
    public let windowTitle: String?
    public let windowID: CGWindowID
    public let providerID: String
    public let displayID: CGDirectDisplayID?

    public init(
        image: CGImage,
        appName: String,
        windowTitle: String?,
        windowID: CGWindowID,
        providerID: String = "desktop_independent_window",
        displayID: CGDirectDisplayID? = nil
    ) {
        self.image = image
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowID = windowID
        self.providerID = providerID
        self.displayID = displayID
    }
}

/// Demand-tiered off-main-thread isolated surface thumbnail capturer.
/// Runs ONLY on hover dwell (`glance` tier, `<= 320px` max edge), never triggers a permission dialog,
/// never steals focus, reads the ONE canonical `ActorSurfaceStreamHub.screenTruth(for:)`, and degrades
/// cleanly to `nil` when the actor has no own screen (never fuzzy-matching the user's host Mac windows).
public enum ActorSurfaceGlanceCapturer {
    public static func captureThumbnail(
        for actor: ActorSeen,
        maxEdgePx: Int = ActorSurfaceProviderRegistry.shared.glanceMaxEdgePx,
        hub: ActorSurfaceStreamHub? = nil
    ) async -> ActorGlanceSnapshot? {
        // Resolve canonical screen truth on MainActor — actors in "Without a screen" ALWAYS return nil.
        let resolved: (truth: ActorScreenTruth, cached: ActorGlanceSnapshot?, remotePicture: CGImage?) = await MainActor.run {
            let activeHub = hub ?? ActorSurfaceStreamHub.shared
            let truth = activeHub.screenTruth(for: actor)
            guard truth.hasOwnScreen else {
                return (truth, nil, nil)
            }
            let cached = activeHub.latestSnapshot(for: actor.id)
            var remotePic: CGImage? = nil
            if case .remoteComputer(let computerID, _) = truth.source {
                remotePic = activeHub.computers.all.first(where: { $0.id == computerID })?.last?.picture
            }
            return (truth, cached, remotePic)
        }

        guard resolved.truth.hasOwnScreen else { return nil }
        if let fresh = resolved.cached, !isMostlyBlankOrBlack(fresh.image) {
            return fresh
        }

        switch resolved.truth.source {
        case .none:
            return nil

        case .remoteComputer(_, let computerName):
            guard let pic = resolved.remotePicture, !isMostlyBlankOrBlack(pic) else { return nil }
            return ActorGlanceSnapshot(
                image: pic,
                appName: computerName,
                windowTitle: nil,
                windowID: 0,
                providerID: "remote_computer",
                displayID: nil
            )

        case .virtualDesktop(_, let displayID, let desktopName):
            guard let displayID, CGPreflightScreenCaptureAccess(), !Task.isCancelled else { return nil }
            do {
                let content = try await ScreenCapturer.screenContent()
                guard !Task.isCancelled,
                      let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                    return nil
                }
                let me = ProcessInfo.processInfo.processIdentifier
                let ownWindows = content.windows.filter { $0.owningApplication?.processID == me }
                let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)
                let config = SCStreamConfiguration()
                let srcW = max(1.0, CGFloat(scDisplay.width))
                let srcH = max(1.0, CGFloat(scDisplay.height))
                let capEdge = CGFloat(max(120, maxEdgePx))
                let scale = min(1.0, capEdge / max(srcW, srcH))
                config.width = max(1, Int((srcW * scale).rounded()))
                config.height = max(1, Int((srcH * scale).rounded()))
                config.showsCursor = true
                config.scalesToFit = true

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard !Task.isCancelled, !isMostlyBlankOrBlack(cgImage) else { return nil }
                return ActorGlanceSnapshot(
                    image: cgImage,
                    appName: desktopName.isEmpty ? "Desktop" : desktopName,
                    windowTitle: nil,
                    windowID: 0,
                    providerID: "virtual_display",
                    displayID: displayID
                )
            } catch {
                return nil
            }

        case .attachedWindow(let windowID, _):
            guard CGPreflightScreenCaptureAccess(), !Task.isCancelled else { return nil }
            do {
                let content = try await ScreenCapturer.screenContent(desktop: false)
                guard !Task.isCancelled,
                      let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                    return nil
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let config = SCStreamConfiguration()
                let srcW = max(1.0, scWindow.frame.width)
                let srcH = max(1.0, scWindow.frame.height)
                let capEdge = CGFloat(max(120, maxEdgePx))
                let scale = min(1.0, capEdge / max(srcW, srcH))
                config.width = max(1, Int((srcW * scale).rounded()))
                config.height = max(1, Int((srcH * scale).rounded()))
                config.showsCursor = false
                config.scalesToFit = true

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard !Task.isCancelled, !isMostlyBlankOrBlack(cgImage) else { return nil }

                let appName = scWindow.owningApplication?.applicationName ?? "Window"
                let trimmedTitle = (scWindow.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return ActorGlanceSnapshot(
                    image: cgImage,
                    appName: appName,
                    windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                    windowID: windowID,
                    providerID: "desktop_independent_window",
                    displayID: nil
                )
            } catch {
                return nil
            }
        }
    }

    /// The windows AIs could be working in, without a picture of any.
    public static func windows() async -> [ActorSurfaceWindowCandidate] {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await ScreenCapturer.screenContent(desktop: false) else { return [] }
        return windows(of: content)
    }

    private static func windows(of content: SCShareableContent) -> [ActorSurfaceWindowCandidate] {
        content.windows.compactMap { win in
            guard let app = win.owningApplication else { return nil }
            // Exclude tiny status/dot helper windows (e.g. ChatGPT Dot) that produce stale black boxes.
            guard win.frame.width >= 120, win.frame.height >= 80 else { return nil }
            return ActorSurfaceWindowCandidate(
                windowID: win.windowID,
                appName: app.applicationName,
                bundleIdentifier: app.bundleIdentifier,
                title: win.title ?? "",
                bounds: win.frame,
                isOnScreen: win.isOnScreen
            )
        }
    }

    /// The window that shows an AI's work: the one it was given, else the one that fits it best.
    static func window(of actor: ActorSeen, pinned: ActorSurfaceAttachment?,
                       in windows: [ActorSurfaceWindowCandidate]) -> ActorSurfaceWindowCandidate? {
        if let pinned, pinned.providerID == "desktop_independent_window", let id = pinned.windowID {
            return windows.first { $0.windowID == id }
        }
        return ActorSurfaceWindowMatcher.bestMatch(for: actor, in: windows)
    }

    /// Rejects flat black / empty off-screen captures (e.g., occluded Electron or ChatGPT Dot windows)
    /// so `ActorHoverGlanceCard` never renders a stale black-box preview.
    public static func isMostlyBlankOrBlack(_ image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        guard w >= 40, h >= 40 else { return true }
        let sampleW = 12
        let sampleH = 12
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(
                data: bytes.baseAddress,
                width: sampleW,
                height: sampleH,
                bitsPerComponent: 8,
                bytesPerRow: sampleW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard isDrawn else { return false }

        var sumLuma = 0.0
        var sumSqLuma = 0.0
        var visibleCount = 0
        let count = sampleW * sampleH
        for i in 0..<count {
            let r = Double(pixels[i * 4]) / 255.0
            let g = Double(pixels[i * 4 + 1]) / 255.0
            let b = Double(pixels[i * 4 + 2]) / 255.0
            let a = Double(pixels[i * 4 + 3]) / 255.0
            if a > 0.05 { visibleCount += 1 }
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            sumLuma += luma
            sumSqLuma += luma * luma
        }
        if visibleCount == 0 { return true }
        let mean = sumLuma / Double(count)
        let variance = max(0.0, (sumSqLuma / Double(count)) - (mean * mean))
        return mean < 0.035 && variance < 0.002
    }
}

// MARK: - Pure Hover-Glance Data Projection

/// Deterministic view model powering `ActorHoverGlanceCard` for both live window thumbnails
/// and native Live Activity Projections (never a blank/black rectangle).
public struct ActorHoverGlanceProjection: Equatable, Sendable {
    public let actorID: String
    public let spokenName: String
    public let providerSlug: String?
    public let providerDisplayName: String?
    public let status: ActorAvatarStatus
    public let isOnCall: Bool
    public let statusLabel: String
    public let surfaceProviderID: String
    public let surfaceProviderLabel: String
    public let surfaceProviderIcon: String
    public let windowCaption: String?
    public let hasLiveThumbnail: Bool
    public let hasOwnScreen: Bool
    public let computerLabel: String?
    public let computerSymbol: String

    public static func make(
        for actor: ActorSeen,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        windowAppName: String? = nil,
        windowTitle: String? = nil,
        hasLiveThumbnail: Bool = false,
        hasVirtualDisplay: Bool = false,
        hasOwnScreen: Bool? = nil,
        computerLabel: String? = nil,
        computerSymbol: String = "laptopcomputer",
        registry: ActorSurfaceProviderRegistry = .shared
    ) -> ActorHoverGlanceProjection {
        let spoken = ActiveActors.shortName(for: actor.name)
        let hm = ActiveActors.harnessAndModel(for: actor)
        let slug = hm.harness ?? ActiveActors.provider(for: actor)
        let brandName = slug.flatMap { ProviderBrand.resolve($0) }.flatMap { $0 == .custom ? nil : $0.displayName }
        let onCall = ActiveActors.isOnCall(actor, connectedNames: connectedNames)
        let status = ActiveActors.status(for: actor, needsAttention: needsAttention)
        let trimmedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedApp = windowAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedComputer = computerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHasOwnScreen = hasOwnScreen ?? (hasLiveThumbnail || hasVirtualDisplay)
        let effectiveLiveThumbnail = resolvedHasOwnScreen && hasLiveThumbnail

        let statusLabel = ActiveActors.activityLine(for: actor, needsAttention: needsAttention)
            ?? "Standing by"

        let selectedProvider = registry.selectProvider(
            hasVirtualDisplay: resolvedHasOwnScreen && hasVirtualDisplay,
            hasWindow: effectiveLiveThumbnail && !hasVirtualDisplay,
            isRemotePeer: false,
            screenRecordingGranted: effectiveLiveThumbnail || (resolvedHasOwnScreen && hasVirtualDisplay)
        )

        let windowCaption: String? = {
            guard effectiveLiveThumbnail else { return nil }
            let raw: String?
            if !trimmedApp.isEmpty && !trimmedTitle.isEmpty {
                raw = "\(trimmedApp) · \(trimmedTitle)"
            } else if !trimmedApp.isEmpty {
                raw = trimmedApp
            } else if !trimmedTitle.isEmpty {
                raw = trimmedTitle
            } else {
                raw = nil
            }
            // Don't repeat the host computer name that already sits right above in the header ("on Studio Mac").
            if let raw, let host = trimmedComputer,
               host.lowercased() == "on \(raw.lowercased())" {
                return nil
            }
            return raw
        }()

        return ActorHoverGlanceProjection(
            actorID: actor.id,
            spokenName: spoken.isEmpty ? actor.name : spoken,
            providerSlug: slug,
            providerDisplayName: brandName,
            status: status,
            isOnCall: onCall,
            statusLabel: statusLabel,
            surfaceProviderID: selectedProvider.id,
            surfaceProviderLabel: selectedProvider.label,
            surfaceProviderIcon: selectedProvider.icon,
            windowCaption: windowCaption,
            hasLiveThumbnail: effectiveLiveThumbnail,
            hasOwnScreen: resolvedHasOwnScreen,
            computerLabel: trimmedComputer?.isEmpty == false ? trimmedComputer : nil,
            computerSymbol: computerSymbol
        )
    }
}

// MARK: - Per-Agent Voice + Sound Effects Mixer Preferences (`ActorAudioPreferencesStore`)

/// Per-agent audio levels persisted by actor ID: separate Voice and Sound Effects volume & mute.
public struct ActorAudioLevels: Codable, Equatable, Sendable {
    public var voiceMuted: Bool
    public var voiceVolume: Double
    public var sfxMuted: Bool
    public var sfxVolume: Double

    public static let `default` = ActorAudioLevels(
        voiceMuted: false,
        voiceVolume: 1.0,
        sfxMuted: false,
        sfxVolume: 0.72
    )

    public init(
        voiceMuted: Bool = false,
        voiceVolume: Double = 1.0,
        sfxMuted: Bool = false,
        sfxVolume: Double = 0.72
    ) {
        self.voiceMuted = voiceMuted
        self.voiceVolume = min(1.0, max(0.0, voiceVolume.isFinite ? voiceVolume : 1.0))
        self.sfxMuted = sfxMuted
        self.sfxVolume = min(1.0, max(0.0, sfxVolume.isFinite ? sfxVolume : 0.72))
    }

    public var effectiveVoiceGain: Double { voiceMuted ? 0.0 : voiceVolume }
    public var effectiveSfxGain: Double { sfxMuted ? 0.0 : sfxVolume }
    public var isAllMuted: Bool { effectiveVoiceGain <= 0.001 && effectiveSfxGain <= 0.001 }
    public var isVoiceEffectivelyMuted: Bool { effectiveVoiceGain <= 0.001 }
    public var isSfxEffectivelyMuted: Bool { effectiveSfxGain <= 0.001 }
}

/// Plain human copy helpers for per-agent audio controls.
public enum ActorAudioCopy {
    public static func speakerTooltip(shortName: String, isMuted: Bool) -> String {
        isMuted ? "Hear \(shortName) again" : "\(shortName)'s voice and sounds"
    }
}

/// Plain human copy helpers for per-agent on-screen cursor visibility controls.
public enum ActorCursorVisibilityCopy {
    public static func eyeTooltip(shortName: String, isActorHidden: Bool, showAllCursors: Bool) -> String {
        if !showAllCursors {
            return "All agent cursors hidden — show all in xdive header"
        }
        return isActorHidden ? "Show \(shortName)'s cursor on screen" : "Hide \(shortName)'s cursor on screen"
    }
}

/// UserDefaults-backed per-agent Voice + Sound Effects volume & mute store.
/// Shared across `ActorHoverGlanceCard` (`XdiveClient`) and `AppState` / `SoundFeedbackEngine` (`XdiveApp`).
public final class ActorAudioPreferencesStore: ObservableObject {
    public static let shared = ActorAudioPreferencesStore()
    public static let storageKey = "xdive.actorAudioLevels.v1"

    private let defaults: UserDefaults
    @Published public private(set) var levelsByActorID: [String: ActorAudioLevels]

    /// Optional live bridge notified whenever any actor's Voice or Sound Effects levels change.
    public var onActorAudioChanged: ((_ actor: ActorSeen, _ levels: ActorAudioLevels) -> Void)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ActorAudioLevels].self, from: data) {
            self.levelsByActorID = decoded
        } else {
            self.levelsByActorID = [:]
        }
    }

    public static func normalizedKey(for actorID: String) -> String {
        actorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func levels(for actorID: String, fallbackVoiceMuted: Bool = false) -> ActorAudioLevels {
        let key = Self.normalizedKey(for: actorID)
        if var stored = levelsByActorID[key] {
            if fallbackVoiceMuted && !stored.voiceMuted {
                stored.voiceMuted = true
            }
            return stored
        }
        return ActorAudioLevels(voiceMuted: fallbackVoiceMuted)
    }

    public func setLevels(_ levels: ActorAudioLevels, for actorID: String, actor: ActorSeen? = nil) {
        let key = Self.normalizedKey(for: actorID)
        let clamped = ActorAudioLevels(
            voiceMuted: levels.voiceMuted,
            voiceVolume: levels.voiceVolume,
            sfxMuted: levels.sfxMuted,
            sfxVolume: levels.sfxVolume
        )
        levelsByActorID[key] = clamped
        persist()
        if let actor {
            onActorAudioChanged?(actor, clamped)
        }
    }

    func toggleVoice(_ actor: ActorSeen, fallbackMuted: Bool = false) {
        var current = levels(for: actor.id, fallbackVoiceMuted: fallbackMuted)
        current.voiceMuted = !current.isVoiceEffectivelyMuted
        if !current.voiceMuted && current.voiceVolume <= 0.01 { current.voiceVolume = 1 }
        setLevels(current, for: actor.id, actor: actor)
    }

    public func syncVoiceMuted(_ muted: Bool, for actorID: String) {
        let key = Self.normalizedKey(for: actorID)
        var current = levelsByActorID[key] ?? .default
        guard current.voiceMuted != muted else { return }
        current.voiceMuted = muted
        levelsByActorID[key] = current
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(levelsByActorID) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - Frameless Native Glass Hover Live-Glance Card

/// Sleek, frameless 0-click hover preview card shown when hovering any actor chip for `>= 180ms`.
/// Displays the actor's live identity & status, a real live window thumbnail (when available) OR
/// a clean native Live Activity Projection (never a blank/black rectangle), and interactive actions
/// including a compact inline Voice + Sound Effects mixer.
public struct ActorHoverGlanceCard: View {
    public static let minWidth: CGFloat = 210
    public static let maxWidth: CGFloat = 300
    public static let horizontalPadding: CGFloat = 12
    public static let previewWidth: CGFloat = maxWidth - (horizontalPadding * 2)
    public static let previewHeight: CGFloat = 148

    public let actor: ActorSeen
    public var avatarKey: String?
    public var connectedNames: Set<String>
    public var needsAttention: Bool
    public var speechLevel: Double
    public var thumbnail: CGImage?
    /// A live picture is on its way: its place is there already, so the card opens at its full size.
    public var awaitsPicture: Bool
    /// What you circled or drew, when the card is open to ask about it.
    var about: String?
    /// What stands in its box by itself. That's never a draft of yours.
    var beginning: String?
    public var windowAppName: String?
    public var windowTitle: String?
    public var hasVirtualDisplay: Bool
    /// Canonical host-computer phrase (`"on this Mac"`, `"on Mac 2"`, etc.) from `ActorScreenTruth`.
    public var computerLabel: String?
    public var computerSymbol: String
    /// Canonical screen-ownership flag; when explicitly `false`, the preview slot is strictly omitted.
    public var hasOwnScreen: Bool?
    public var registry: ActorSurfaceProviderRegistry
    public var installedHarnesses: [InstalledHarnessItem]
    public var loadingHarnesses: Bool
    public var inviteCopied: Bool
    public var isMuted: Bool
    public var openInPresented: Binding<Bool>?
    public var messageExpanded: Binding<Bool>?
    public var audioMixerExpanded: Binding<Bool>?
    public var isDraggingAudioSlider: Binding<Bool>?
    public var onLoadHarnesses: (() -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onToggleMute: ((ActorSeen) -> Void)?
    public var onToggleCursorVisibility: ((ActorSeen) -> Void)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onRenameInline: ((ActorSeen, String) -> Void)?
    public var onViewSurface: ((ActorSeen) -> Void)?
    /// Given only for a card that stays until you close it or leave it.
    public var onClose: (() -> Void)?
    public var renamingExpanded: Binding<Bool>?
    /// The hover group of the "Open in" list, when whoever shows the card also has to close that list.
    public var openInGroup: ScreenLookHoverPopoverGroup?
    /// The sets of faces are unfolded under this AI's face.
    public var characterExpanded: Binding<Bool>?

    @StateObject private var ownOpenInGroup = ScreenLookHoverPopoverGroup.xdive()
    @ObservedObject private var audioStore: ActorAudioPreferencesStore
    @ObservedObject private var cursorVisibilityStore: CursorSettings
    @StateObject private var voiceDictation = LosslessVoiceDictationController()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.livingAvatarStatic) private var avatarStatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var fallbackOpenIn = false
    @ViewState private var fallbackMessage = false
    @ViewState private var fallbackAudioMixer = false
    @ViewState private var fallbackDraggingSlider = false
    @ViewState private var fallbackRenaming = false
    @ViewState private var fallbackCharacter = false
    @ViewState private var renameDraft = ""
    @ViewState private var messageDraft = ""
    /// What you had begun to write to each AI, so a card that closes loses none of it.
    @MainActor static var drafts: [String: String] = [:]
    /// Who has a cursor because of what they do now. Their card never says the opposite.
    @MainActor static var isAtWork: (ActorSeen) -> Bool = { _ in false }
    /// The AI you are saying a message to, and what ends that. What you said is kept.
    @MainActor static var hearing: (id: String, stop: () -> String)? { didSet { if hearing != nil { beginsToHear.send() } } }
    @MainActor static let beginsToHear = PassthroughSubject<Void, Never>()

    /// Whoever it is.
    @MainActor public static func stopHearing() { stopHearing(hearing?.id) }

    @MainActor static func stopHearing(_ id: String?) {
        guard let now = hearing, now.id == id else { return }
        hearing = nil
        let said = now.stop()
        guard !said.isEmpty else { return }
        drafts[now.id] = drafts[now.id].map { "\($0) \(said)" } ?? said
        kept.send(now.id)
    }

    /// What you said and nobody got. It comes back beside what you may have begun to write since, never over it.
    @MainActor static func keep(_ said: String, for id: String) {
        guard !said.isEmpty, drafts[id]?.contains(said) != true else { return }
        drafts[id] = [said, drafts[id]].compactMap(\.self).joined(separator: "\n")
        kept.send(id)
    }
    @MainActor static let kept = PassthroughSubject<String, Never>()

    /// What you sent leaves the box. What you wrote on meanwhile stays in it.
    @MainActor static func went(_ said: String, to id: String) -> String {
        var left = drafts[id] ?? ""
        if let sent = left.range(of: said, options: .backwards) { left.removeSubrange(sent) }
        left = left.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts[id] = left.isEmpty ? nil : left
        return left
    }
    @ViewState private var sending = false
    @ViewState private var sentNotice = false
    @ViewState private var sendError: String? = nil
    @FocusState private var composerFocused: Bool
    @FocusState private var renameFieldFocused: Bool

    public init(
        actor: ActorSeen,
        avatarKey: String? = nil,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        speechLevel: Double = 0,
        thumbnail: CGImage? = nil,
        awaitsPicture: Bool = false,
        about: String? = nil,
        beginning: String? = nil,
        windowAppName: String? = nil,
        windowTitle: String? = nil,
        hasVirtualDisplay: Bool = false,
        computerLabel: String? = nil,
        computerSymbol: String = "laptopcomputer",
        hasOwnScreen: Bool? = nil,
        registry: ActorSurfaceProviderRegistry = .shared,
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        isMuted: Bool = false,
        openInPresented: Binding<Bool>? = nil,
        messageExpanded: Binding<Bool>? = nil,
        audioMixerExpanded: Binding<Bool>? = nil,
        isDraggingAudioSlider: Binding<Bool>? = nil,
        renamingExpanded: Binding<Bool>? = nil,
        openInGroup: ScreenLookHoverPopoverGroup? = nil,
        characterExpanded: Binding<Bool>? = nil,
        audioStore: ActorAudioPreferencesStore = .shared,
        cursorVisibilityStore: CursorSettings = .shared,
        onLoadHarnesses: (() -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onToggleMute: ((ActorSeen) -> Void)? = nil,
        onToggleCursorVisibility: ((ActorSeen) -> Void)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onRenameInline: ((ActorSeen, String) -> Void)? = nil,
        onViewSurface: ((ActorSeen) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.actor = actor
        self.avatarKey = avatarKey
        self.connectedNames = connectedNames
        self.needsAttention = needsAttention
        self.speechLevel = speechLevel
        self.thumbnail = thumbnail
        self.awaitsPicture = awaitsPicture
        self.about = about
        self.beginning = beginning
        self.windowAppName = windowAppName
        self.windowTitle = windowTitle
        self.hasVirtualDisplay = hasVirtualDisplay
        self.computerLabel = computerLabel
        self.computerSymbol = computerSymbol
        self.hasOwnScreen = hasOwnScreen
        self.registry = registry
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self.isMuted = isMuted
        self.openInPresented = openInPresented
        self.messageExpanded = messageExpanded
        self.audioMixerExpanded = audioMixerExpanded
        self.isDraggingAudioSlider = isDraggingAudioSlider
        self.renamingExpanded = renamingExpanded
        self.openInGroup = openInGroup
        self.characterExpanded = characterExpanded
        self._audioStore = ObservedObject(wrappedValue: audioStore)
        self._cursorVisibilityStore = ObservedObject(wrappedValue: cursorVisibilityStore)
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onToggleMute = onToggleMute
        self.onToggleCursorVisibility = onToggleCursorVisibility
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onRenameInline = onRenameInline
        self.onViewSurface = onViewSurface
        self.onClose = onClose
    }

    private var hasInteractiveActions: Bool {
        onOpenIn != nil || onSendMessage != nil || onToggleMute != nil || onToggleCursorVisibility != nil || onInvite != nil || onLeave != nil || onViewSurface != nil
    }

    public var projection: ActorHoverGlanceProjection {
        ActorHoverGlanceProjection.make(
            for: actor,
            connectedNames: connectedNames,
            needsAttention: needsAttention,
            windowAppName: windowAppName,
            windowTitle: windowTitle,
            hasLiveThumbnail: thumbnail != nil,
            hasVirtualDisplay: hasVirtualDisplay,
            hasOwnScreen: hasOwnScreen,
            computerLabel: computerLabel,
            computerSymbol: computerSymbol,
            registry: registry
        )
    }

    /// What it does now, when neither its chat's name nor its picture says so.
    nonisolated static func doing(_ work: String?, title: String?, hasPicture: Bool, isAtWork: Bool = false) -> String? {
        let work = work?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !work.isEmpty, !["connected live", "standing by", "on the call", "ready on their own workspace"].contains(work.lowercased()) else {
            return hasPicture || isAtWork ? nil : "Resting"
        }
        return work.lowercased() == title?.lowercased() ? nil : work
    }

    public var body: some View {
        let model = projection
        let outerShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let previewShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let resolvedKey = avatarKey ?? model.spokenName
        // The logos show what it runs on. This is the same in words, for whoever wants to know exactly.
        let runsOn = [model.providerDisplayName, actor.model?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        // With Reduce Motion nothing moves: a change of size happens at once.
        let motion = reduceMotion || Theme.Motion.reduce ? nil : Theme.Motion.snappy
        let allowsPicture = hasOwnScreen ?? true
        let effectiveThumbnail: CGImage? = allowsPicture ? thumbnail : nil
        let effectiveAwaitsPicture = allowsPicture && awaitsPicture
        let hasPicture = effectiveThumbnail != nil || effectiveAwaitsPicture
        let wide = hasPicture || (messageExpanded ?? $fallbackMessage).wrappedValue

        VStack(alignment: .leading, spacing: 10) {
            // 1. Canonical 3-icon Screen Look identity header:
            //    [Avatar] ⫘ [Harness] ⫘ [Model] + inline-renameable Agent Name + Session Thread Name + what it does now
            let hm = ActiveActors.harnessAndModel(for: actor)
            let sessionTitle = ActiveActors.cleanedSessionTitle(for: actor)
            let isRenamingBinding = renamingExpanded ?? $fallbackRenaming
            HStack(spacing: 10) {
                ActorIdentityStack(
                    actorId: resolvedKey,
                    size: 28,
                    status: model.status,
                    speechLevel: model.status == .speaking ? speechLevel : 0,
                    provider: model.providerSlug,
                    harness: hm.harness,
                    model: hm.model
                )
                .overlay(alignment: .leading) { faceButton(name: model.spokenName) }
                .xdiveTooltip(runsOn.isEmpty ? nil : runsOn)

                VStack(alignment: .leading, spacing: 2) {
                    if isRenamingBinding.wrappedValue {
                        HStack(spacing: 4) {
                            TextField("Agent name", text: $renameDraft)
                                .textFieldStyle(.plain)
                                .font(Theme.Typography.body.weight(.semibold))
                                .foregroundStyle(Theme.Palette.ink)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Theme.Palette.glassWell)
                                )
                                .focused($renameFieldFocused)
                                .onSubmit {
                                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty {
                                        onRenameInline?(actor, trimmed)
                                    }
                                    isRenamingBinding.wrappedValue = false
                                }
                            ScreenLookTactileButton(
                                symbol: "checkmark",
                                variant: .subtle,
                                tint: Theme.Palette.landed,
                                accessibilityLabelText: "Save name",
                                action: {
                                    let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty {
                                        onRenameInline?(actor, trimmed)
                                    }
                                    isRenamingBinding.wrappedValue = false
                                }
                            )
                        }
                    } else {
                        HStack(spacing: 5) {
                            Text(model.spokenName)
                                .font(Theme.Typography.body.weight(.semibold))
                                .foregroundStyle(Theme.Palette.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if onRenameInline != nil || onRename != nil {
                                ScreenLookTactileButton(
                                    symbol: "pencil",
                                    variant: .subtle,
                                    tooltip: "Rename \(model.spokenName)",
                                    accessibilityLabelText: "Rename \(model.spokenName)",
                                    action: {
                                        if onRenameInline != nil {
                                            renameDraft = model.spokenName
                                            isRenamingBinding.wrappedValue = true
                                            renameFieldFocused = true
                                        } else {
                                            onRename?(actor)
                                        }
                                    }
                                )
                            }
                        }
                    }

                    if let host = model.computerLabel {
                        HStack(spacing: 4) {
                            Image(systemName: model.computerSymbol)
                                .font(.system(size: 10, weight: .medium))
                            Text(host)
                                .font(Theme.Typography.caption)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(Theme.Palette.ink3)
                    }

                    if let sessionTitle {
                        Text(sessionTitle)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(Theme.Palette.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    let plainWork = ActiveActors.plainActivity(actor.working_on)
                    let activeDoing = ActiveActors.activityLine(for: actor, needsAttention: needsAttention)
                    let fallbackDoing = model.computerLabel == nil
                        ? Self.doing(plainWork, title: sessionTitle, hasPicture: hasPicture, isAtWork: Self.isAtWork(actor))
                        : (model.status == .idle ? nil : Self.doing(plainWork, title: sessionTitle, hasPicture: hasPicture, isAtWork: Self.isAtWork(actor)))
                    let resolvedDoing: String? = {
                        let candidate = activeDoing ?? fallbackDoing
                        if model.computerLabel != nil, candidate?.caseInsensitiveCompare("Resting") == .orderedSame {
                            return nil
                        }
                        return candidate
                    }()
                    if let doing = resolvedDoing {
                        Text(doing)
                            .font(Theme.Typography.caption.weight(model.status == .needsYou ? .semibold : .regular))
                            .foregroundStyle(model.status == .needsYou ? Theme.Palette.ink : Theme.Palette.ink2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)
            }
            .padding(.trailing, onClose == nil ? 0 : ScreenLookControlMetrics.height + ScreenLookControlMetrics.gap)
            .contentShape(Rectangle())
            .onTapGesture {
                if !isRenamingBinding.wrappedValue {
                    onViewSurface?(actor)
                }
            }

            // 2. Adaptive visual surface: real live desktop/window frame scaled to FIT (never cropping off
            //    browser edges), clickable to open the live surface. Strictly omitted when actor has no own screen.
            if (characterExpanded ?? $fallbackCharacter).wrappedValue {
                AvatarCharacterPicker(actor: actor, width: Self.previewWidth) {
                    (characterExpanded ?? $fallbackCharacter).wrappedValue = false
                }
            } else if let cgImage = effectiveThumbnail {
                let imageRatio = CGFloat(max(1, cgImage.width)) / CGFloat(max(1, cgImage.height))
                let boxRatio = Self.previewWidth / Self.previewHeight
                let fillsPreview = max(imageRatio / boxRatio, boxRatio / imageRatio) <= 1.22
                ZStack(alignment: .bottomLeading) {
                    Color(.sRGB, red: 0.08, green: 0.082, blue: 0.09, opacity: 1)
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: fillsPreview ? .fill : .fit)
                        .frame(width: Self.previewWidth, height: Self.previewHeight)

                    if let caption = model.windowCaption {
                        LinearGradient(
                            colors: [Color.clear, Color.black.opacity(0.72)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 36)
                        .overlay(alignment: .bottomLeading) {
                            Text(caption)
                                .font(Theme.Typography.caption.weight(.medium))
                                .foregroundStyle(Color.white.opacity(0.94))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 6)
                        }
                    }
                }
                .frame(width: Self.previewWidth, height: Self.previewHeight)
                .clipShape(previewShape)
                .overlay {
                    previewShape.strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.09),
                        lineWidth: 1
                    )
                }
                .contentShape(previewShape)
                .onTapGesture {
                    onViewSurface?(actor)
                }
            } else if effectiveAwaitsPicture {
                Color.clear
                    .overlay {
                        if let app = hm.harness ?? hm.model {
                            ProviderLogoView(provider: app, size: 32).opacity(0.5)
                        }
                    }
                    .frame(width: Self.previewWidth, height: Self.previewHeight)
            }

            // 3. 0-click canonical action row (Open in / Surface / Message / Voice+SFX Mixer / Kick)
            if hasInteractiveActions {
                hoverActionSection(shortName: model.spokenName, onCall: model.isOnCall)
            }
        }
        .padding(Self.horizontalPadding)
        // A picture or a message box takes the full width. The panel is sized from the card, so the card never takes its
        // width from the panel: one that did would stay narrow and cut its picture off at the sides.
        .frame(minWidth: wide ? Self.maxWidth : Self.minWidth, maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: !wide, vertical: true)
        .overlay(alignment: .topTrailing) {
            if let onClose {
                ScreenLookTactileButton(symbol: "xmark", variant: .subtle, tooltip: "Close", tooltipShortcut: "esc", accessibilityLabelText: "Close", action: onClose)
                    .padding(Self.horizontalPadding)
            }
        }
        .animation(motion, value: thumbnail != nil)
        .animation(motion, value: hasPicture)
        .animation(motion, value: (messageExpanded ?? $fallbackMessage).wrappedValue)
        .animation(motion, value: (audioMixerExpanded ?? $fallbackAudioMixer).wrappedValue)
        .background(cardBackground(outerShape: outerShape))
        .clipShape(outerShape)
        .overlay(outerShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.75))
        .accessibilityElement(children: .contain)
        .accessibilityLabel([model.spokenName, runsOn, model.statusLabel].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// A click on the face itself (not on the logos beside it) unfolds the sets of faces, where a choice can be kept.
    @ViewBuilder
    private func faceButton(name: String) -> some View {
        if AvatarStyleStore.shared.keepCharacter != nil {
            let open = characterExpanded ?? $fallbackCharacter
            Button {
                if !open.wrappedValue {
                    (messageExpanded ?? $fallbackMessage).wrappedValue = false
                    (audioMixerExpanded ?? $fallbackAudioMixer).wrappedValue = false
                    (openInPresented ?? $fallbackOpenIn).wrappedValue = false
                }
                open.wrappedValue.toggle()
            } label: {
                Color.clear.frame(width: 28, height: 28).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Change \(name)'s face")
        }
    }

    @ViewBuilder
    private func hoverActionSection(shortName: String, onCall: Bool) -> some View {
        let openInBinding = openInPresented ?? $fallbackOpenIn
        let messageBinding = messageExpanded ?? $fallbackMessage
        let audioBinding = audioMixerExpanded ?? $fallbackAudioMixer
        let draggingBinding = isDraggingAudioSlider ?? $fallbackDraggingSlider
        let levels = audioStore.levels(for: actor.id, fallbackVoiceMuted: isMuted)
        let allMuted = levels.isAllMuted
        let voiceMuted = levels.isVoiceEffectivelyMuted
        let sfxMuted = levels.isSfxEffectivelyMuted
        let write = { (isOpen: Bool) in
            withAnimation(Theme.Motion.snappy) {
                messageBinding.wrappedValue = isOpen
                if isOpen { audioBinding.wrappedValue = false }
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if onOpenIn != nil {
                    OpenInButton(
                        actorName: actor.name,
                        shortName: shortName,
                        harnesses: installedHarnesses,
                        loading: loadingHarnesses,
                        isPresented: openInBinding,
                        group: openInGroup ?? ownOpenInGroup,
                        onLoad: onLoadHarnesses,
                        onChatHere: onSendMessage == nil ? nil : { write(true) }
                    ) { chosen in
                        onOpenIn?(actor, chosen)
                    }
                }

                if let onViewSurface {
                    let hasScreen = hasOwnScreen ?? (thumbnail != nil || awaitsPicture)
                    ScreenLookTactileButton(
                        symbol: "rectangle.inset.filled.on.rectangle",
                        variant: .subtle,
                        tooltip: hasScreen ? "Open \(shortName)'s screen" : "Open \(shortName)",
                        accessibilityLabelText: hasScreen ? "Open \(shortName)'s screen" : "Open \(shortName)",
                        action: { onViewSurface(actor) }
                    )
                }

                if onSendMessage != nil {
                    ScreenLookTactileButton(
                        symbol: "bubble.left",
                        variant: .subtle,
                        isOpen: messageBinding.wrappedValue,
                        tooltip: "Message \(shortName)",
                        accessibilityLabelText: "Message \(shortName)",
                        action: { write(!messageBinding.wrappedValue) }
                    )
                }

                if onToggleMute != nil {
                    ScreenLookTactileButton(
                        symbol: allMuted ? "speaker.slash.fill" : (voiceMuted || sfxMuted ? "speaker.wave.1.fill" : "speaker.wave.2"),
                        variant: .subtle,
                        isActive: allMuted,
                        isOpen: audioBinding.wrappedValue,
                        tint: allMuted ? Theme.Palette.cutaway : nil,
                        tooltip: audioBinding.wrappedValue ? nil : ActorAudioCopy.speakerTooltip(shortName: shortName, isMuted: allMuted),
                        accessibilityLabelText: ActorAudioCopy.speakerTooltip(shortName: shortName, isMuted: allMuted),
                        action: {
                            let next = !audioBinding.wrappedValue
                            if next {
                                TooltipController.shared.dismiss()
                            }
                            withAnimation(Theme.Motion.snappy) {
                                audioBinding.wrappedValue = next
                                if next { messageBinding.wrappedValue = false }
                            }
                        }
                    )
                }

                // Per-agent on-screen cursor visibility toggle (`eye` / `eye.slash`, persisted per actor ID).
                let cursorVisible = cursorVisibilityStore.isShown(actor.lastingKey)
                let actorHidden = !cursorVisible
                let eyeTooltip = ActorCursorVisibilityCopy.eyeTooltip(
                    shortName: shortName,
                    isActorHidden: actorHidden,
                    showAllCursors: cursorVisibilityStore.showsEverybody
                )
                ScreenLookTactileButton(
                    symbol: cursorVisible ? "eye" : "eye.slash",
                    variant: .subtle,
                    isActive: !cursorVisible,
                    tint: !cursorVisible ? Theme.Palette.cutaway : nil,
                    tooltip: eyeTooltip,
                    accessibilityLabelText: cursorVisible ? "Hide \(shortName) cursor" : "Show \(shortName) cursor",
                    action: {
                        cursorVisibilityStore.toggle(actor.lastingKey)
                        onToggleCursorVisibility?(actor)
                    }
                )

                if onCall || actor.rests == true {
                    if let onLeave {
                        ScreenLookTactileButton(
                            title: "Kick",
                            variant: .subtle,
                            tooltip: "Kick \(shortName) from this live call",
                            accessibilityLabelText: "Kick \(shortName) from call",
                            action: { onLeave(actor) }
                        )
                    } else if let onRename {
                        ScreenLookTactileButton(
                            title: "Rename",
                            variant: .subtle,
                            tooltip: "Rename \(actor.name)",
                            action: { onRename(actor) }
                        )
                    }
                } else if let onInvite {
                    ScreenLookTactileButton(
                        title: inviteCopied ? "Copied invite" : "Invite",
                        variant: .subtle,
                        tooltip: "Copy 1-line call invite and attach installed harnesses",
                        accessibilityLabelText: inviteCopied ? "Copied invite" : "Invite \(shortName) to call",
                        action: { onInvite(actor) }
                    )
                }
            }
            .fixedSize()

            if audioBinding.wrappedValue, onToggleMute != nil {
                actorAudioMixerPanel(
                    shortName: shortName,
                    levels: levels,
                    draggingBinding: draggingBinding
                )
                .clipped()
                .transition(.opacity)
            }

            if messageBinding.wrappedValue, onSendMessage != nil {
                hoverMessageComposer(shortName: shortName, messageBinding: messageBinding)
                    .clipped()
                    .transition(.opacity)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func actorAudioMixerPanel(
        shortName: String,
        levels: ActorAudioLevels,
        draggingBinding: Binding<Bool>
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let voiceBinding = Binding<Double>(
            get: { levels.voiceMuted ? 0 : levels.voiceVolume },
            set: { nextVal in
                var updated = audioStore.levels(for: actor.id, fallbackVoiceMuted: isMuted)
                let wasMuted = updated.isVoiceEffectivelyMuted
                updated.voiceVolume = max(0, min(1, nextVal))
                updated.voiceMuted = nextVal <= 0.001
                audioStore.setLevels(updated, for: actor.id, actor: actor)
                if audioStore.onActorAudioChanged == nil, updated.isVoiceEffectivelyMuted != wasMuted {
                    onToggleMute?(actor)
                }
            }
        )
        let sfxBinding = Binding<Double>(
            get: { levels.sfxMuted ? 0 : levels.sfxVolume },
            set: { nextVal in
                var updated = audioStore.levels(for: actor.id, fallbackVoiceMuted: isMuted)
                updated.sfxVolume = max(0, min(1, nextVal))
                updated.sfxMuted = nextVal <= 0.001
                audioStore.setLevels(updated, for: actor.id, actor: actor)
            }
        )

        VStack(alignment: .leading, spacing: 7) {
            // Voice channel
            HStack(spacing: 7) {
                ScreenLookTactileButton(
                    symbol: levels.isVoiceEffectivelyMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    variant: .subtle,
                    isActive: levels.isVoiceEffectivelyMuted,
                    tint: levels.isVoiceEffectivelyMuted ? Theme.Palette.cutaway : nil,
                    tooltip: levels.isVoiceEffectivelyMuted ? "Unmute \(shortName)'s voice" : "Mute \(shortName)'s voice",
                    accessibilityLabelText: levels.isVoiceEffectivelyMuted ? "Unmute \(shortName) voice" : "Mute \(shortName) voice",
                    action: {
                        audioStore.toggleVoice(actor, fallbackMuted: isMuted)
                        if audioStore.onActorAudioChanged == nil {
                            onToggleMute?(actor)
                        }
                    }
                )

                Text("Voice")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.ink2)
                    .frame(width: 38, alignment: .leading)
                    .lineLimit(1)

                ScreenLookTactileSlider(
                    value: voiceBinding,
                    in: 0...1,
                    compact: true,
                    muted: levels.isVoiceEffectivelyMuted,
                    accessibilityLabel: "\(shortName) voice volume",
                    onEditingChanged: { dragging in
                        draggingBinding.wrappedValue = dragging
                    }
                )

                Text(levels.isVoiceEffectivelyMuted ? "Off" : "\(Int((levels.voiceVolume * 100).rounded()))%")
                    .font(Theme.Typography.mono.monospacedDigit())
                    .foregroundStyle(levels.isVoiceEffectivelyMuted ? Theme.Palette.ink3 : Theme.Palette.ink2)
                    .frame(width: 32, alignment: .trailing)
                    .lineLimit(1)
            }

            // Sound Effects channel
            HStack(spacing: 7) {
                ScreenLookTactileButton(
                    symbol: levels.isSfxEffectivelyMuted ? "bell.slash.fill" : "bell.fill",
                    variant: .subtle,
                    isActive: levels.isSfxEffectivelyMuted,
                    tint: levels.isSfxEffectivelyMuted ? Theme.Palette.cutaway : nil,
                    tooltip: levels.isSfxEffectivelyMuted ? "Unmute \(shortName)'s sound effects" : "Mute \(shortName)'s sound effects",
                    accessibilityLabelText: levels.isSfxEffectivelyMuted ? "Unmute \(shortName) sound effects" : "Mute \(shortName) sound effects",
                    action: {
                        var updated = audioStore.levels(for: actor.id, fallbackVoiceMuted: isMuted)
                        let nextMuted = !updated.isSfxEffectivelyMuted
                        updated.sfxMuted = nextMuted
                        if !nextMuted && updated.sfxVolume <= 0.01 {
                            updated.sfxVolume = 0.72
                        }
                        audioStore.setLevels(updated, for: actor.id, actor: actor)
                    }
                )

                Text("Effects")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.Palette.ink2)
                    .frame(width: 38, alignment: .leading)
                    .lineLimit(1)

                ScreenLookTactileSlider(
                    value: sfxBinding,
                    in: 0...1,
                    compact: true,
                    muted: levels.isSfxEffectivelyMuted,
                    accessibilityLabel: "\(shortName) sound effects volume",
                    onEditingChanged: { dragging in
                        draggingBinding.wrappedValue = dragging
                    }
                )

                Text(levels.isSfxEffectivelyMuted ? "Off" : "\(Int((levels.sfxVolume * 100).rounded()))%")
                    .font(Theme.Typography.mono.monospacedDigit())
                    .foregroundStyle(levels.isSfxEffectivelyMuted ? Theme.Palette.ink3 : Theme.Palette.ink2)
                    .frame(width: 32, alignment: .trailing)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(shape.fill(Theme.Palette.glassWell))
    }

    private func appendHoverDictatedText(_ spoken: String) {
        let clean = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let existing = messageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        messageDraft = existing.isEmpty ? clean : "\(existing) \(clean)"
    }

    private func hoverBorderlessWellFill(focused: Bool = false, lifted: Bool = false) -> Color {
        if colorScheme == .dark {
            if focused { return Color.white.opacity(0.095) }
            return lifted ? Color.white.opacity(0.11) : Color.white.opacity(0.07)
        } else {
            if focused { return Color.black.opacity(0.06) }
            return lifted ? Color.black.opacity(0.07) : Color.black.opacity(0.045)
        }
    }

    @ViewBuilder
    private func hoverMessageComposer(shortName: String, messageBinding: Binding<Bool>) -> some View {
        let trayRadius: CGFloat = 16
        let railInset: CGFloat = 8 // same rail as PopoverView peerComposerTray (16 tray - 8 inset = 8 button corner)
        let ask = about.map { "Ask \(shortName) about \($0)…" } ?? "Message \(shortName)…"
        // The box itself says that the message went.
        let placeholder = sentNotice ? "Sent." : ask
        let canSend = !messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending

        let submitText: (String) -> Void = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !sending, let onSendMessage else { return }
            sending = true
            sendError = nil
            let target = actor
            Task { @MainActor in
                let ok = await onSendMessage(target, trimmed)
                sending = false
                if ok {
                    messageDraft = Self.went(trimmed, to: target.id)
                    AccessibilityNotification.Announcement("Sent.").post()
                    guard messageDraft.isEmpty else { return }
                    sentNotice = true
                    try? await Task.sleep(for: .milliseconds(900))
                    sentNotice = false
                    guard messageDraft.isEmpty else { return }
                    withAnimation(Theme.Motion.snappy) {
                        messageBinding.wrappedValue = false
                    }
                } else {
                    sendError = "Could not deliver message to \(shortName)."
                }
            }
        }

        let submitDraft = {
            submitText(messageDraft)
        }

        VStack(alignment: .leading, spacing: 5) {
            if voiceDictation.isListening && !voiceDictation.partialText.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.Palette.canopy.opacity(0.85))
                        .padding(.top, 2)
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(voiceDictation.partialText)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.Palette.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Color.clear.frame(height: 1).id("hover-voice-tail")
                            }
                        }
                        .frame(maxHeight: 54)
                        .onChange(of: voiceDictation.partialText) { _, _ in
                            proxy.scrollTo("hover-voice-tail", anchor: .bottom)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: trayRadius, style: .continuous)
                        .fill(hoverBorderlessWellFill(focused: false, lifted: false))
                )
                .transition(.opacity)
            }

            if let voiceErr = voiceDictation.errorText, !voiceErr.isEmpty {
                Text(voiceErr)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.Palette.cutaway)
                    .padding(.horizontal, 4)
            } else if let sendError, !sendError.isEmpty {
                Text(sendError)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.Palette.cutaway)
                    .padding(.horizontal, 4)
            }

            // Exact duplicate of the Mac menu popover borderless Liquid Glass composer tray
            // (16pt tray, 8pt symmetric rail inset, ScreenLookTactileButton controls, 0px stroke border, voice + multi-line)
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if avatarStatic {
                        Text(messageDraft.isEmpty ? placeholder : messageDraft)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(messageDraft.isEmpty ? Theme.Palette.ink3 : Theme.Palette.ink)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    } else {
                        ZStack(alignment: .topLeading) {
                            if messageDraft.isEmpty {
                                Text(placeholder)
                                    .font(.system(size: 13.5, weight: .regular))
                                    .foregroundStyle(sentNotice ? Theme.Palette.ink2 : Theme.Palette.ink3)
                                    .allowsHitTesting(false)
                            }
                            TextField("", text: $messageDraft, axis: .vertical)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(Theme.Palette.ink)
                                .lineLimit(1...4)
                                .focused($composerFocused)
                                .disabled(sending)
                                .onSubmit {
                                    if canSend { submitDraft() }
                                }
                                .onKeyPress(keys: [.return]) { press in
                                    if press.modifiers.contains(.shift) {
                                        return .ignored
                                    }
                                    if canSend {
                                        submitDraft()
                                        return .handled
                                    }
                                    return .ignored
                                }
                                .accessibilityLabel(placeholder)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
                .onAppear {
                    if messageDraft.isEmpty, let begun = Self.drafts[actor.id] ?? beginning { messageDraft = begun }
                }
                .onChange(of: messageDraft) { _, text in
                    Self.drafts[actor.id] = text.isEmpty || text == beginning ? nil : text
                }
                .onReceive(Self.kept) { id in
                    if id == actor.id { messageDraft = Self.drafts[id] ?? messageDraft }
                }

                // Bottom action rail INSIDE the borderless Liquid Glass composer tray
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    if voiceDictation.isListening {
                        // Left: [✕] Cancel dictation
                        ScreenLookTactileButton(
                            symbol: "xmark",
                            variant: .subtle,
                            tooltip: "Cancel",
                            accessibilityLabelText: "Cancel dictation",
                            action: { voiceDictation.cancel() }
                        )

                        // Center: Live glowing silk-thread wave ribbon (tap to insert into draft)
                        VoiceWaveView(
                            level: voiceDictation.audioLevel,
                            bands: voiceDictation.audioBands,
                            frozen: avatarStatic
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: ScreenLookControlMetrics.height)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let spoken = voiceDictation.finishAndCommit()
                            appendHoverDictatedText(spoken)
                            composerFocused = true
                        }
                        .tooltip("Stop, and edit it first")
                        .accessibilityLabel("Stop, and edit it first")
                        .accessibilityAddTraits(.isButton)

                        // Right: [↑] Finish dictating and send immediately
                        ScreenLookTactileButton(
                            symbol: "arrow.up",
                            variant: .primary,
                            tooltip: "Send",
                            accessibilityLabelText: "Finish dictating and send to \(shortName)",
                            action: {
                                let spoken = voiceDictation.finishAndCommit()
                                appendHoverDictatedText(spoken)
                                submitText(messageDraft)
                            }
                        )
                    } else {
                        Spacer(minLength: 6)

                        // Right-1: [🎙] Local on-device voice dictation (exact duplicate of Mac menu popover)
                        ScreenLookTactileButton(
                            symbol: "mic.fill",
                            variant: .subtle,
                            tooltip: "Dictate",
                            accessibilityLabelText: "Dictate message to \(shortName)",
                            action: {
                                sendError = nil
                                voiceDictation.onAutoCommit = { rescued in
                                    appendHoverDictatedText(rescued)
                                }
                                let dictation = voiceDictation
                                Self.hearing = (actor.id, { dictation.finishAndCommit() })  // from the press on, closing the box ends it
                                dictation.start()
                            }
                        )
                        .disabled(sending)

                        // Right-2: [↑] Send button
                        ScreenLookTactileButton(
                            symbol: sentNotice ? "checkmark" : "arrow.up",
                            variant: canSend || sentNotice ? .primary : .subtle,
                            isBusy: sending,
                            accessibilityLabelText: "Send message to \(shortName)",
                            action: submitDraft
                        )
                        .disabled(!canSend)
                    }
                }
                .padding(.horizontal, railInset)
                .padding(.bottom, railInset)
                .padding(.top, 2)
            }
            .background(
                RoundedRectangle(cornerRadius: trayRadius, style: .continuous)
                    .fill(hoverBorderlessWellFill(focused: composerFocused, lifted: false))
            )
        }
        .animation(Theme.Motion.snappy, value: voiceDictation.isListening)
        .onAppear {
            DispatchQueue.main.async {
                composerFocused = true
            }
        }
        .onChange(of: voiceDictation.isListening) { _, on in
            let dictation = voiceDictation
            if on {
                Self.hearing = (actor.id, { dictation.finishAndCommit() })
            } else if Self.hearing?.id == actor.id {
                Self.hearing = nil
            }
        }
        .onChange(of: voiceDictation.errorText) { _, wrong in
            if wrong != nil, Self.hearing?.id == actor.id { Self.hearing = nil }
        }
        .onDisappear { Self.stopHearing(actor.id) }
    }

    @ViewBuilder
    private func cardBackground(outerShape: RoundedRectangle) -> some View {
        let sheenColors: [Color] = colorScheme == .dark
            ? [Color.white.opacity(0.05), Color.white.opacity(0.015), Color.clear]
            : [Color.white.opacity(0.45), Color.white.opacity(0.12), Color.clear]
        let rimTop: Double = colorScheme == .dark ? 0.55 : 0.85
        let rimMid: Double = colorScheme == .dark ? 0.18 : 0.35

        ZStack(alignment: .top) {
            outerShape.fill(Theme.Palette.surface)
            outerShape.fill(Theme.Palette.popoverGlassBacking)
            outerShape.fill(LinearGradient(colors: sheenColors, startPoint: .top, endPoint: .bottom))
            LinearGradient(
                stops: [
                    .init(color: Theme.Palette.glassRim.opacity(rimTop), location: 0.0),
                    .init(color: Theme.Palette.glassRim.opacity(rimMid), location: 0.20),
                    .init(color: Color.clear, location: 0.45),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .clipShape(outerShape)
    }
}

// MARK: - Frameless Hover Panel Placement & Demand-Tiered Controller

/// Pure, deterministic Quartz <-> AppKit placement calculator for the hover live-glance panel.
/// Prefers placing cleanly below the hovered chip (directly under the menu-bar popover footer),
/// flipping cleanly above near the bottom screen edge, and clamping strictly inside `visibleFrameQuartz`.
public struct ActorHoverGlancePlacement: Equatable, Sendable {
    public static let anchorGap: CGFloat = 0
    public static let screenEdgeMargin: CGFloat = 10

    public let cardFrameQuartz: CGRect
    /// As big as the card. A window takes every press inside it, so one with room for a shadow lay over the face the card
    /// belongs to and took the press meant for it. macOS draws the shadow, and lets presses through there.
    public let panelFrameAppKit: CGRect
    public let flippedAbove: Bool

    public static func compute(
        cardSize: CGSize,
        anchorQuartzRect: CGRect,
        visibleFrameQuartz: CGRect,
        mainDisplayHeight: CGFloat,
        edgeMargin: CGFloat = screenEdgeMargin,
        avoiding arrow: CGRect = .null
    ) -> ActorHoverGlancePlacement {
        let minX = visibleFrameQuartz.minX + edgeMargin
        let maxX = visibleFrameQuartz.maxX - edgeMargin - cardSize.width
        let rawX = (anchorQuartzRect.midX - cardSize.width * 0.5).rounded()
        let clampedX = minX <= maxX ? min(max(rawX, minX), maxX) : visibleFrameQuartz.minX

        let belowY = (anchorQuartzRect.maxY + anchorGap).rounded()
        let aboveY = (anchorQuartzRect.minY - anchorGap - cardSize.height).rounded()
        let minY = visibleFrameQuartz.minY + edgeMargin
        let maxY = visibleFrameQuartz.maxY - edgeMargin - cardSize.height

        let flipped: Bool
        let chosenY: CGFloat
        if belowY <= maxY {
            flipped = false
            chosenY = max(minY, belowY)
        } else if aboveY >= minY {
            flipped = true
            chosenY = min(maxY, aboveY)
        } else {
            flipped = aboveY >= minY
            chosenY = minY <= maxY ? min(max(belowY, minY), maxY) : visibleFrameQuartz.minY
        }

        var cardQuartz = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
        // When the window flips above the name, leave the tip visible on its own side.
        if cardQuartz.intersects(arrow) {
            let x = arrow.midX > anchorQuartzRect.midX ? arrow.minX - cardSize.width : arrow.maxX
            if x >= minX, x <= maxX, x < anchorQuartzRect.maxX, x + cardSize.width > anchorQuartzRect.minX {
                cardQuartz.origin.x = x
            }
        }
        let panelAppKit = CGRect(x: cardQuartz.minX, y: mainDisplayHeight - cardQuartz.maxY, width: cardQuartz.width, height: cardQuartz.height)
        return ActorHoverGlancePlacement(
            cardFrameQuartz: cardQuartz,
            panelFrameAppKit: panelAppKit,
            flippedAbove: flipped
        )
    }
}

/// Observable state backing `ActorHoverGlanceController`.
public final class ActorHoverGlanceState: ObservableObject {
    @Published public var actor: ActorSeen?
    @Published public var avatarKey: String?
    @Published public var connectedNames: Set<String> = []
    @Published public var needsAttention: Bool = false
    @Published public var speechLevel: Double = 0
    @Published public var thumbnail: CGImage?
    @Published var awaitsPicture = false
    @Published var about: String?
    @Published var beginning: String?
    @Published public var windowAppName: String?
    @Published public var windowTitle: String?
    @Published public var hasVirtualDisplay: Bool = false
    @Published public var computerLabel: String?
    @Published public var computerSymbol: String = "laptopcomputer"
    @Published public var hasOwnScreen: Bool = false
    @Published public var isPresented: Bool = false
    @Published public var installedHarnesses: [InstalledHarnessItem] = []
    @Published public var loadingHarnesses: Bool = false
    @Published public var inviteCopied: Bool = false
    @Published public var mutedActorIDs: Set<String> = []
    @Published public var openInPresented: Bool = false
    @Published public var messageExpanded: Bool = false
    @Published public var audioMixerExpanded: Bool = false
    @Published public var isDraggingAudioSlider: Bool = false
    @Published public var renamingExpanded: Bool = false
    /// The card sits above its AI and grows upward; otherwise below it, growing downward.
    @Published public var flippedAbove: Bool = false
    @Published public var characterExpanded: Bool = false
    /// You opened it with a click, so it stays for a while and has a close button. A card that came by hovering goes by itself.
    @Published var openedByClick = false

    public var isInteracting: Bool { messageExpanded || isChoosing }

    var isChoosing: Bool { openInPresented || audioMixerExpanded || isDraggingAudioSlider || renamingExpanded || characterExpanded }

    /// You have begun something here. A click on a cursor opens the message box by itself, so an empty one is not that.
    @MainActor var isInUse: Bool {
        let hasBegun = actor.map { ActorHoverGlanceCard.drafts[$0.id] != nil } ?? false
        return isChoosing || messageExpanded && (hasBegun || ActorHoverGlanceCard.hearing.map { $0.id == actor?.id } ?? false)
    }

    public init() {}

    public func reset() {
        isPresented = false
        actor = nil
        avatarKey = nil
        thumbnail = nil
        awaitsPicture = false
        about = nil
        beginning = nil
        windowAppName = nil
        windowTitle = nil
        hasVirtualDisplay = false
        computerLabel = nil
        computerSymbol = "laptopcomputer"
        hasOwnScreen = false
        needsAttention = false
        speechLevel = 0
        openInPresented = false
        messageExpanded = false
        audioMixerExpanded = false
        isDraggingAudioSlider = false
        renamingExpanded = false
        characterExpanded = false
        openedByClick = false
    }
}

final class ActorHoverGlancePanel: NSPanel, TooltipBoundary {
    var cursorFrame: CGRect = .null

    func tooltipAnchor(_ control: CGRect) -> CGRect {
        let card = CGRect(x: frame.minX, y: CGDisplayBounds(CGMainDisplayID()).height - frame.maxY, width: frame.width, height: frame.height)
        return card.union(cursorFrame).union(control)
    }

    private(set) lazy var follow = WindowFit(self)
    var allowKeyWindow: Bool = false

    init(
        contentRect: CGRect,
        panelLevel: NSWindow.Level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = panelLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        setAccessibilityIdentifier("xdive.actorHoverGlancePanel")
    }

    override var canBecomeKey: Bool { allowKeyWindow }
    override var canBecomeMain: Bool { false }
}

private struct ActorHoverGlanceHostView: View {
    @ObservedObject var state: ActorHoverGlanceState
    let registry: ActorSurfaceProviderRegistry
    let cursorVisibilityStore: CursorSettings
    let onCardSizeChange: (CGSize) -> Void
    let onCardHoverChanged: (Bool) -> Void
    let onInteractionChanged: (Bool) -> Void
    let onLoadHarnesses: ((ActorSeen) -> Void)?
    let onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    let onSendMessage: ((ActorSeen, String) async -> Bool)?
    let onToggleMute: ((ActorSeen) -> Void)?
    let onToggleCursorVisibility: ((ActorSeen) -> Void)?
    let onInvite: ((ActorSeen) -> Void)?
    let onLeave: ((ActorSeen) -> Void)?
    let onRename: ((ActorSeen) -> Void)?
    let onRenameInline: ((ActorSeen, String) -> Void)?
    let onViewSurface: ((ActorSeen) -> Void)?
    let onClose: () -> Void
    let openInGroup: ScreenLookHoverPopoverGroup

    var body: some View {
        Group {
            if let actor = state.actor {
                ActorHoverGlanceCard(
                    actor: actor,
                    avatarKey: state.avatarKey,
                    connectedNames: state.connectedNames,
                    needsAttention: state.needsAttention,
                    speechLevel: state.speechLevel,
                    thumbnail: state.thumbnail,
                    awaitsPicture: state.awaitsPicture,
                    about: state.about,
                    beginning: state.beginning,
                    windowAppName: state.windowAppName,
                    windowTitle: state.windowTitle,
                    hasVirtualDisplay: state.hasVirtualDisplay,
                    computerLabel: state.computerLabel,
                    computerSymbol: state.computerSymbol,
                    hasOwnScreen: state.hasOwnScreen,
                    registry: registry,
                    installedHarnesses: state.installedHarnesses,
                    loadingHarnesses: state.loadingHarnesses,
                    inviteCopied: state.inviteCopied,
                    isMuted: state.mutedActorIDs.contains(actor.id) || state.mutedActorIDs.contains(actor.name.lowercased()),
                    openInPresented: $state.openInPresented,
                    messageExpanded: $state.messageExpanded,
                    audioMixerExpanded: $state.audioMixerExpanded,
                    isDraggingAudioSlider: $state.isDraggingAudioSlider,
                    renamingExpanded: $state.renamingExpanded,
                    openInGroup: openInGroup,
                    characterExpanded: $state.characterExpanded,
                    cursorVisibilityStore: cursorVisibilityStore,
                    onLoadHarnesses: { onLoadHarnesses?(actor) },
                    onOpenIn: onOpenIn,
                    onSendMessage: onSendMessage,
                    onToggleMute: onToggleMute,
                    onToggleCursorVisibility: onToggleCursorVisibility,
                    onInvite: onInvite,
                    onLeave: onLeave,
                    onRename: onRename,
                    onRenameInline: onRenameInline,
                    onViewSurface: onViewSurface,
                    onClose: state.openedByClick ? onClose : nil
                )
                .onHover { hovering in
                    onCardHoverChanged(hovering)
                }
                .onChange(of: state.openInPresented) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                .onChange(of: state.messageExpanded) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                .onChange(of: state.audioMixerExpanded) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                .onChange(of: state.isDraggingAudioSlider) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                .onChange(of: state.renamingExpanded) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                .onChange(of: state.characterExpanded) { _, _ in
                    onInteractionChanged(state.isInteracting)
                }
                // A message box or the sound mixer takes the place of the faces.
                .onChange(of: state.messageExpanded || state.audioMixerExpanded) { _, other in
                    if other { state.characterExpanded = false }
                }
                .background(GeometryReader { g in
                    Color.clear.preference(key: HoverGlanceCardSizeKey.self, value: g.size)
                })
            }
        }
        // While the card grows or shrinks, the edge next to its AI stays still.
        .hangsInItsWindow(state.flippedAbove ? .bottom : .top)
        .onPreferenceChange(HoverGlanceCardSizeKey.self) { size in
            guard size.width > 10, size.height > 10 else { return }
            onCardSizeChange(size)
        }
    }
}

private struct HoverGlanceCardSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

/// Manages 0-click hover dwell (`>= 180ms`), demand-tiered off-main-thread thumbnail capture (`glance` tier),
/// and the frameless click-through floating preview panel.
@MainActor
public final class ActorHoverGlanceController: ObservableObject {
    public let state = ActorHoverGlanceState()
    public let registry: ActorSurfaceProviderRegistry
    public let cursorVisibilityStore: CursorSettings
    /// Canonical surface hub queried for `screenTruth(for:)` and live thumbnails.
    public var surfaceHub: ActorSurfaceStreamHub = .shared
    public var panelLevel: NSWindow.Level { didSet { if panelLevel != oldValue { panel?.level = panelLevel } } }
    /// Light or dark. Nil: as this Mac is.
    public var appearance: NSAppearance?
    public var hoverDelayMs: Int
    public var dismissGraceMs: Int
    /// Injectable thumbnail capturer (defaults to `ActorSurfaceGlanceCapturer.captureThumbnail`).
    public var captureSnapshot: @Sendable (ActorSeen, Int) async -> ActorGlanceSnapshot?
    private let usesCustomCapturer: Bool
    /// Optional 0-click interactive action handlers embedded right inside the hover popover.
    public var onLoadHarnesses: ((ActorSeen) -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onToggleMute: ((ActorSeen) -> Void)?
    public var onToggleCursorVisibility: ((ActorSeen) -> Void)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onRenameInline: ((ActorSeen, String) -> Void)?
    public var onViewSurface: ((ActorSeen) -> Void)?

    private var panel: ActorHoverGlancePanel?
    private var unseenWatch: AnyCancellable?
    private weak var hostingViewRef: NSHostingView<AnyView>?
    private var anchorRect: CGRect?
    weak var attachedCursor: LiveCursor? {
        didSet {
            if let attachedCursor, panel != nil { showOrUpdatePanel(anchorRect: attachedCursor.nameFrame) }
        }
    }

    /// Read the same measured name and position that draw the cursor, even while its words change.
    func followCursor() {
        guard let cursor = attachedCursor, state.actor?.id == cursor.actor.id else { return }
        let anchor = cursor.nameFrame
        guard anchor != anchorRect, !anchor.isNull else { return }
        anchorRect = anchor
        if panel != nil { showOrUpdatePanel(anchorRect: anchor) }
    }
    private var lastCardSize = CGSize(width: ActorHoverGlanceCard.minWidth, height: 100)
    /// The hover group of the open card's "Open in" list, so the list closes with its card.
    private var openInGroup: ScreenLookHoverPopoverGroup?
    /// The last live picture of each AI, so its card opens at full size the next time instead of growing again.
    private var pictures: [String: ActorGlanceSnapshot] = [:]
    /// The AIs whose window had nothing to show.
    private var blank: Set<String> = []
    /// The windows of the last look, taken while the pointer comes to rest: they tell whether a picture will come.
    private var windows: [ActorSurfaceWindowCandidate] = []
    private var lastLook: ContinuousClock.Instant?
    var listWindows: @Sendable () async -> [ActorSurfaceWindowCandidate] = { await ActorSurfaceGlanceCapturer.windows() }
    private var pendingHoverActorID: String?
    private var isPointerInsideCard: Bool = false
    private var dwellTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var pointerWatchTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    /// A card you opened with a click has nobody who says that your pointer left, so it watches for that itself.
    private var closeWatchTask: Task<Void, Never>?
    private var closeMonitors: [Any] = []
    private var scrollMonitor: Any?
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }

    public var isPresented: Bool { state.isPresented }
    public var windowNumber: Int? { panel?.windowNumber }
    /// Tests place real panels without putting them on the person's screen.
    var ordersPanelFront = true
    var panelFrame: CGRect? { panel?.frame }
    var window: NSWindow? { panel }
    var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    public func setVisibleToCapture(_ on: Bool) {
        _ = on
        panel?.sharingType = .readOnly
    }

    public init(
        registry: ActorSurfaceProviderRegistry = .shared,
        cursorVisibilityStore: CursorSettings = .shared,
        panelLevel: NSWindow.Level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2),
        hoverDelayMs: Int? = nil,
        dismissGraceMs: Int? = nil,
        captureSnapshot: (@Sendable (ActorSeen, Int) async -> ActorGlanceSnapshot?)? = nil
    ) {
        self.registry = registry
        self.cursorVisibilityStore = cursorVisibilityStore
        self.panelLevel = panelLevel
        self.hoverDelayMs = hoverDelayMs ?? registry.hoverDelayMs
        self.dismissGraceMs = dismissGraceMs ?? max(450, registry.dismissGraceMs)
        self.usesCustomCapturer = captureSnapshot != nil
        self.captureSnapshot = captureSnapshot ?? { actor, maxEdge in
            await ActorSurfaceGlanceCapturer.captureThumbnail(for: actor, maxEdgePx: maxEdge)
        }
        // The card is all that shows that it hears them. Hidden together with xdive, it closes.
        unseenWatch = NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification).map { $0.object as? NSWindow }
            .merge(with: ActorHoverGlanceCard.beginsToHear.map { [weak self] _ in self?.panel as NSWindow? })
            .sink { [weak self] window in
                MainActor.assumeIsolated {
                    guard let self, let panel = self.panel, window === panel, !self.isSeen(panel),
                          let hearing = ActorHoverGlanceCard.hearing, hearing.id == self.state.actor?.id else { return }
                    self.dismissImmediately()
                }
            }
    }

    deinit {
        dwellTask?.cancel()
        dismissTask?.cancel()
        captureTask?.cancel()
        closeWatchTask?.cancel()
        scrollMonitor.map(NSEvent.removeMonitor)
    }

    /// Presents the exact `ActorHoverGlanceCard` immediately (0ms delay) when clicking or right-clicking
    /// an on-screen persistent agent cursor pill, optionally expanding and focusing the inline message composer.
    public func presentImmediately(
        actor: ActorSeen,
        avatarKey: String? = nil,
        anchorRect: CGRect?,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        speechLevel: Double = 0,
        expandMessage: Bool = false,
        openPanelWindow: Bool = true,
        screenTruth: ActorScreenTruth? = nil
    ) {
        dismissTask?.cancel()
        dismissTask = nil
        dwellTask?.cancel()
        dwellTask = nil
        pendingHoverActorID = actor.id
        state.openedByClick = true

        presentNow(
            actor: actor,
            avatarKey: avatarKey,
            anchorRect: anchorRect,
            connectedNames: connectedNames,
            needsAttention: needsAttention,
            speechLevel: speechLevel,
            expandMessage: expandMessage,
            openPanelWindow: openPanelWindow,
            screenTruth: screenTruth
        )
        if expandMessage {
            interactionChanged(true)
        }
        // It was a click, not a hover: nobody will call `endHover`.
        pendingHoverActorID = nil
        watchForClose()
    }

    /// Unfolds every character there is, as a click on the face does.
    func chooseCharacter() {
        state.messageExpanded = false
        state.characterExpanded = true
        interactionChanged(true)
    }

    // MARK: Closing a card you opened with a click

    /// It closes on Escape, on a click elsewhere, and once your pointer has left it, unless you have begun something in it.
    private func watchForClose() {
        stopWatchingForClose()
        let openedAt = pointer()
        // With the box open you may move your hand to the keyboard first.
        let grace = Duration.milliseconds(max(0, dismissGraceMs) * (state.messageExpanded ? 3 : 1))
        closeWatchTask = Task { @MainActor [weak self] in
            var awaySince: ContinuousClock.Instant?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, self.state.isPresented else { return }
                let now = self.pointer()
                let isNear = hypot(now.x - openedAt.x, now.y - openedAt.y) <= Self.stillNear || self.isOnCard(now)
                guard !isNear, !self.state.isInUse else { awaySince = nil; continue }
                let since = awaySince ?? .now
                awaySince = since
                if since.duration(to: .now) >= grace { return self.dismissImmediately() }
            }
        }
        // Clicks and keys in other apps. They only pass by: the app in front still gets them.
        let elsewhere = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            let isKey = event.type == .keyDown, key = isKey ? event.keyCode : 0
            MainActor.assumeIsolated { isKey ? self?.pressed(key: key) : self?.clicked(in: nil) }
        }
        let here = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            let isKey = event.type == .keyDown, key = isKey ? event.keyCode : 0, window = event.window
            MainActor.assumeIsolated { isKey ? self?.pressed(key: key) : self?.clicked(in: window) }
            return event
        }
        closeMonitors = [elsewhere, here].compactMap { $0 }
    }

    private func stopWatchingForClose() {
        closeWatchTask?.cancel()
        closeWatchTask = nil
        closeMonitors.forEach(NSEvent.removeMonitor)
        closeMonitors = []
    }

    /// `window` is one of xdive's own, or nil for another app's. The card's list and the file chooser belong to the card.
    func clicked(in window: NSWindow?) {
        guard state.isPresented else { return }
        if let window, window === panel || window is NSSavePanel || state.openInPresented { return }
        dismissImmediately()
    }

    /// The faces move away under it, and then it would lie beside somebody else. What you have begun in it stays.
    func scrolled(in window: NSWindow?) {
        if !state.isInteracting { clicked(in: window) }
    }

    func pressed(key: UInt16) {
        guard state.isPresented, key == Keys.escapeKeyCode else { return }
        dismissImmediately()
    }

    private func isOnCard(_ point: CGPoint) -> Bool {
        if let panel, panel.frame.insetBy(dx: -4, dy: -4).contains(point) { return true }
        guard let anchorRect else { return false }
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: anchorRect.minX, y: mainH - anchorRect.maxY, width: anchorRect.width, height: anchorRect.height)
            .insetBy(dx: -4, dy: -4).contains(point)
    }

    private static let stillNear: CGFloat = 24

    /// Once a frame while a card is open. It writes only what changed, since every write draws the card and the cursors again,
    /// and the voice level only while this AI speaks, the only time the card shows it.
    func keepUp(level: Double, connected: Set<String>) {
        let heard = state.actor?.speaking == true ? level : 0
        if state.speechLevel != heard { state.speechLevel = heard }
        if state.connectedNames != connected { state.connectedNames = connected }
    }

    /// Starts the `>= 180ms` hover dwell timer for `actor`. If another agent's card is already
    /// visible, it closes and this agent's own card opens at this agent, with no second dwell.
    public func beginHover(
        actor: ActorSeen,
        avatarKey: String? = nil,
        anchorRect: CGRect?,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        speechLevel: Double = 0,
        openPanelWindow: Bool = true,
        screenTruth: ActorScreenTruth? = nil,
        isStillThere: @escaping @MainActor () -> Bool = { true }
    ) {
        dismissTask?.cancel()
        dismissTask = nil
        dwellTask?.cancel()
        dwellTask = nil
        pendingHoverActorID = actor.id
        if usesCustomCapturer && screenTruth == nil {
            lookForWindows()
        }

        if state.isPresented {
            if state.actor?.id != actor.id { state.openedByClick = false }
            presentNow(
                actor: actor,
                avatarKey: avatarKey,
                anchorRect: anchorRect,
                connectedNames: connectedNames,
                needsAttention: needsAttention,
                speechLevel: speechLevel,
                openPanelWindow: openPanelWindow,
                screenTruth: screenTruth
            )
            return
        }

        let delay = max(0, hoverDelayMs)
        let targetID = actor.id
        dwellTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard let self, !Task.isCancelled, self.pendingHoverActorID == targetID, isStillThere() else { return }
            self.presentNow(
                actor: actor,
                avatarKey: avatarKey,
                anchorRect: anchorRect,
                connectedNames: connectedNames,
                needsAttention: needsAttention,
                speechLevel: speechLevel,
                openPanelWindow: openPanelWindow,
                screenTruth: screenTruth
            )
        }
    }

    /// Ends hover for `actorID`, cancelling any pending dwell immediately or starting a hover-bridge grace timer.
    public func endHover(actorID: String) {
        if pendingHoverActorID == actorID {
            pendingHoverActorID = nil
            dwellTask?.cancel()
            dwellTask = nil
        }

        guard state.isPresented, state.actor?.id == actorID else { return }
        // Always arm a lightweight real-cursor watchdog so macOS missed `.onHover(false)` events never leave the hover card hanging.
        startPointerWatchdog()
        let mouseAppKit = NSEvent.mouseLocation
        if let p = panel, p.frame.insetBy(dx: -4, dy: -4).contains(mouseAppKit) {
            return
        }
        if let ar = anchorRect {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let chipAppKit = CGRect(x: ar.minX, y: mainH - ar.maxY, width: ar.width, height: ar.height)
            if chipAppKit.insetBy(dx: -4, dy: -4).contains(mouseAppKit) {
                return
            }
        }
        scheduleDismissIfUnfocused()
    }

    /// Keeps the hover card open while the pointer rests inside the card itself,
    /// and starts the hover-bridge grace timer when the pointer leaves the card.
    public func cardHoverChanged(_ hovering: Bool) {
        isPointerInsideCard = hovering
        if hovering {
            dismissTask?.cancel()
            dismissTask = nil
        } else if state.isPresented, pendingHoverActorID == nil, !state.isInteracting, closeWatchTask == nil {
            scheduleDismissIfUnfocused()
        }
    }

    public func interactionChanged(_ interacting: Bool) {
        let needsKeyboard = state.messageExpanded || state.renamingExpanded || state.characterExpanded
        panel?.allowKeyWindow = needsKeyboard
        if state.audioMixerExpanded {
            TooltipController.shared.dismiss()
        }
        if needsKeyboard, ordersPanelFront {
            panel?.makeKeyAndOrderFront(nil)
        }
        if interacting {
            dismissTask?.cancel()
            dismissTask = nil
        } else if state.isPresented, pendingHoverActorID == nil, !isPointerInsideCard, closeWatchTask == nil {
            scheduleDismissIfUnfocused()
        }
        DispatchQueue.main.async { [weak self] in
            self?.refreshPanelFittingSize()
        }
    }

    private func refreshPanelFittingSize() {
        guard let hosting = hostingViewRef else { return }
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        guard fitted.width > 10, fitted.height > 10 else { return }
        reposition(cardSize: CGSize(
            width: max(ActorHoverGlanceCard.minWidth, ceil(fitted.width)),
            height: max(60, ceil(fitted.height))
        ))
    }

    private func startPointerWatchdog() {
        pointerWatchTask?.cancel()
        pointerWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, self.state.isPresented else { return }
                if self.state.isInteracting { continue }
                let mouseAppKit = NSEvent.mouseLocation
                let inPanel = self.panel.map { $0.frame.insetBy(dx: -4, dy: -4).contains(mouseAppKit) } ?? false
                var inChip = false
                if let ar = self.anchorRect {
                    let mainH = CGDisplayBounds(CGMainDisplayID()).height
                    let chipAppKit = CGRect(x: ar.minX, y: mainH - ar.maxY, width: ar.width, height: ar.height)
                    inChip = chipAppKit.insetBy(dx: -4, dy: -4).contains(mouseAppKit)
                }
                if !inPanel && !inChip {
                    self.isPointerInsideCard = false
                    self.pendingHoverActorID = nil
                    self.dismissImmediately()
                    return
                }
            }
        }
    }

    private func scheduleDismissIfUnfocused() {
        dismissTask?.cancel()
        let grace = max(0, dismissGraceMs)
        dismissTask = Task { @MainActor [weak self] in
            if grace > 0 {
                try? await Task.sleep(for: .milliseconds(grace))
            }
            guard let self,
                  !Task.isCancelled,
                  self.pendingHoverActorID == nil,
                  !self.isPointerInsideCard,
                  !self.state.isInteracting else { return }
            self.dismissImmediately()
        }
    }

    /// Immediately closes the hover card and cancels any pending dwell or capture tasks.
    public func dismissImmediately() {
        ActorHoverGlanceCard.stopHearing(state.actor?.id)
        pendingHoverActorID = nil
        isPointerInsideCard = false
        dwellTask?.cancel()
        dwellTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        pointerWatchTask?.cancel()
        pointerWatchTask = nil
        captureTask?.cancel()
        captureTask = nil
        stopWatchingForClose()
        scrollMonitor.map(NSEvent.removeMonitor)
        scrollMonitor = nil

        closePanel()
        attachedCursor = nil
        anchorRect = nil
        state.reset()
    }

    /// A card belongs to one agent: its panel never outlives a move to another agent.
    private func closePanel() {
        openInGroup?.dismissAll(recordWarmTimestamp: false)
        openInGroup = nil
        panel?.orderOut(nil)
        // Let go of the old card at once: it watches the same state, and would report its own size for the next AI.
        panel?.contentView = nil
        panel = nil
        hostingViewRef = nil
        isPointerInsideCard = false
    }

    private func presentNow(
        actor: ActorSeen,
        avatarKey: String?,
        anchorRect: CGRect?,
        connectedNames: Set<String>,
        needsAttention: Bool,
        speechLevel: Double,
        expandMessage: Bool = false,
        openPanelWindow: Bool,
        screenTruth: ActorScreenTruth? = nil
    ) {
        let switchedActor = state.actor?.id != actor.id
        if switchedActor { closePanel() }
        attachedCursor = nil
        self.anchorRect = anchorRect
        let truth = screenTruth ?? surfaceHub.screenTruth(for: actor)
        let enforceTruth = !usesCustomCapturer || screenTruth != nil
        state.actor = actor
        state.avatarKey = avatarKey
        state.connectedNames = connectedNames
        state.needsAttention = needsAttention
        state.speechLevel = speechLevel
        state.computerLabel = truth.computerLabel
        state.computerSymbol = truth.computerSymbol
        if enforceTruth {
            state.hasOwnScreen = truth.hasOwnScreen
        }
        if switchedActor {
            if enforceTruth && !truth.hasOwnScreen {
                pictures[actor.id] = nil
                show(nil)
                state.awaitsPicture = false
            } else {
                show(pictures[actor.id])
                let expectsPicture = enforceTruth ? truth.hasOwnScreen : willShowAPicture(of: actor)
                state.awaitsPicture = state.thumbnail == nil && !blank.contains(actor.id) && expectsPicture
                if !enforceTruth {
                    state.hasOwnScreen = state.thumbnail != nil || state.awaitsPicture
                }
            }
            state.openInPresented = false
            state.messageExpanded = false
            state.audioMixerExpanded = false
            state.isDraggingAudioSlider = false
            state.renamingExpanded = false
            state.characterExpanded = false
            onLoadHarnesses?(actor)
        }
        // Before the card is measured, so a box that opens with it is part of its first picture.
        if expandMessage {
            state.audioMixerExpanded = false
            state.openInPresented = false
            state.characterExpanded = false
            state.messageExpanded = true
        }
        state.isPresented = true
        if scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let window = event.window
                MainActor.assumeIsolated { self?.scrolled(in: window) }
                return event
            }
        }

        if openPanelWindow, let anchorRect {
            showOrUpdatePanel(anchorRect: anchorRect)
        }

        if enforceTruth && !truth.hasOwnScreen {
            captureTask?.cancel()
            captureTask = nil
        } else if switchedActor || state.thumbnail == nil {
            startGlanceCapture(for: actor)
        }
    }

    private func startGlanceCapture(for actor: ActorSeen) {
        captureTask?.cancel()
        let actorID = actor.id
        let maxEdge = registry.glanceMaxEdgePx
        let useCustom = usesCustomCapturer
        let customCapturer = captureSnapshot
        let hub = surfaceHub
        captureTask = Task { @MainActor [weak self] in
            let snapshot: ActorGlanceSnapshot?
            if useCustom {
                snapshot = await Task.detached(priority: .utility) {
                    await customCapturer(actor, maxEdge)
                }.value
            } else {
                snapshot = await ActorSurfaceGlanceCapturer.captureThumbnail(for: actor, maxEdgePx: maxEdge, hub: hub)
            }
            guard let self, !Task.isCancelled, self.state.isPresented, self.state.actor?.id == actorID else {
                return
            }
            self.pictures[actorID] = snapshot
            if snapshot == nil { self.blank.insert(actorID) } else { self.blank.remove(actorID) }
            if !self.usesCustomCapturer {
                self.state.hasOwnScreen = snapshot != nil || self.surfaceHub.screenTruth(for: actor).hasOwnScreen
            } else {
                self.state.hasOwnScreen = snapshot != nil
            }
            self.show(snapshot)
        }
    }

    private func lookForWindows() {
        if let lastLook, lastLook.duration(to: .now) < .seconds(2) { return }
        lastLook = .now
        let list = listWindows
        Task { @MainActor [weak self] in
            let now = await Task.detached(priority: .userInitiated) { await list() }.value
            self?.windows = now
        }
    }

    private func willShowAPicture(of actor: ActorSeen) -> Bool {
        let hub = ActorSurfaceStreamHub.shared
        return hub.desktops.desktop(ownedBy: actor.id) != nil
            || ActorSurfaceGlanceCapturer.window(of: actor, pinned: hub.attachments[actor.id], in: windows) != nil
    }

    private func show(_ picture: ActorGlanceSnapshot?) {
        state.thumbnail = picture?.image
        state.awaitsPicture = false
        state.windowAppName = picture?.appName
        state.windowTitle = picture?.windowTitle
        state.hasVirtualDisplay = picture?.providerID == "virtual_display"
    }

    private func showOrUpdatePanel(anchorRect: CGRect) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let appKitPt = CGPoint(x: anchorRect.midX, y: mainH - anchorRect.midY)
        let screen = screens.first(where: { $0.frame.contains(appKitPt) }) ?? screens[0]
        let vf = screen.visibleFrame
        let visibleQuartz = CGRect(
            x: vf.minX,
            y: mainH - vf.maxY,
            width: vf.width,
            height: vf.height
        )

        func place() -> ActorHoverGlancePlacement {
            ActorHoverGlancePlacement.compute(
                cardSize: lastCardSize,
                anchorQuartzRect: anchorRect,
                visibleFrameQuartz: visibleQuartz,
                mainDisplayHeight: mainH,
                avoiding: attachedCursor?.pointerFrame ?? .null
            )
        }

        // Same agent, card grew or shrank: placed again from the same anchor, so the edge next to the AI stays still
        // and a wider card stays centred on it.
        if let existing = panel {
            let placement = place()
            if state.flippedAbove != placement.flippedAbove { state.flippedAbove = placement.flippedAbove }
            existing.cursorFrame = anchorRect
            existing.follow.fit(placement.panelFrameAppKit)
            return
        }

        let group = ScreenLookHoverPopoverGroup.xdive()
        group.ordersPanelFront = ordersPanelFront
        openInGroup = group
        let hostView = ActorHoverGlanceHostView(
            state: state,
            registry: registry,
            cursorVisibilityStore: cursorVisibilityStore,
            onCardSizeChange: { [weak self] newSize in
                self?.reposition(cardSize: newSize)
            },
            onCardHoverChanged: { [weak self] hovering in
                self?.cardHoverChanged(hovering)
            },
            onInteractionChanged: { [weak self] interacting in
                self?.interactionChanged(interacting)
            },
            onLoadHarnesses: { [weak self] actor in
                self?.onLoadHarnesses?(actor)
            },
            onOpenIn: { [weak self] actor, harness in
                self?.onOpenIn?(actor, harness)
                self?.dismissImmediately()
            },
            onSendMessage: { [weak self] actor, text in
                guard let handler = self?.onSendMessage else { return false }
                return await handler(actor, text)
            },
            onToggleMute: { [weak self] actor in
                self?.onToggleMute?(actor)
            },
            onToggleCursorVisibility: { [weak self] actor in
                self?.onToggleCursorVisibility?(actor)
            },
            onInvite: { [weak self] actor in
                self?.onInvite?(actor)
            },
            onLeave: { [weak self] actor in
                self?.onLeave?(actor)
                self?.dismissImmediately()
            },
            onRename: { [weak self] actor in
                self?.onRename?(actor)
                self?.dismissImmediately()
            },
            onRenameInline: { [weak self] actor, nextName in
                self?.onRenameInline?(actor, nextName)
            },
            onViewSurface: onViewSurface == nil ? nil : { [weak self] actor in
                self?.onViewSurface?(actor)
                self?.dismissImmediately()
            },
            onClose: { [weak self] in self?.dismissImmediately() },
            openInGroup: group
        )
        let hosting = NSHostingView(rootView: ScreenOpener.open("screen:xdive/actor-hover-card") { hostView })
        // Measured before it is placed, so the card opens centred on its agent at its own size.
        let fitted = hosting.fittingSize
        if fitted.width > 10, fitted.height > 10 {
            lastCardSize = fitted
        }
        let placement = place()
        state.flippedAbove = placement.flippedAbove
        let p = ActorHoverGlancePanel(contentRect: placement.panelFrameAppKit, panelLevel: panelLevel)
        p.cursorFrame = anchorRect
        p.appearance = appearance
        hosting.frame = CGRect(origin: .zero, size: placement.panelFrameAppKit.size)
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting
        if ordersPanelFront { p.orderFront(nil) }
        p.follow.redrawShadow()
        self.hostingViewRef = hosting
        self.panel = p
    }

    private func reposition(cardSize: CGSize) {
        let deltaW = abs(cardSize.width - lastCardSize.width)
        let deltaH = abs(cardSize.height - lastCardSize.height)
        guard deltaW > 1.0 || deltaH > 1.0 else { return }
        lastCardSize = cardSize
        guard let anchorRect, panel != nil else { return }
        showOrUpdatePanel(anchorRect: anchorRect)
    }
}

/// Lightweight AppKit anchor that resolves a SwiftUI chip's current Quartz global screen rect on demand.
public final class ActorHoverAnchorBox {
    weak var view: NSView?

    public init() {}

    /// Asked of the mouse itself: on a busy Mac the news that it left comes late.
    @MainActor
    public var isUnderPointer: Bool {
        guard let view, let window = view.window else { return false }
        return window.convertToScreen(view.convert(view.bounds, to: nil)).insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
    }

    @MainActor
    public func quartzScreenRect() -> CGRect? {
        guard let view, let window = view.window else { return nil }
        let inWindow = view.convert(view.bounds, to: nil)
        let onScreenAppKit = window.convertToScreen(inWindow)
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: onScreenAppKit.minX,
            y: mainH - onScreenAppKit.maxY,
            width: onScreenAppKit.width,
            height: onScreenAppKit.height
        )
    }
}

public struct ActorHoverAnchorRepresentable: NSViewRepresentable {
    public let box: ActorHoverAnchorBox

    public init(box: ActorHoverAnchorBox) {
        self.box = box
    }

    public func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.wantsLayer = false
        box.view = v
        return v
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}
