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

/// Runtime DATA loader for `surface-policies.json` and `sharing-grants-schema.json`.
public final class SharingPolicyRegistry: @unchecked Sendable {
    public static let shared = SharingPolicyRegistry()

    public let capabilities: [SharingCapabilityDefinition]
    public let scopes: [SharingScopeDefinition]
    public let endRules: [SharingEndRuleDefinition]
    public let surfacePolicies: SurfacePoliciesDocument?
    public let loadedFromBundle: Bool

    public static let compiledFallbackEndRules: [SharingEndRuleDefinition] = [
        SharingEndRuleDefinition(id: "never", label: "Until stopped, 24 hours at most", shortLabel: "Until I stop"),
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

        let resolvedSchema = decodedSchema ?? Self.compiledFallbackSchema
        self.capabilities = resolvedSchema.capabilities
        self.scopes = resolvedSchema.scopes
        self.endRules = resolvedSchema.endRules
        self.surfacePolicies = decodedPolicies
        self.loadedFromBundle = (decodedSchema != nil && decodedPolicies != nil)
    }

    public init(
        schema: SharingGrantsSchema,
        surfacePolicies: SurfacePoliciesDocument? = nil
    ) {
        self.capabilities = schema.capabilities
        self.scopes = schema.scopes
        self.endRules = schema.endRules
        self.surfacePolicies = surfacePolicies
        self.loadedFromBundle = false
    }

    public var defaultCapabilityIDs: Set<String> {
        Set(capabilities.filter(\.defaultEnabled).map(\.id))
    }

    /// The capabilities stand from the least to the most, and each includes the ones before it. This is the most of them.
    public func most(of granted: Set<String>) -> String {
        (capabilities.last { granted.contains($0.id) } ?? capabilities.first)?.id ?? ""
    }

    /// This capability and every one before it.
    public func capabilityIDs(upTo id: String) -> Set<String> {
        guard let last = capabilities.firstIndex(where: { $0.id == id }) else { return [] }
        return Set(capabilities[...last].map(\.id))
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
