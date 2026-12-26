import Foundation

/// Open DATA row describing one shareable capability loaded from `sharing-grants-schema.json`
/// and reconciled with canonical `surface-policies.json` (`acl_modes`).
public struct SharingCapabilityDefinition: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let shortLabel: String
    public let description: String
    public let defaultEnabled: Bool
    public let requiresApproval: Bool

    enum CodingKeys: String, CodingKey {
        case id, label, description
        case shortLabel = "short_label"
        case defaultEnabled = "default_enabled"
        case requiresApproval = "requires_approval"
    }

    public init(
        id: String,
        label: String,
        shortLabel: String,
        description: String,
        defaultEnabled: Bool,
        requiresApproval: Bool = false
    ) {
        self.id = id
        self.label = label
        self.shortLabel = shortLabel
        self.description = description
        self.defaultEnabled = defaultEnabled
        self.requiresApproval = requiresApproval
    }
}

/// Open DATA row describing one sharing scope (entire screen, display, app/window, or space layer).
public struct SharingScopeDefinition: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let surfaceKind: String
    public let label: String
    public let shortLabel: String
    public let needsTarget: Bool

    enum CodingKeys: String, CodingKey {
        case id, label
        case surfaceKind = "surface_kind"
        case shortLabel = "short_label"
        case needsTarget = "needs_target"
    }

    public init(id: String, surfaceKind: String, label: String, shortLabel: String, needsTarget: Bool) {
        self.id = id
        self.surfaceKind = surfaceKind
        self.label = label
        self.shortLabel = shortLabel
        self.needsTarget = needsTarget
    }
}

/// Canonical `surface-policies.json` ACL mode row (`view`, `draw`, `control`, or custom rows added in DATA).
public struct SurfaceACLPolicyRow: Codable, Equatable, Sendable {
    public let canViewStream: Bool?
    public let canSwitchLocalSurface: Bool?
    public let canSendCursor: Bool?
    public let canDrawOwnLayer: Bool?
    public let canControlHostInput: Bool?
    public let requiresExplicitSessionApproval: Bool?
    public let description: String?

    enum CodingKeys: String, CodingKey {
        case canViewStream = "can_view_stream"
        case canSwitchLocalSurface = "can_switch_local_surface"
        case canSendCursor = "can_send_cursor"
        case canDrawOwnLayer = "can_draw_own_layer"
        case canControlHostInput = "can_control_host_input"
        case requiresExplicitSessionApproval = "requires_explicit_session_approval"
        case description
    }
}

public struct SurfacePoliciesDocument: Codable, Equatable, Sendable {
    public let schemaVersion: String?
    public let defaultTransportWay: String?
    public let surfaceKinds: [String]?
    public let aclModes: [String: SurfaceACLPolicyRow]?
    public let videoDefaults: SurfaceVideoDefaults?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case defaultTransportWay = "default_transport_way"
        case surfaceKinds = "surface_kinds"
        case aclModes = "acl_modes"
        case videoDefaults = "video_defaults"
    }
}

/// The room's video settings row (`video_defaults` in surface-policies.json).
public struct SurfaceVideoDefaults: Codable, Equatable, Sendable {
    public let maxBitrateBps: Int?

    enum CodingKeys: String, CodingKey {
        case maxBitrateBps = "max_bitrate_bps"
    }
}

/// Open DATA row describing an optional end condition (`until` / `unused_days` from `tools/share-live-screens-and-surfaces`).
public struct SharingEndRuleDefinition: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let shortLabel: String
    public let ttlSeconds: Int?
    public let unusedDays: Int?

    enum CodingKeys: String, CodingKey {
        case id, label
        case shortLabel = "short_label"
        case ttlSeconds = "ttl_seconds"
        case unusedDays = "unused_days"
    }

    public init(id: String, label: String, shortLabel: String, ttlSeconds: Int? = nil, unusedDays: Int? = nil) {
        self.id = id
        self.label = label
        self.shortLabel = shortLabel
        self.ttlSeconds = ttlSeconds
        self.unusedDays = unusedDays
    }
}

public struct SharingGrantsSchema: Codable, Equatable, Sendable {
    public let capabilities: [SharingCapabilityDefinition]
    public let scopes: [SharingScopeDefinition]
    public let endRules: [SharingEndRuleDefinition]

    enum CodingKeys: String, CodingKey {
        case capabilities, scopes
        case endRules = "end_rules"
    }

    public init(
        capabilities: [SharingCapabilityDefinition],
        scopes: [SharingScopeDefinition],
        endRules: [SharingEndRuleDefinition] = SharingPolicyRegistry.compiledFallbackEndRules
    ) {
        self.capabilities = capabilities
        self.scopes = scopes
        self.endRules = endRules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capabilities = try c.decode([SharingCapabilityDefinition].self, forKey: .capabilities)
        scopes = try c.decode([SharingScopeDefinition].self, forKey: .scopes)
        endRules = try c.decodeIfPresent([SharingEndRuleDefinition].self, forKey: .endRules)
            ?? SharingPolicyRegistry.compiledFallbackEndRules
    }
}

/// Open DATA row describing one connection route loaded from `share-transports.json`.
/// Zero closed transport enums: add or reorder rows in JSON without recompiling Swift.
public struct ShareTransportRouteDefinition: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let priority: Int
    public let enabled: Bool
    public let defaultVisible: Bool
    public let userEditableOrigin: Bool
    public let autoSelectOnlyOnPromotion: Bool
    public let reachScope: String
    public let kind: String
    public let origin: String?
    public let originEnv: String?
    public let iceProfile: String?
    public let label: String
    public let description: String
    public let allowDefaultCopyLink: Bool?

    enum CodingKeys: String, CodingKey {
        case id, priority, enabled, kind, origin, label, description
        case defaultVisible = "default_visible"
        case userEditableOrigin = "user_editable_origin"
        case autoSelectOnlyOnPromotion = "auto_select_only_on_promotion"
        case reachScope = "reach_scope"
        case originEnv = "origin_env"
        case iceProfile = "ice_profile"
        case allowDefaultCopyLink = "allow_default_copy_link"
    }

    public init(
        id: String,
        priority: Int = 50,
        enabled: Bool = true,
        defaultVisible: Bool = false,
        userEditableOrigin: Bool = false,
        autoSelectOnlyOnPromotion: Bool = false,
        reachScope: String = "global",
        kind: String = "https_rendezvous",
        origin: String? = nil,
        originEnv: String? = nil,
        iceProfile: String? = nil,
        label: String,
        description: String = "",
        allowDefaultCopyLink: Bool? = nil
    ) {
        self.id = id
        self.priority = priority
        self.enabled = enabled
        self.defaultVisible = defaultVisible
        self.userEditableOrigin = userEditableOrigin
        self.autoSelectOnlyOnPromotion = autoSelectOnlyOnPromotion
        self.reachScope = reachScope
        self.kind = kind
        self.origin = origin
        self.originEnv = originEnv
        self.iceProfile = iceProfile
        self.label = label
        self.description = description
        self.allowDefaultCopyLink = allowDefaultCopyLink
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 999
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        defaultVisible = try c.decodeIfPresent(Bool.self, forKey: .defaultVisible) ?? false
        userEditableOrigin = try c.decodeIfPresent(Bool.self, forKey: .userEditableOrigin) ?? false
        autoSelectOnlyOnPromotion = try c.decodeIfPresent(Bool.self, forKey: .autoSelectOnlyOnPromotion) ?? false
        reachScope = try c.decodeIfPresent(String.self, forKey: .reachScope) ?? "global"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "custom"
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        originEnv = try c.decodeIfPresent(String.self, forKey: .originEnv)
        iceProfile = try c.decodeIfPresent(String.self, forKey: .iceProfile)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        allowDefaultCopyLink = try c.decodeIfPresent(Bool.self, forKey: .allowDefaultCopyLink)
    }
}

/// Open DATA row describing plain-language UX strings and copy policy for a reach scope.
public struct ShareReachScopeDefinition: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let plainStatus: String
    public let invitedStatus: String?
    public let allowDefaultCopyLink: Bool
    public let primaryAction: String
    public let secondaryAction: String?
    public let secondaryOptInAction: String?
    public let requiresHTTPS: Bool

    enum CodingKeys: String, CodingKey {
        case id, label
        case plainStatus = "plain_status"
        case invitedStatus = "invited_status"
        case allowDefaultCopyLink = "allow_default_copy_link"
        case primaryAction = "primary_action"
        case secondaryAction = "secondary_action"
        case secondaryOptInAction = "secondary_opt_in_action"
        case requiresHTTPS = "requires_https"
    }

    public init(
        id: String,
        label: String,
        plainStatus: String,
        invitedStatus: String? = nil,
        allowDefaultCopyLink: Bool,
        primaryAction: String,
        secondaryAction: String? = nil,
        secondaryOptInAction: String? = nil,
        requiresHTTPS: Bool = false
    ) {
        self.id = id
        self.label = label
        self.plainStatus = plainStatus
        self.invitedStatus = invitedStatus
        self.allowDefaultCopyLink = allowDefaultCopyLink
        self.primaryAction = primaryAction
        self.secondaryAction = secondaryAction
        self.secondaryOptInAction = secondaryOptInAction
        self.requiresHTTPS = requiresHTTPS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        plainStatus = try c.decodeIfPresent(String.self, forKey: .plainStatus) ?? label
        invitedStatus = try c.decodeIfPresent(String.self, forKey: .invitedStatus)
        allowDefaultCopyLink = try c.decodeIfPresent(Bool.self, forKey: .allowDefaultCopyLink) ?? (id != "loopback")
        primaryAction = try c.decodeIfPresent(String.self, forKey: .primaryAction) ?? (id == "loopback" ? "Retry connection" : "Copy link")
        secondaryAction = try c.decodeIfPresent(String.self, forKey: .secondaryAction)
        secondaryOptInAction = try c.decodeIfPresent(String.self, forKey: .secondaryOptInAction)
        requiresHTTPS = try c.decodeIfPresent(Bool.self, forKey: .requiresHTTPS) ?? (id == "global")
    }
}

public struct ShareTransportsDocument: Codable, Equatable, Sendable {
    public let schema: String?
    public let reachScopes: [String: ShareReachScopeDefinition]?
    public let routes: [ShareTransportRouteDefinition]

    enum CodingKeys: String, CodingKey {
        case schema
        case reachScopes = "reach_scopes"
        case routes
    }

    public init(
        schema: String? = "trillion.share-transports.v1",
        reachScopes: [String: ShareReachScopeDefinition]? = nil,
        routes: [ShareTransportRouteDefinition]
    ) {
        self.schema = schema
        self.reachScopes = reachScopes
        self.routes = routes
    }
}

/// Runtime DATA loader for `surface-policies.json`, `sharing-grants-schema.json`, and `share-transports.json`.
public final class SharingPolicyRegistry: @unchecked Sendable {
    public static let shared = SharingPolicyRegistry()

    public let capabilities: [SharingCapabilityDefinition]
    public let scopes: [SharingScopeDefinition]
    public let endRules: [SharingEndRuleDefinition]
    public let surfacePolicies: SurfacePoliciesDocument?
    public let shareTransports: ShareTransportsDocument
    public let loadedFromBundle: Bool

    public static let compiledFallbackTransports = ShareTransportsDocument(
        schema: "trillion.share-transports.v1",
        reachScopes: [
            "global": ShareReachScopeDefinition(
                id: "global",
                label: "Global internet",
                plainStatus: "Live • Anyone with link can join",
                invitedStatus: "Live • Invited people only",
                allowDefaultCopyLink: true,
                primaryAction: "Copy link",
                secondaryAction: "Stop",
                requiresHTTPS: true
            ),
            "lan": ShareReachScopeDefinition(
                id: "lan",
                label: "Same Wi-Fi only",
                plainStatus: "Same Wi-Fi only — teammates outside your network cannot open this link",
                allowDefaultCopyLink: true,
                primaryAction: "Copy Wi-Fi link",
                secondaryAction: "Retry connection",
                requiresHTTPS: false
            ),
            "loopback": ShareReachScopeDefinition(
                id: "loopback",
                label: "This Mac only",
                plainStatus: "This Mac only — connect internet relay to share remotely",
                allowDefaultCopyLink: false,
                primaryAction: "Retry connection",
                secondaryOptInAction: "Copy local-only link (this Mac only)",
                requiresHTTPS: false
            ),
        ],
        routes: [
            ShareTransportRouteDefinition(
                id: "managed_goxdive_rendezvous",
                priority: 10,
                enabled: true,
                defaultVisible: true,
                userEditableOrigin: false,
                reachScope: "global",
                kind: "https_rendezvous",
                origin: "https://join.goxdive.com",
                originEnv: "XDIVE_LIVE_SHARE_ORIGIN",
                iceProfile: "managed_goxdive_ice",
                label: "Managed global relay",
                description: "Default internet-reachable relay with zero setup and end-to-end encryption."
            ),
            ShareTransportRouteDefinition(
                id: "custom_self_hosted_relay",
                priority: 30,
                enabled: true,
                defaultVisible: false,
                userEditableOrigin: true,
                reachScope: "global",
                kind: "https_rendezvous",
                origin: nil,
                originEnv: "XDIVE_CUSTOM_RELAY_URL",
                iceProfile: "self_hosted_eturnal_ice",
                label: "Custom self-hosted HTTPS relay",
                description: "Connect to your own self-hosted HTTPS relay."
            ),
            ShareTransportRouteDefinition(
                id: "loopback_this_mac_only",
                priority: 99,
                enabled: true,
                defaultVisible: false,
                userEditableOrigin: false,
                reachScope: "loopback",
                kind: "loopback_only",
                origin: nil,
                iceProfile: "lan_host_only_ice",
                label: "This Mac only",
                description: "Local-only diagnostics; refused for remote sharing.",
                allowDefaultCopyLink: false
            ),
        ]
    )

    public static let compiledFallbackEndRules: [SharingEndRuleDefinition] = [
        SharingEndRuleDefinition(id: "never", label: "Until stopped, 24 hours at most", shortLabel: "When I stop"),
        SharingEndRuleDefinition(id: "1h", label: "After 1 hour", shortLabel: "1 hour", ttlSeconds: 3600),
        SharingEndRuleDefinition(id: "8h", label: "After 8 hours", shortLabel: "8 hours", ttlSeconds: 28_800),
    ]

    public static let compiledFallbackSchema = SharingGrantsSchema(
        capabilities: [
            SharingCapabilityDefinition(id: "can_view_stream", label: "View screen", shortLabel: "View", description: "Watch the shared surface live.", defaultEnabled: true),
            SharingCapabilityDefinition(id: "can_draw_own_layer", label: "Draw and point", shortLabel: "Draw", description: "Show their cursor, sketch, and pin notes on their own layer.", defaultEnabled: true),
            SharingCapabilityDefinition(id: "can_control_host_input", label: "Control", shortLabel: "Control", description: "Click and type only after your approval.", defaultEnabled: false, requiresApproval: true),
        ],
        scopes: [
            SharingScopeDefinition(id: "entire_screen", surfaceKind: "display", label: "Main screen", shortLabel: "Main screen", needsTarget: false),
            SharingScopeDefinition(id: "display", surfaceKind: "display", label: "Which screen", shortLabel: "Pick a screen", needsTarget: true),
            SharingScopeDefinition(id: "window", surfaceKind: "window", label: "Which window", shortLabel: "One window", needsTarget: true),
        ]
    )

    /// The most bits per second each person's video may take: the room's `max_bitrate_bps`. When the row does not carry
    /// it, the row's own value is used (RoomVideoSender.rowMaxBitrateBps), never WebRTC's default.
    public var videoMaxBitrateBps: Int {
        surfacePolicies?.videoDefaults?.maxBitrateBps ?? RoomVideoSender.rowMaxBitrateBps
    }

    public init(bundle: Bundle? = nil) {
        let schemaData = ThemeTokens.loadBundledJSON(named: "sharing-grants-schema", from: bundle)
        let decodedSchema = schemaData.flatMap { try? JSONDecoder().decode(SharingGrantsSchema.self, from: $0) }
        let policiesData = ThemeTokens.loadBundledJSON(named: "surface-policies", from: bundle)
        let decodedPolicies = policiesData.flatMap { try? JSONDecoder().decode(SurfacePoliciesDocument.self, from: $0) }
        let transportsData = Self.loadShareTransportsJSON(from: bundle)
        let decodedTransports = transportsData.flatMap { try? JSONDecoder().decode(ShareTransportsDocument.self, from: $0) }

        let resolvedSchema = decodedSchema ?? Self.compiledFallbackSchema
        self.capabilities = resolvedSchema.capabilities
        self.scopes = resolvedSchema.scopes
        self.endRules = resolvedSchema.endRules
        self.surfacePolicies = decodedPolicies
        self.shareTransports = decodedTransports ?? Self.compiledFallbackTransports
        self.loadedFromBundle = (decodedSchema != nil && decodedPolicies != nil && decodedTransports != nil)
    }

    public init(
        schema: SharingGrantsSchema,
        surfacePolicies: SurfacePoliciesDocument? = nil,
        shareTransports: ShareTransportsDocument? = nil
    ) {
        self.capabilities = schema.capabilities
        self.scopes = schema.scopes
        self.endRules = schema.endRules
        self.surfacePolicies = surfacePolicies
        self.shareTransports = shareTransports ?? Self.compiledFallbackTransports
        self.loadedFromBundle = false
    }

    /// Loads `share-transports.json` from `tools/share-live-screens-and-surfaces/read-data/`
    /// (relative to bundle or working tree) or `Bundle.main` / `XdiveClient` resources with zero HOME leaks.
    private static func loadShareTransportsJSON(from bundle: Bundle?) -> Data? {
        let relPath = "tools/share-live-screens-and-surfaces/read-data/share-transports.json"
        let fm = FileManager.default
        var roots: [URL] = []
        if let resURL = (bundle ?? Bundle.main).resourceURL {
            roots.append(resURL.appendingPathComponent("brain"))
            roots.append(resURL)
        }
        roots.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        for start in roots {
            var dir = start
            for _ in 0..<8 {
                let candidate = dir.appendingPathComponent(relPath)
                if fm.fileExists(atPath: candidate.path), let data = try? Data(contentsOf: candidate) {
                    return data
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return ThemeTokens.loadBundledJSON(named: "share-transports", from: bundle)
    }

    /// Open-DATA sorted route list for the collapsed `Advanced: Connection route` disclosure.
    public var transportRoutes: [ShareTransportRouteDefinition] {
        shareTransports.routes
            .filter { $0.enabled && !$0.autoSelectOnlyOnPromotion }
            .sorted { $0.priority < $1.priority }
    }

    /// Plain-language reach scope metadata from `share-transports.json`.
    public func reachScopeDefinition(for scopeID: String) -> ShareReachScopeDefinition {
        if let row = shareTransports.reachScopes?[scopeID] {
            return row
        }
        if let fallback = Self.compiledFallbackTransports.reachScopes?[scopeID] {
            return fallback
        }
        return Self.compiledFallbackTransports.reachScopes?["loopback"] ?? ShareReachScopeDefinition(
            id: "loopback",
            label: "This Mac only",
            plainStatus: "This Mac only — connect internet relay to share remotely",
            allowDefaultCopyLink: false,
            primaryAction: "Retry connection",
            requiresHTTPS: false
        )
    }

    public var defaultCapabilityIDs: Set<String> {
        Set(capabilities.filter(\.defaultEnabled).map(\.id))
    }

    /// Derives the closest canonical `surface-policies.json` `acl_mode` for a granular capability set
    /// so `surface_share` / `surface_join` enforce the exact fail-closed floor on the signaling server.
    public func wireACLMode(for grantedCapabilities: Set<String>) -> String {
        if grantedCapabilities.contains("can_control_host_input") {
            return "control"
        }
        return grantedCapabilities.contains("can_draw_own_layer") ? "draw" : "view"
    }

    /// Maps a backend `acl_mode` row from `surface-policies.json` back into granular capability IDs.
    public func capabilityIDs(forACLMode mode: String) -> Set<String> {
        switch mode {
        case "control": return ["can_view_stream", "can_draw_own_layer", "can_control_host_input"]
        case "draw": return ["can_view_stream", "can_draw_own_layer"]
        default: return ["can_view_stream"]
        }
    }
}
