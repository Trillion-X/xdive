import AppKit
import Combine
import CoreGraphics
import Foundation
import ScreenCaptureKit
import SwiftUI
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
        dismissGraceMs: 250,
        thumbnailMaxEdgePx: 320,
        previewAspectRatio: 1.6,
        fallbackProviderID: "activity_canvas",
        hintText: "Click to focus · ⌘-click to multi-select"
    )

    public init(
        delayMs: Int = 180,
        dismissGraceMs: Int = 250,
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

    /// Derives app-name search hints for matching an actor to its host window.
    public static func appHints(for actor: ActorSeen) -> [String] {
        var hints: [String] = []
        let slug = ActiveActors.provider(for: actor)?.lowercased() ?? ""
        switch slug {
        case "antigravity":
            hints.append(contentsOf: ["antigravity"])
        case "t3-code", "t3code":
            hints.append(contentsOf: ["t3 code"])
        case "cursor":
            hints.append(contentsOf: ["cursor"])
        case "windsurf":
            hints.append(contentsOf: ["windsurf"])
        case "zed":
            hints.append(contentsOf: ["zed"])
        case "anthropic", "claude":
            hints.append(contentsOf: ["claude", "ghostty", "iterm", "warp", "terminal"])
        case "openai":
            hints.append(contentsOf: ["codex", "chatgpt", "ghostty", "iterm", "warp", "terminal"])
        default:
            break
        }
        if let work = actor.working_on?.lowercased() {
            for browser in ["dia", "arc", "safari", "chrome", "firefox"] where work.contains(browser) {
                hints.insert(browser, at: 0)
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
        let cachedAndAttachment: (ActorGlanceSnapshot?, ActorSurfaceAttachment?) = await MainActor.run {
            let hub = ActorSurfaceStreamHub.shared
            return (hub.latestSnapshot(for: actor.id), hub.attachments[actor.id])
        }
        if let fresh = cachedAndAttachment.0, !isMostlyBlankOrBlack(fresh.image) {
            return fresh
        }

        guard CGPreflightScreenCaptureAccess() else { return nil }
        guard !Task.isCancelled else { return nil }

        do {
            // 2. If the actor owns an attached off-screen Virtual Display, capture that isolated display directly.
            if let attachment = cachedAndAttachment.1,
               attachment.providerID == "virtual_display",
               let displayID = attachment.displayID {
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
                    appName: "Virtual Display",
                    windowTitle: attachment.label,
                    windowID: 0,
                    providerID: "virtual_display",
                    displayID: displayID
                )
            }

            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard !Task.isCancelled else { return nil }

            let candidates: [ActorSurfaceWindowCandidate] = content.windows.compactMap { win in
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

            let matched: ActorSurfaceWindowCandidate?
            if let attachment = cachedAndAttachment.1,
               attachment.providerID == "desktop_independent_window",
               let pinnedID = attachment.windowID {
                matched = candidates.first(where: { $0.windowID == pinnedID })
            } else {
                matched = ActorSurfaceWindowMatcher.bestMatch(for: actor, in: candidates)
            }

            guard let matched,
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
        let slug = ActiveActors.provider(for: actor)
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

// MARK: - Frameless Native Glass Hover Live-Glance Card

/// Sleek, frameless 0-click hover preview card shown when hovering any actor chip for `>= 180ms`.
/// Displays the actor's live identity & status, a real live window thumbnail (when available) OR
/// a clean native Live Activity Projection (never a blank/black rectangle), and a quiet focus hint.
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
    public var windowAppName: String?
    public var windowTitle: String?
    public var hasVirtualDisplay: Bool
    public var registry: ActorSurfaceProviderRegistry
    public var installedHarnesses: [InstalledHarnessItem]
    public var loadingHarnesses: Bool
    public var inviteCopied: Bool
    public var openInPresented: Binding<Bool>?
    public var messageExpanded: Binding<Bool>?
    public var onLoadHarnesses: (() -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onViewSurface: ((ActorSeen) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var fallbackOpenIn = false
    @State private var fallbackMessage = false

    public init(
        actor: ActorSeen,
        avatarKey: String? = nil,
        connectedNames: Set<String> = [],
        needsAttention: Bool = false,
        speechLevel: Double = 0,
        thumbnail: CGImage? = nil,
        windowAppName: String? = nil,
        windowTitle: String? = nil,
        hasVirtualDisplay: Bool = false,
        registry: ActorSurfaceProviderRegistry = .shared,
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        openInPresented: Binding<Bool>? = nil,
        messageExpanded: Binding<Bool>? = nil,
        onLoadHarnesses: (() -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onViewSurface: ((ActorSeen) -> Void)? = nil
    ) {
        self.actor = actor
        self.avatarKey = avatarKey
        self.connectedNames = connectedNames
        self.needsAttention = needsAttention
        self.speechLevel = speechLevel
        self.thumbnail = thumbnail
        self.windowAppName = windowAppName
        self.windowTitle = windowTitle
        self.hasVirtualDisplay = hasVirtualDisplay
        self.registry = registry
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self.openInPresented = openInPresented
        self.messageExpanded = messageExpanded
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onViewSurface = onViewSurface
    }

    private var hasInteractiveActions: Bool {
        onOpenIn != nil || onSendMessage != nil || onInvite != nil || onLeave != nil || onViewSurface != nil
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

        VStack(alignment: .leading, spacing: 10) {
            // 1. Canonical Screen Look identity header (living avatar + provider badge + name + status)
            HStack(spacing: 10) {
                AmbientActorIdentityStack(
                    actorId: resolvedKey,
                    size: 28,
                    status: model.status,
                    speechLevel: model.status == .speaking ? speechLevel : 0,
                    provider: model.providerSlug
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.spokenName)
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(Theme.Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(accent)
                            .frame(width: 5.5, height: 5.5)
                            .accessibilityHidden(true)

                        Text(model.statusLabel)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(model.status == .idle && !model.isOnCall ? Theme.Palette.ink3 : accent)
                            .lineLimit(1)

                        if let brand = model.providerDisplayName, !brand.isEmpty {
                            Text("·")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink3)
                            Text(brand)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(Theme.Palette.ink3)
                                .lineLimit(1)
                        }
                    }
                }
                .layoutPriority(1)
            }

            // 2. Adaptive visual surface: real live desktop/window frame ONLY when present;
            //    for headless AI/subagents, show ONLY a tight, clean live-work line (ZERO dead gray box).
            if let cgImage = thumbnail {
                ZStack(alignment: .bottomLeading) {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: Self.previewWidth, height: Self.previewHeight)
                        .clipped()

                    if let caption = model.windowCaption {
                        LinearGradient(
                            colors: [Color.clear, Color.black.opacity(0.68)],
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
                .overlay(previewShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5))
            } else if let workLine {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: model.contextIcon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(accent)
                        .padding(.top, 1.5)
                        .accessibilityHidden(true)

                    Text(workLine)
                        .font(Theme.Typography.callout)
                        .foregroundStyle(Theme.Palette.ink2)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(previewShape.fill(Theme.Palette.glassWell))
                .overlay(previewShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.5))
            }

            // 3. 0-click canonical action row (Open in / Surface / Message / Kick) directly inside hover popover
            if hasInteractiveActions {
                FocusedActorDetailStrip(
                    actor: actor,
                    connectedNames: connectedNames,
                    installedHarnesses: installedHarnesses,
                    loadingHarnesses: loadingHarnesses,
                    inviteCopied: inviteCopied,
                    openInPresented: openInPresented ?? $fallbackOpenIn,
                    messageExpanded: messageExpanded ?? $fallbackMessage,
                    showActorNameInRow: false,
                    embeddedInCard: true,
                    onLoadHarnesses: onLoadHarnesses,
                    onOpenIn: onOpenIn,
                    onSendMessage: onSendMessage,
                    onInvite: onInvite,
                    onLeave: onLeave,
                    onRename: onRename,
                    onViewSurface: onViewSurface
                )
            }
        }
        .padding(Self.horizontalPadding)
        .frame(minWidth: Self.minWidth, maxWidth: Self.maxWidth, alignment: .leading)
        .fixedSize(horizontal: thumbnail == nil, vertical: true)
        .animation(Theme.Motion.snappy, value: thumbnail != nil)
        .background {
            ZStack(alignment: .top) {
                outerShape.fill(Theme.Palette.popoverGlassBacking)
                outerShape.fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white.opacity(0.05), Color.white.opacity(0.015), Color.clear]
                            : [Color.white.opacity(0.45), Color.white.opacity(0.12), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                LinearGradient(
                    stops: [
                        .init(color: Theme.Palette.glassRim.opacity(colorScheme == .dark ? 0.55 : 0.85), location: 0.0),
                        .init(color: Theme.Palette.glassRim.opacity(colorScheme == .dark ? 0.18 : 0.35), location: 0.20),
                        .init(color: Color.clear, location: 0.45),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .clipShape(outerShape)
        }
        .clipShape(outerShape)
        .overlay(outerShape.strokeBorder(Theme.Palette.glassBorder, lineWidth: 0.75))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.44 : 0.14), radius: 18, y: 8)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.06), radius: 3, y: 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(model.spokenName), \(model.statusLabel)")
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
    @Published public var windowAppName: String?
    @Published public var windowTitle: String?
    @Published public var hasVirtualDisplay: Bool = false
    @Published public var isPresented: Bool = false
    @Published public var installedHarnesses: [InstalledHarnessItem] = []
    @Published public var loadingHarnesses: Bool = false
    @Published public var inviteCopied: Bool = false
    @Published public var openInPresented: Bool = false
    @Published public var messageExpanded: Bool = false

    public var isInteracting: Bool { openInPresented || messageExpanded }

    public init() {}

    public func reset() {
        isPresented = false
        actor = nil
        avatarKey = nil
        thumbnail = nil
        windowAppName = nil
        windowTitle = nil
        hasVirtualDisplay = false
        needsAttention = false
        speechLevel = 0
        openInPresented = false
        messageExpanded = false
    }
}

final class ActorHoverGlancePanel: NSPanel {
    var allowKeyWindow: Bool = false

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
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
    let onCardSizeChange: (CGSize) -> Void
    let onCardHoverChanged: (Bool) -> Void
    let onInteractionChanged: (Bool) -> Void
    let onLoadHarnesses: ((ActorSeen) -> Void)?
    let onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    let onSendMessage: ((ActorSeen, String) async -> Bool)?
    let onInvite: ((ActorSeen) -> Void)?
    let onLeave: ((ActorSeen) -> Void)?
    let onRename: ((ActorSeen) -> Void)?
    let onViewSurface: ((ActorSeen) -> Void)?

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
                    windowAppName: state.windowAppName,
                    windowTitle: state.windowTitle,
                    hasVirtualDisplay: state.hasVirtualDisplay,
                    registry: registry,
                    installedHarnesses: state.installedHarnesses,
                    loadingHarnesses: state.loadingHarnesses,
                    inviteCopied: state.inviteCopied,
                    openInPresented: $state.openInPresented,
                    messageExpanded: $state.messageExpanded,
                    onLoadHarnesses: { onLoadHarnesses?(actor) },
                    onOpenIn: onOpenIn,
                    onSendMessage: onSendMessage,
                    onInvite: onInvite,
                    onLeave: onLeave,
                    onRename: onRename,
                    onViewSurface: onViewSurface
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
                .background(GeometryReader { g in
                    Color.clear.preference(key: HoverGlanceCardSizeKey.self, value: g.size)
                })
                .padding(.top, ActorHoverGlancePlacement.shadowTop)
                .padding(.bottom, ActorHoverGlancePlacement.shadowBottom)
                .padding(.horizontal, ActorHoverGlancePlacement.shadowHorizontal)
            }
        }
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
    public var hoverDelayMs: Int
    public var dismissGraceMs: Int
    /// Injectable thumbnail capturer (defaults to `ActorSurfaceGlanceCapturer.captureThumbnail`).
    public var captureSnapshot: @Sendable (ActorSeen, Int) async -> ActorGlanceSnapshot?
    /// Optional 0-click interactive action handlers embedded right inside the hover popover.
    public var onLoadHarnesses: ((ActorSeen) -> Void)?
    public var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)?
    public var onSendMessage: ((ActorSeen, String) async -> Bool)?
    public var onInvite: ((ActorSeen) -> Void)?
    public var onLeave: ((ActorSeen) -> Void)?
    public var onRename: ((ActorSeen) -> Void)?
    public var onViewSurface: ((ActorSeen) -> Void)?

    private var panel: ActorHoverGlancePanel?
    private var anchorRect: CGRect?
    private var lastCardSize = CGSize(width: ActorHoverGlanceCard.minWidth, height: 100)
    private var pendingHoverActorID: String?
    private var isPointerInsideCard: Bool = false
    private var dwellTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?

    public var isPresented: Bool { state.isPresented }

    public init(
        registry: ActorSurfaceProviderRegistry = .shared,
        hoverDelayMs: Int? = nil,
        dismissGraceMs: Int? = nil,
        captureSnapshot: (@Sendable (ActorSeen, Int) async -> ActorGlanceSnapshot?)? = nil
    ) {
        self.registry = registry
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
    }

    /// Starts the `>= 180ms` hover dwell timer for `actor`. If another hover card is already visible,
    /// switches seamlessly without flashing closed.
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

        if state.isPresented {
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
        scheduleDismissIfUnfocused()
    }

    /// Keeps the hover card open while the pointer rests inside the card itself,
    /// and starts the hover-bridge grace timer when the pointer leaves the card.
    public func cardHoverChanged(_ hovering: Bool) {
        isPointerInsideCard = hovering
        if hovering {
            dismissTask?.cancel()
            dismissTask = nil
        } else if state.isPresented, pendingHoverActorID == nil, !state.isInteracting {
            scheduleDismissIfUnfocused()
        }
    }

    public func interactionChanged(_ interacting: Bool) {
        panel?.allowKeyWindow = state.messageExpanded
        if state.messageExpanded {
            panel?.makeKeyAndOrderFront(nil)
        }
        if interacting {
            dismissTask?.cancel()
            dismissTask = nil
        } else if state.isPresented, pendingHoverActorID == nil, !isPointerInsideCard {
            scheduleDismissIfUnfocused()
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
        pendingHoverActorID = nil
        isPointerInsideCard = false
        dwellTask?.cancel()
        dwellTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        captureTask?.cancel()
        captureTask = nil

        if let p = panel {
            p.orderOut(nil)
            panel = nil
        }
        anchorRect = nil
        state.reset()
    }

    private func presentNow(
        actor: ActorSeen,
        avatarKey: String?,
        anchorRect: CGRect?,
        connectedNames: Set<String>,
        needsAttention: Bool,
        speechLevel: Double,
        openPanelWindow: Bool
    ) {
        let switchedActor = state.actor?.id != actor.id
        self.anchorRect = anchorRect
        state.actor = actor
        state.avatarKey = avatarKey
        state.connectedNames = connectedNames
        state.needsAttention = needsAttention
        state.speechLevel = speechLevel
        if switchedActor {
            state.thumbnail = nil
            state.windowAppName = nil
            state.windowTitle = nil
            state.hasVirtualDisplay = false
            state.openInPresented = false
            state.messageExpanded = false
            onLoadHarnesses?(actor)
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
            if let snapshot {
                self.state.thumbnail = snapshot.image
                self.state.windowAppName = snapshot.appName
                self.state.windowTitle = snapshot.windowTitle
                self.state.hasVirtualDisplay = snapshot.providerID == "virtual_display"
            }
        }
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

        let placement = ActorHoverGlancePlacement.compute(
            cardSize: lastCardSize,
            anchorQuartzRect: anchorRect,
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: mainH
        )

        if let existing = panel {
            existing.setFrame(placement.panelFrameAppKit, display: true)
            existing.orderFront(nil)
            return
        }

        let p = ActorHoverGlancePanel(contentRect: placement.panelFrameAppKit)
        let hostView = ActorHoverGlanceHostView(
            state: state,
            registry: registry,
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
            onViewSurface: { [weak self] actor in
                self?.onViewSurface?(actor)
                self?.dismissImmediately()
            }
        )
        let hosting = NSHostingView(rootView: hostView)
        hosting.frame = CGRect(origin: .zero, size: placement.panelFrameAppKit.size)
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting
        p.orderFront(nil)
        self.panel = p
    }

    private func reposition(cardSize: CGSize) {
        let deltaW = abs(cardSize.width - lastCardSize.width)
        let deltaH = abs(cardSize.height - lastCardSize.height)
        guard deltaW > 0.5 || deltaH > 0.5 else { return }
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
