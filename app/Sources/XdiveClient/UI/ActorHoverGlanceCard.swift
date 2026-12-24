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
    private static let excludedBundlePrefixes = ["ai.xdive", "com.apple.dock", "com.apple.WindowManager", "com.apple.controlcenter", "com.apple.notificationcenterui"]
    private static let excludedAppNames: Set<String> = ["xdive", "xdiveapp", "window server", "dock", "control center"]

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
            if let bid = candidate.bundleIdentifier?.lowercased(),
               excludedBundlePrefixes.contains(where: { bid.hasPrefix($0) }) {
                return false
            }
            return true
        }
    }

    /// Computes a deterministic match score between `actor` and an already-eligible `candidate` (`>= 30` qualifies).
    public static func matchScore(for actor: ActorSeen, candidate: ActorSurfaceWindowCandidate) -> Int {
        let context = contextLabel(for: actor).lowercased()
        let hints = appHints(for: actor)
        let short = ActiveActors.shortName(for: actor.name).lowercased()
        let appLower = candidate.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titleLower = candidate.title.lowercased()
        var score = 0

        if context != "workspace", context.count >= 3 {
            if titleLower.contains(context) { score += 60 }
            if appLower.contains(context) { score += 50 }
        }
        if short.count >= 3, !ActiveActors.isBareProviderName(short) {
            if titleLower.contains(short) { score += 45 }
            if appLower.contains(short) { score += 40 }
        }
        for (idx, hint) in hints.enumerated() where !hint.isEmpty {
            if appLower.contains(hint) {
                score += max(20, 42 - idx * 4)
                break
            }
            if titleLower.contains(hint) {
                score += max(12, 24 - idx * 3)
                break
            }
        }
        if score > 0 && candidate.isOnScreen {
            score += 6
        }
        return score
    }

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
    public static func matchBatch(
        for actors: [ActorSeen],
        in candidates: [ActorSurfaceWindowCandidate],
        pinnedWindowIDs: [String: CGWindowID] = [:]
    ) -> [String: ActorSurfaceWindowCandidate] {
        let eligible = eligibleCandidates(from: candidates)
        let byWindowID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.windowID, $0) })

        var assigned: [String: ActorSurfaceWindowCandidate] = [:]
        var claimedWindows: Set<CGWindowID> = []

        // 1. Explicit per-actor window pins always take precedence.
        for actor in actors {
            if let wid = pinnedWindowIDs[actor.id], let cand = byWindowID[wid] {
                assigned[actor.id] = cand
                claimedWindows.insert(wid)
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
        for (idx, actor) in actors.enumerated() where assigned[actor.id] == nil {
            // If an actor had a pinned window that no longer exists, don't silently hijack a random window.
            if pinnedWindowIDs[actor.id] != nil { continue }
            for cand in eligible where !claimedWindows.contains(cand.windowID) {
                let score = matchScore(for: actor, candidate: cand)
                if score >= 30 {
                    pairs.append(ScoredPair(actorIndex: idx, actorID: actor.id, candidate: cand, score: score))
                }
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
/// never steals focus, reuses active live stream frames or attached virtual displays when present,
/// and degrades cleanly to `nil` (Live Activity Projection) when no surface is attached or access is absent.
public enum ActorSurfaceGlanceCapturer {
    public static func captureThumbnail(
        for actor: ActorSeen,
        maxEdgePx: Int = ActorSurfaceProviderRegistry.shared.glanceMaxEdgePx
    ) async -> ActorGlanceSnapshot? {
        // 1. Reuse fresh frame from an already-running Phase S2 stream (0 extra GPU/CPU work).
        let cachedAndAttachment: (ActorGlanceSnapshot?, ActorSurfaceAttachment?, CGDirectDisplayID?) = await MainActor.run {
            let hub = ActorSurfaceStreamHub.shared
            return (hub.latestSnapshot(for: actor.id), hub.attachments[actor.id], hub.desktops.desktop(ownedBy: actor.id)?.displayID)
        }
        if let fresh = cachedAndAttachment.0, !isMostlyBlankOrBlack(fresh.image) {
            return fresh
        }

        guard CGPreflightScreenCaptureAccess() else { return nil }
        guard !Task.isCancelled else { return nil }

        do {
            // 2. If the actor owns an attached off-screen Virtual Display, capture that isolated display directly.
            if let displayID = cachedAndAttachment.2 {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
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
                guard !Task.isCancelled else { return nil }
                return ActorGlanceSnapshot(
                    image: cgImage,
                    appName: "Desktop",
                    windowTitle: "",
                    windowID: 0,
                    providerID: "virtual_display",
                    displayID: displayID
                )
            }

            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard !Task.isCancelled else { return nil }

            guard let matched = window(of: actor, pinned: cachedAndAttachment.1, in: windows(of: content)),
                  let scWindow = content.windows.first(where: { $0.windowID == matched.windowID }) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }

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
            guard !Task.isCancelled else { return nil }
            guard !isMostlyBlankOrBlack(cgImage) else { return nil }

            let trimmedTitle = matched.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return ActorGlanceSnapshot(
                image: cgImage,
                appName: matched.appName,
                windowTitle: trimmedTitle.isEmpty ? nil : trimmedTitle,
                windowID: matched.windowID,
                providerID: "desktop_independent_window",
                displayID: nil
            )
        } catch {
            return nil
        }
    }

    /// The windows AIs could be working in, without a picture of any.
    public static func windows() async -> [ActorSurfaceWindowCandidate] {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return [] }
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
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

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
    public let contextLabel: String
    public let contextIcon: String
    public let activitySummary: String
    public let windowCaption: String?
    public let hasLiveThumbnail: Bool
    public let hintText: String

    public static func make(
        for actor: ActorSeen,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        windowAppName: String? = nil,
        windowTitle: String? = nil,
        hasLiveThumbnail: Bool = false,
        hasVirtualDisplay: Bool = false,
        registry: ActorSurfaceProviderRegistry = .shared
    ) -> ActorHoverGlanceProjection {
        let spoken = ActiveActors.shortName(for: actor.name)
        let hm = ActiveActors.harnessAndModel(for: actor)
        let slug = hm.harness ?? ActiveActors.provider(for: actor)
        let brandName = slug.flatMap { ProviderBrand.resolve($0) }.flatMap { $0 == .custom ? nil : $0.displayName }
        let onCall = ActiveActors.isOnCall(actor, connectedNames: connectedNames)
        let status = ActiveActors.status(for: actor, needsAttention: needsAttention)
        let trimmedWork = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedApp = windowAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let statusLabel: String = {
            switch status {
            case .speaking:
                return "Speaking"
            case .needsYou:
                return "Waiting for you"
            case .working:
                if !trimmedWork.isEmpty { return "Working" }
                return onCall ? "On the call" : "Working"
            case .idle:
                return onCall ? "On the call" : "Standing by"
            }
        }()

        let selectedProvider = registry.selectProvider(
            hasVirtualDisplay: hasVirtualDisplay,
            hasWindow: hasLiveThumbnail && !hasVirtualDisplay,
            isRemotePeer: false,
            screenRecordingGranted: hasLiveThumbnail || hasVirtualDisplay
        )

        let context = ActorSurfaceWindowMatcher.contextLabel(
            for: actor,
            windowAppName: trimmedApp.isEmpty ? nil : trimmedApp
        )

        let contextIcon: String = {
            if hasVirtualDisplay { return "display" }
            if hasLiveThumbnail { return "macwindow" }
            if status == .speaking { return "waveform" }
            let combined = "\(context) \(trimmedWork)".lowercased()
            if combined.contains("http") || combined.contains(".com") || combined.contains(".ai")
                || combined.contains("browser") || combined.contains("dia") || combined.contains("safari")
                || combined.contains("arc") || combined.contains("chrome") {
                return "globe"
            }
            if combined.contains("test") || combined.contains("build") || combined.contains("swift")
                || combined.contains("cargo") || combined.contains("git") || combined.contains("cli")
                || combined.contains("terminal") || combined.contains("script") {
                return "terminal"
            }
            return selectedProvider.icon
        }()

        let activitySummary: String = {
            if !trimmedWork.isEmpty { return trimmedWork }
            if !trimmedTitle.isEmpty { return trimmedTitle }
            if status == .needsYou { return "Waiting for your input before continuing" }
            if status == .speaking { return "Speaking on the live call" }
            return onCall ? "Connected on the live call" : "Ready on their own workspace"
        }()

        let windowCaption: String? = {
            guard hasLiveThumbnail else { return nil }
            if !trimmedApp.isEmpty && !trimmedTitle.isEmpty {
                return "\(trimmedApp) · \(trimmedTitle)"
            }
            if !trimmedApp.isEmpty { return trimmedApp }
            if !trimmedTitle.isEmpty { return trimmedTitle }
            return nil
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
            contextLabel: context,
            contextIcon: contextIcon,
            activitySummary: activitySummary,
            windowCaption: windowCaption,
            hasLiveThumbnail: hasLiveThumbnail,
            hintText: registry.hintText
        )
    }
}

// MARK: - Canonical Screen Look Tactile Slider (`ScreenLookTactileSlider`)

/// Concentric geometry and pure pointer/keyboard math for `ScreenLookTactileSlider`,
/// matching `tools/ui/show/slider/Slider.tsx` 1:1 (concentric recessed tonal track,
/// primary-button-colored active fill, and raised rounded-square tactile handle).
public enum ScreenLookTactileSliderMetrics {
    public static let trackHeight: CGFloat = 8
    public static let trackCornerRadius: CGFloat = 4
    public static let trackFillInset: CGFloat = 1
    public static let fillCornerRadius: CGFloat = Theme.Radius.concentricInner(outer: trackCornerRadius, inset: trackFillInset)
    public static let thumbWidth: CGFloat = 16
    public static let thumbHeight: CGFloat = 18
    public static let thumbCornerRadius: CGFloat = 5
    public static let controlHeight: CGFloat = 22

    public static let compactTrackHeight: CGFloat = 6
    public static let compactTrackCornerRadius: CGFloat = 3
    public static let compactTrackFillInset: CGFloat = 1
    public static let compactFillCornerRadius: CGFloat = Theme.Radius.concentricInner(outer: compactTrackCornerRadius, inset: compactTrackFillInset)
    public static let compactThumbWidth: CGFloat = 14
    public static let compactThumbHeight: CGFloat = 16
    public static let compactThumbCornerRadius: CGFloat = 4
    public static let compactControlHeight: CGFloat = 20

    public static func normalized(value: Double, in range: ClosedRange<Double>) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span.isFinite, span > 0, value.isFinite else { return 0 }
        return min(1.0, max(0.0, (value - range.lowerBound) / span))
    }

    public static func clamped(_ value: Double, in range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    public static func value(
        forLocationX x: CGFloat,
        inWidth width: CGFloat,
        range: ClosedRange<Double>,
        thumbWidth: CGFloat,
        step: Double? = nil
    ) -> Double {
        let travel = max(1, width - thumbWidth)
        let fraction = min(1.0, max(0.0, Double((x - thumbWidth * 0.5) / travel)))
        let raw = range.lowerBound + fraction * (range.upperBound - range.lowerBound)
        if let step, step > 0 {
            let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
            return clamped(snapped, in: range)
        }
        return clamped(raw, in: range)
    }

    public static func thumbOffsetX(normalized: Double, inWidth width: CGFloat, thumbWidth: CGFloat) -> CGFloat {
        let travel = max(0, width - thumbWidth)
        return CGFloat(min(1.0, max(0.0, normalized))) * travel
    }

    public static func fillWidth(normalized: Double, inWidth width: CGFloat, thumbWidth: CGFloat) -> CGFloat {
        let clampedNorm = min(1.0, max(0.0, normalized))
        guard clampedNorm > 0 else { return 0 }
        let thumbCenter = thumbOffsetX(normalized: clampedNorm, inWidth: width, thumbWidth: thumbWidth) + thumbWidth * 0.5
        return min(width, max(0, thumbCenter))
    }

    public static func stepped(value: Double, in range: ClosedRange<Double>, delta: Double) -> Double {
        clamped(value + delta, in: range)
    }
}

/// AppKit pointer-capture view layered over `ScreenLookTactileSlider` so dragging the slider
/// NEVER triggers `NSWindow.isMovableByWindowBackground` window drags and NEVER steals/traps
/// macOS keyboard focus rings.
public final class ScreenLookSliderInteractionNSView: NSView {
    public var isSliderEnabled: Bool = true
    public var onDragBegan: ((CGFloat, CGFloat) -> Void)?
    public var onDragChanged: ((CGFloat, CGFloat) -> Void)?
    public var onDragEnded: ((CGFloat, CGFloat) -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?

    private var isTrackingDrag = false
    private var trackingAreaRef: NSTrackingArea?

    public override var mouseDownCanMoveWindow: Bool { false }
    public override var acceptsFirstResponder: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    public override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    public override func mouseDown(with event: NSEvent) {
        guard isSliderEnabled else { return }
        isTrackingDrag = true
        let localX = convert(event.locationInWindow, from: nil).x
        onDragBegan?(localX, bounds.width)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isSliderEnabled, isTrackingDrag else { return }
        let localX = convert(event.locationInWindow, from: nil).x
        onDragChanged?(localX, bounds.width)
    }

    public override func mouseUp(with event: NSEvent) {
        guard isTrackingDrag else { return }
        isTrackingDrag = false
        let localX = convert(event.locationInWindow, from: nil).x
        onDragEnded?(localX, bounds.width)
    }
}

private struct ScreenLookSliderInteractionOverlay: NSViewRepresentable {
    let isEnabled: Bool
    let onDragBegan: (CGFloat, CGFloat) -> Void
    let onDragChanged: (CGFloat, CGFloat) -> Void
    let onDragEnded: (CGFloat, CGFloat) -> Void
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ScreenLookSliderInteractionNSView {
        let view = ScreenLookSliderInteractionNSView(frame: .zero)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: ScreenLookSliderInteractionNSView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: ScreenLookSliderInteractionNSView) {
        view.isSliderEnabled = isEnabled
        view.onDragBegan = onDragBegan
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onHoverChanged = onHoverChanged
    }
}

/// Canonical native SwiftUI Screen Look Tactile Slider (`tools/ui/show/slider/Slider.tsx` parity):
/// - Recessed tonal track with concentric continuous corner radius
/// - Active filled track tinted in primary button color (`Theme.Palette.canopy`) with button sheen
/// - Crisp rounded-square tactile handle built on `TactileButtonFace` (NEVER a generic stock circle)
/// - AppKit `mouseDownCanMoveWindow == false` capture so dragging NEVER drags the host window
/// - Zero stuck macOS accessibility focus ring (`.focusEffectDisabled()` + `acceptsFirstResponder == false`)
/// - Instant click-to-seek, smooth continuous drag, and VoiceOver adjustable support.
public struct ScreenLookTactileSlider: View {
    @Binding public var value: Double
    public var range: ClosedRange<Double>
    public var step: Double?
    public var compact: Bool
    public var muted: Bool
    public var accessibilityLabel: String
    public var onEditingChanged: ((Bool) -> Void)?

    @ViewState private var isDragging = false
    @ViewState private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    public init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0...1,
        step: Double? = nil,
        compact: Bool = false,
        muted: Bool = false,
        accessibilityLabel: String = "Slider",
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.step = step
        self.compact = compact
        self.muted = muted
        self.accessibilityLabel = accessibilityLabel
        self.onEditingChanged = onEditingChanged
    }

    private var trackHeight: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactTrackHeight : ScreenLookTactileSliderMetrics.trackHeight
    }

    private var trackCornerRadius: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactTrackCornerRadius : ScreenLookTactileSliderMetrics.trackCornerRadius
    }

    private var fillInset: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactTrackFillInset : ScreenLookTactileSliderMetrics.trackFillInset
    }

    private var fillCornerRadius: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactFillCornerRadius : ScreenLookTactileSliderMetrics.fillCornerRadius
    }

    private var thumbWidth: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactThumbWidth : ScreenLookTactileSliderMetrics.thumbWidth
    }

    private var thumbHeight: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactThumbHeight : ScreenLookTactileSliderMetrics.thumbHeight
    }

    private var thumbCornerRadius: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactThumbCornerRadius : ScreenLookTactileSliderMetrics.thumbCornerRadius
    }

    private var controlHeight: CGFloat {
        compact ? ScreenLookTactileSliderMetrics.compactControlHeight : ScreenLookTactileSliderMetrics.controlHeight
    }

    private var keyboardIncrement: Double {
        if let step, step > 0 { return step }
        return max(0.01, (range.upperBound - range.lowerBound) * 0.05)
    }

    private func applyLocationX(_ locationX: CGFloat, inWidth width: CGFloat) {
        let effectiveWidth = max(thumbWidth + 4, width)
        let next = ScreenLookTactileSliderMetrics.value(
            forLocationX: locationX,
            inWidth: effectiveWidth,
            range: range,
            thumbWidth: thumbWidth,
            step: step
        )
        if abs(next - value) > 0.0001 {
            value = next
        }
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let norm = ScreenLookTactileSliderMetrics.normalized(value: value, in: range)
        let trackShape = RoundedRectangle(cornerRadius: trackCornerRadius, style: .continuous)
        let fillShape = RoundedRectangle(cornerRadius: fillCornerRadius, style: .continuous)
        let trackBg: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.085)
        let trackBorder: Color = isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.09)
        let activeFillColor: Color = (muted || !isEnabled) ? Theme.Palette.ink3.opacity(0.38) : Theme.Palette.canopy

        GeometryReader { geo in
            let width = max(thumbWidth + 4, geo.size.width)
            let thumbX = ScreenLookTactileSliderMetrics.thumbOffsetX(normalized: norm, inWidth: width, thumbWidth: thumbWidth)
            let activeWidth = ScreenLookTactileSliderMetrics.fillWidth(normalized: norm, inWidth: width, thumbWidth: thumbWidth)
            let innerFillWidth = max(0, activeWidth - fillInset * 2)

            ZStack(alignment: .leading) {
                // Recessed tonal track with concentric primary-button-colored active fill
                ZStack(alignment: .leading) {
                    trackShape.fill(trackBg)

                    if innerFillWidth > 0 {
                        ZStack {
                            fillShape.fill(activeFillColor)
                            if !muted && isEnabled {
                                fillShape.fill(
                                    LinearGradient(
                                        colors: [Theme.Palette.buttonSheenTop, Theme.Palette.buttonSheenBottom],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                            }
                        }
                        .frame(width: innerFillWidth, height: max(2, trackHeight - fillInset * 2))
                        .padding(.leading, fillInset)
                    }

                    trackShape.strokeBorder(trackBorder, lineWidth: 0.5)
                }
                .frame(width: width, height: trackHeight)
                .clipShape(trackShape)

                // Crisp rounded-square tactile handle matching Screen Look Button face
                TactileButtonFace(
                    primary: false,
                    pressed: isDragging,
                    cornerRadius: thumbCornerRadius
                )
                .frame(width: thumbWidth, height: thumbHeight)
                .scaleEffect(isDragging ? 0.96 : (isHovered ? 1.03 : 1.0))
                .animation(.easeOut(duration: 0.12), value: isDragging)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .offset(x: thumbX)
            }
            .frame(width: width, height: controlHeight, alignment: .leading)
            .contentShape(Rectangle())
            .overlay {
                ScreenLookSliderInteractionOverlay(
                    isEnabled: isEnabled,
                    onDragBegan: { x, viewWidth in
                        guard isEnabled else { return }
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        applyLocationX(x, inWidth: viewWidth > 0 ? viewWidth : width)
                    },
                    onDragChanged: { x, viewWidth in
                        guard isEnabled else { return }
                        applyLocationX(x, inWidth: viewWidth > 0 ? viewWidth : width)
                    },
                    onDragEnded: { x, viewWidth in
                        guard isEnabled else { return }
                        applyLocationX(x, inWidth: viewWidth > 0 ? viewWidth : width)
                        if isDragging {
                            isDragging = false
                            onEditingChanged?(false)
                        }
                    },
                    onHoverChanged: { over in
                        isHovered = over
                    }
                )
                .opacity(0.001)
            }
        }
        .frame(height: controlHeight)
        .opacity(isEnabled ? 1.0 : 0.48)
        .focusEffectDisabled()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(Int((norm * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            switch direction {
            case .increment:
                value = ScreenLookTactileSliderMetrics.stepped(value: value, in: range, delta: keyboardIncrement)
            case .decrement:
                value = ScreenLookTactileSliderMetrics.stepped(value: value, in: range, delta: -keyboardIncrement)
            @unknown default:
                break
            }
        }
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
        isMuted ? "Unmute \(shortName)'s audio" : "\(shortName)'s voice & sound effects"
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
    public var windowAppName: String?
    public var windowTitle: String?
    public var hasVirtualDisplay: Bool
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
    /// What you circled on the screen, when the card is open to ask about it.
    @MainActor static var about: String?
    /// The AI you are saying a message to, and what ends that. What you said is kept.
    @MainActor static var hearing: (id: String, stop: () -> String)?

    @MainActor static func stopHearing(_ id: String?) {
        guard let now = hearing, now.id == id else { return }
        hearing = nil
        let said = now.stop()
        if !said.isEmpty { drafts[now.id] = drafts[now.id].map { "\($0) \(said)" } ?? said }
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
        windowAppName: String? = nil,
        windowTitle: String? = nil,
        hasVirtualDisplay: Bool = false,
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
        self.windowAppName = windowAppName
        self.windowTitle = windowTitle
        self.hasVirtualDisplay = hasVirtualDisplay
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
            registry: registry
        )
    }

    private var meaningfulWorkLine: String? {
        let raw = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower == "connected live" || lower == "standing by" || lower == "on the call" || lower == "ready on their own workspace" {
            return nil
        }
        return raw
    }

    private func statusAccentColor(for status: ActorAvatarStatus, isOnCall: Bool) -> Color {
        switch status {
        case .speaking: return Theme.Palette.canopy
        case .needsYou: return ActorAvatarStatus.needsYou.ringColor
        case .working: return Theme.Palette.landed
        case .idle: return isOnCall ? Theme.Palette.landed : Theme.Palette.ink3
        }
    }

    public var body: some View {
        let model = projection
        let outerShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let previewShape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        let accent = statusAccentColor(for: model.status, isOnCall: model.isOnCall)
        let resolvedKey = avatarKey ?? model.spokenName
        let workLine = meaningfulWorkLine
        // With Reduce Motion nothing moves: a change of size happens at once.
        let motion = reduceMotion || Theme.Motion.reduce ? nil : Theme.Motion.snappy
        let hasPicture = thumbnail != nil || awaitsPicture
        let wide = hasPicture || (messageExpanded ?? $fallbackMessage).wrappedValue

        VStack(alignment: .leading, spacing: 10) {
            // 1. Canonical 3-icon Screen Look identity header:
            //    [Avatar] ⫘ [Harness] ⫘ [Model] + inline-renameable Agent Name + Session Thread Name
            let hm = ActiveActors.harnessAndModel(for: actor)
            let sessionTitle = ActiveActors.cleanedSessionTitle(for: actor)
            let isRenamingBinding = renamingExpanded ?? $fallbackRenaming
            HStack(spacing: 10) {
                AmbientActorIdentityStack(
                    actorId: resolvedKey,
                    size: 28,
                    status: model.status,
                    speechLevel: model.status == .speaking ? speechLevel : 0,
                    provider: model.providerSlug,
                    harness: hm.harness,
                    model: hm.model
                )
                .overlay(alignment: .leading) { faceButton(name: model.spokenName) }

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

                    if let sessionTitle {
                        Text(sessionTitle)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(Theme.Palette.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    // Only show provider / non-redundant subtitle (never repeat "Working" above a live work/preview card)
                    HStack(spacing: 5) {
                        if let brand = model.providerDisplayName, !brand.isEmpty {
                            Text(brand)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink3)
                                .lineLimit(1)
                        }
                        if let m = actor.model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                            Text("· \(m)")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink3)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if !hasPicture && workLine == nil {
                            if model.providerDisplayName != nil {
                                Text("·")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(Theme.Palette.ink3)
                            }
                            Text(model.isOnCall ? "On call" : "Not working")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink3)
                                .lineLimit(1)
                        }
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
            //    browser edges), clickable to open the live surface; else clean activity / "Not working" card.
            if (characterExpanded ?? $fallbackCharacter).wrappedValue {
                AvatarCharacterPicker(actor: actor, width: Self.previewWidth) {
                    (characterExpanded ?? $fallbackCharacter).wrappedValue = false
                }
            } else if let cgImage = thumbnail {
                ZStack(alignment: .bottomLeading) {
                    Color.black.opacity(0.92)
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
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
                .contentShape(previewShape)
                .onTapGesture {
                    onViewSurface?(actor)
                }
            } else if awaitsPicture {
                previewShape.fill(Theme.Palette.glassWell)
                    .overlay {
                        if let app = hm.harness ?? hm.model {
                            ProviderLogoView(provider: app, size: 32).opacity(0.5)
                        }
                    }
                    .frame(width: Self.previewWidth, height: Self.previewHeight)
            } else {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: workLine != nil ? model.contextIcon : "moon.zzz")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(workLine != nil ? accent : Theme.Palette.ink3)
                        .padding(.top, 1.5)
                        .accessibilityHidden(true)

                    Text(workLine ?? "Not working")
                        .font(Theme.Typography.callout)
                        .foregroundStyle(workLine != nil ? Theme.Palette.ink2 : Theme.Palette.ink3)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(previewShape.fill(Theme.Palette.glassWell))
                .contentShape(previewShape)
                .onTapGesture {
                    onViewSurface?(actor)
                }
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
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.44 : 0.14), radius: 18, y: 8)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.06), radius: 3, y: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(model.spokenName), \(model.statusLabel)")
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
                        onLoad: onLoadHarnesses
                    ) { chosen in
                        onOpenIn?(actor, chosen)
                    }
                }

                if let onViewSurface {
                    ScreenLookTactileButton(
                        symbol: "rectangle.inset.filled.on.rectangle",
                        variant: .subtle,
                        tooltip: "View \(shortName)'s live surface",
                        accessibilityLabelText: "View \(shortName) live surface",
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
                        action: {
                            withAnimation(Theme.Motion.snappy) {
                                let next = !messageBinding.wrappedValue
                                messageBinding.wrappedValue = next
                                if next { audioBinding.wrappedValue = false }
                            }
                        }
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
                                XdiveTooltipController.shared.dismiss(recordWarmTimestamp: false)
                            }
                            withAnimation(Theme.Motion.snappy) {
                                audioBinding.wrappedValue = next
                                if next { messageBinding.wrappedValue = false }
                            }
                        }
                    )
                }

                // Per-agent on-screen cursor visibility toggle (`eye` / `eye.slash`, persisted per actor ID).
                let cursorVisible = cursorVisibilityStore.isShown(actor.id)
                let actorHidden = !cursorVisibilityStore.isShown(actor.id)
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
                        cursorVisibilityStore.toggle(actor.id)
                        onToggleCursorVisibility?(actor)
                    }
                )

                if onCall {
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
                        var updated = audioStore.levels(for: actor.id, fallbackVoiceMuted: isMuted)
                        let nextMuted = !updated.isVoiceEffectivelyMuted
                        updated.voiceMuted = nextMuted
                        if !nextMuted && updated.voiceVolume <= 0.01 {
                            updated.voiceVolume = 1.0
                        }
                        audioStore.setLevels(updated, for: actor.id, actor: actor)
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
        let ask = Self.about.map { "Ask \(shortName) about \($0)…" } ?? "Message \(shortName)…"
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
                    messageDraft = ""
                    Self.drafts[target.id] = nil
                    sentNotice = true
                    AccessibilityNotification.Announcement("Sent.").post()
                    try? await Task.sleep(for: .milliseconds(900))
                    sentNotice = false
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
                    if messageDraft.isEmpty, let begun = Self.drafts[actor.id] { messageDraft = begun }
                }
                .onChange(of: messageDraft) { _, text in Self.drafts[actor.id] = text.isEmpty ? nil : text }

                // Bottom action rail INSIDE the borderless Liquid Glass composer tray
                HStack(spacing: ScreenLookControlMetrics.gap) {
                    if voiceDictation.isListening {
                        // Left: [✕] Cancel dictation
                        ScreenLookTactileButton(
                            symbol: "xmark",
                            variant: .subtle,
                            tooltip: "Cancel dictation without sending",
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

                        // Right-1: [✓] Finish dictating into draft
                        ScreenLookTactileButton(
                            symbol: "checkmark",
                            variant: .subtle,
                            tooltip: "Done dictating (edit before sending)",
                            accessibilityLabelText: "Finish dictating into draft",
                            action: {
                                let spoken = voiceDictation.finishAndCommit()
                                appendHoverDictatedText(spoken)
                                composerFocused = true
                            }
                        )

                        // Right-2: [↑] Finish dictating and send immediately
                        ScreenLookTactileButton(
                            symbol: "arrow.up",
                            variant: .primary,
                            tooltip: "Finish dictating and send",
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
                            tooltip: "Dictate a message (won't send until Done or Send)",
                            accessibilityLabelText: "Dictate message to \(shortName)",
                            action: {
                                sendError = nil
                                voiceDictation.onAutoCommit = { rescued in
                                    appendHoverDictatedText(rescued)
                                }
                                voiceDictation.start()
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
    public static let shadowHorizontal: CGFloat = 20
    public static let shadowTop: CGFloat = 10
    public static let shadowBottom: CGFloat = 26
    public static let anchorGap: CGFloat = 4
    public static let screenEdgeMargin: CGFloat = 10

    public let cardFrameQuartz: CGRect
    public let panelFrameAppKit: CGRect
    public let flippedAbove: Bool

    public static func compute(
        cardSize: CGSize,
        anchorQuartzRect: CGRect,
        visibleFrameQuartz: CGRect,
        mainDisplayHeight: CGFloat,
        edgeMargin: CGFloat = screenEdgeMargin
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

        let cardQuartz = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
        let panelQuartz = CGRect(
            x: cardQuartz.minX - shadowHorizontal,
            y: cardQuartz.minY - shadowTop,
            width: cardQuartz.width + shadowHorizontal * 2,
            height: cardQuartz.height + shadowTop + shadowBottom
        )
        let panelAppKit = CGRect(
            x: panelQuartz.minX,
            y: mainDisplayHeight - panelQuartz.maxY,
            width: panelQuartz.width,
            height: panelQuartz.height
        )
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
    @Published public var windowAppName: String?
    @Published public var windowTitle: String?
    @Published public var hasVirtualDisplay: Bool = false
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
        windowAppName = nil
        windowTitle = nil
        hasVirtualDisplay = false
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

final class ActorHoverGlancePanel: NSPanel {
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
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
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
                    windowAppName: state.windowAppName,
                    windowTitle: state.windowTitle,
                    hasVirtualDisplay: state.hasVirtualDisplay,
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
                .padding(.top, ActorHoverGlancePlacement.shadowTop)
                .padding(.bottom, ActorHoverGlancePlacement.shadowBottom)
                .padding(.horizontal, ActorHoverGlancePlacement.shadowHorizontal)
            }
        }
        // While the card grows or shrinks, the edge next to its AI stays still.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: state.flippedAbove ? .bottom : .top)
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
    public var panelLevel: NSWindow.Level
    public var hoverDelayMs: Int
    public var dismissGraceMs: Int
    /// Injectable thumbnail capturer (defaults to `ActorSurfaceGlanceCapturer.captureThumbnail`).
    public var captureSnapshot: @Sendable (ActorSeen, Int) async -> ActorGlanceSnapshot?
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
    private weak var hostingViewRef: NSHostingView<AnyView>?
    private var anchorRect: CGRect?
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
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }

    public var isPresented: Bool { state.isPresented }
    public var windowNumber: Int? { panel?.windowNumber }
    /// Tests place real panels without putting them on the person's screen.
    var ordersPanelFront = true
    var panelFrame: CGRect? { panel?.frame }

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
        self.captureSnapshot = captureSnapshot ?? { actor, maxEdge in
            await ActorSurfaceGlanceCapturer.captureThumbnail(for: actor, maxEdgePx: maxEdge)
        }
    }

    deinit {
        dwellTask?.cancel()
        dismissTask?.cancel()
        captureTask?.cancel()
        closeWatchTask?.cancel()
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
        openPanelWindow: Bool = true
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
            openPanelWindow: openPanelWindow
        )
        if expandMessage {
            interactionChanged(true)
        }
        // It was a click, not a hover: nobody will call `endHover`.
        pendingHoverActorID = nil
        watchForClose()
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
        openPanelWindow: Bool = true
    ) {
        dismissTask?.cancel()
        dismissTask = nil
        dwellTask?.cancel()
        dwellTask = nil
        pendingHoverActorID = actor.id
        lookForWindows()

        if state.isPresented {
            if state.actor?.id != actor.id { state.openedByClick = false }
            presentNow(
                actor: actor,
                avatarKey: avatarKey,
                anchorRect: anchorRect,
                connectedNames: connectedNames,
                needsAttention: needsAttention,
                speechLevel: speechLevel,
                openPanelWindow: openPanelWindow
            )
            return
        }

        let delay = max(0, hoverDelayMs)
        let targetID = actor.id
        dwellTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard let self, !Task.isCancelled, self.pendingHoverActorID == targetID else { return }
            self.presentNow(
                actor: actor,
                avatarKey: avatarKey,
                anchorRect: anchorRect,
                connectedNames: connectedNames,
                needsAttention: needsAttention,
                speechLevel: speechLevel,
                openPanelWindow: openPanelWindow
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
            XdiveTooltipController.shared.dismiss(recordWarmTimestamp: false)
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
            width: max(ActorHoverGlanceCard.minWidth, ceil(fitted.width - ActorHoverGlancePlacement.shadowHorizontal * 2)),
            height: max(60, ceil(fitted.height - (ActorHoverGlancePlacement.shadowTop + ActorHoverGlancePlacement.shadowBottom)))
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

        closePanel()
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
        openPanelWindow: Bool
    ) {
        let switchedActor = state.actor?.id != actor.id
        if switchedActor { closePanel() }
        self.anchorRect = anchorRect
        state.actor = actor
        state.avatarKey = avatarKey
        state.connectedNames = connectedNames
        state.needsAttention = needsAttention
        state.speechLevel = speechLevel
        if switchedActor {
            show(pictures[actor.id])
            state.awaitsPicture = state.thumbnail == nil && !blank.contains(actor.id) && willShowAPicture(of: actor)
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

        if openPanelWindow, let anchorRect {
            showOrUpdatePanel(anchorRect: anchorRect)
        }

        if switchedActor || state.thumbnail == nil {
            startGlanceCapture(for: actor)
        }
    }

    private func startGlanceCapture(for actor: ActorSeen) {
        captureTask?.cancel()
        let actorID = actor.id
        let maxEdge = registry.glanceMaxEdgePx
        let capturer = captureSnapshot
        captureTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                await capturer(actor, maxEdge)
            }.value
            guard let self, !Task.isCancelled, self.state.isPresented, self.state.actor?.id == actorID else {
                return
            }
            self.pictures[actorID] = snapshot
            if snapshot == nil { self.blank.insert(actorID) } else { self.blank.remove(actorID) }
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
                mainDisplayHeight: mainH
            )
        }

        // Same agent, card grew or shrank: placed again from the same anchor, so the edge next to the AI stays still
        // and a wider card stays centred on it.
        if let existing = panel {
            let placement = place()
            if state.flippedAbove != placement.flippedAbove { state.flippedAbove = placement.flippedAbove }
            existing.setFrame(placement.panelFrameAppKit, display: true)
            if ordersPanelFront { existing.orderFront(nil) }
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
            lastCardSize = CGSize(
                width: fitted.width - ActorHoverGlancePlacement.shadowHorizontal * 2,
                height: fitted.height - ActorHoverGlancePlacement.shadowTop - ActorHoverGlancePlacement.shadowBottom
            )
        }
        let placement = place()
        state.flippedAbove = placement.flippedAbove
        let p = ActorHoverGlancePanel(contentRect: placement.panelFrameAppKit, panelLevel: panelLevel)
        hosting.frame = CGRect(origin: .zero, size: placement.panelFrameAppKit.size)
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting
        if ordersPanelFront { p.orderFront(nil) }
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
