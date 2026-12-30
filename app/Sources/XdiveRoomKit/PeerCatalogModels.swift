import Foundation

/// Open-DATA peer kind. Preserves arbitrary custom strings so new peer categories
/// work with zero recompilation.
public enum PeerKind: RawRepresentable, Codable, Sendable, Equatable, Hashable {
    case human
    case ai
    case device
    case custom(String)

    public init(rawValue: String) {
        switch rawValue.lowercased() {
        case "human", "person": self = .human
        case "ai", "agent", "stream", "turn": self = .ai
        case "device", "hardware": self = .device
        default: self = .custom(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .human: return "human"
        case .ai: return "ai"
        case .device: return "device"
        case let .custom(value): return value
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(rawValue: try c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

public enum PeerPresenceState: String, Codable, Sendable, Equatable, CaseIterable {
    case silent
    case listening
    case speaking
    case thinking
    case confirming
    case away
}

public enum RoomPermission: String, Codable, Sendable, Equatable, Comparable {
    case view
    case draw
    case control
    case host

    private var rank: Int {
        switch self {
        case .view: return 0
        case .draw: return 1
        case .control: return 2
        case .host: return 3
        }
    }

    public static func < (lhs: RoomPermission, rhs: RoomPermission) -> Bool {
        lhs.rank < rhs.rank
    }

    /// The room server's own word. A word nobody here knows gives the least, never more than the server meant.
    public init(word: String?) {
        self = word.flatMap { RoomPermission(rawValue: $0.lowercased()) } ?? .view
    }
}

/// Dynamic room participant loaded straight from room state or `/api/peer-catalog`.
/// Contains zero closed vendor or model enumerations.
public struct RoomPeer: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var kind: PeerKind
    public var harnessLabel: String?
    public var modelLabel: String?
    public var providerLabel: String?
    public var accentCSS: String?
    public var cursorSkinID: String?
    public var presence: PeerPresenceState
    public var permission: RoomPermission
    public var deviceLabel: String?
    public var capabilities: [String]
    public var modalities: [String]
    public var installed: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case actorID = "actor_id"
        case displayName = "display_name"
        case name
        case kind
        case actorKind = "actor_kind"
        case harnessKind = "harness_kind"
        case harnessLabel = "harness_label"
        case category
        case modelLabel = "model_label"
        case defaultModel = "default_model"
        case providerLabel = "provider"
        case accentCSS = "accent_css"
        case cursorSkinID = "cursor_skin_id"
        case presence = "voice_state"
        case presenceAlt = "presence"
        case permission
        case access = "acl_mode"
        case isHost = "is_host"
        case deviceLabel = "device_label"
        case capabilities
        case modalities
        case installed
    }

    public init(
        id: String,
        displayName: String,
        kind: PeerKind = .ai,
        harnessLabel: String? = nil,
        modelLabel: String? = nil,
        providerLabel: String? = nil,
        accentCSS: String? = nil,
        cursorSkinID: String? = nil,
        presence: PeerPresenceState = .silent,
        permission: RoomPermission = .draw,
        deviceLabel: String? = nil,
        capabilities: [String] = [],
        modalities: [String] = [],
        installed: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.harnessLabel = harnessLabel
        self.modelLabel = modelLabel
        self.providerLabel = providerLabel
        self.accentCSS = accentCSS
        self.cursorSkinID = cursorSkinID
        self.presence = presence
        self.permission = permission
        self.deviceLabel = deviceLabel
        self.capabilities = capabilities
        self.modalities = modalities
        self.installed = installed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedID = try c.decodeIfPresent(String.self, forKey: .id)
            ?? c.decodeIfPresent(String.self, forKey: .actorID)
            ?? UUID().uuidString
        self.id = resolvedID
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            ?? c.decodeIfPresent(String.self, forKey: .name)
            ?? resolvedID
        if let explicitKind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? c.decodeIfPresent(PeerKind.self, forKey: .actorKind) {
            self.kind = explicitKind
        } else if let harnessKind = try c.decodeIfPresent(String.self, forKey: .harnessKind) {
            self.kind = PeerKind(rawValue: harnessKind)
        } else {
            self.kind = .ai
        }
        self.harnessLabel = try c.decodeIfPresent(String.self, forKey: .harnessLabel)
            ?? c.decodeIfPresent(String.self, forKey: .category)
        self.modelLabel = try c.decodeIfPresent(String.self, forKey: .modelLabel)
            ?? c.decodeIfPresent(String.self, forKey: .defaultModel)
        self.providerLabel = try c.decodeIfPresent(String.self, forKey: .providerLabel)
        self.accentCSS = try c.decodeIfPresent(String.self, forKey: .accentCSS)
        self.cursorSkinID = try c.decodeIfPresent(String.self, forKey: .cursorSkinID)
        let rawPresence = try c.decodeIfPresent(PeerPresenceState.self, forKey: .presence)
            ?? c.decodeIfPresent(PeerPresenceState.self, forKey: .presenceAlt)
        self.presence = rawPresence ?? .silent
        if try c.decodeIfPresent(Bool.self, forKey: .isHost) == true {
            self.permission = .host
        } else if let word = try c.decodeIfPresent(String.self, forKey: .access) ?? c.decodeIfPresent(String.self, forKey: .permission) {
            self.permission = RoomPermission(word: word)
        } else {
            self.permission = .draw
        }
        self.deviceLabel = try c.decodeIfPresent(String.self, forKey: .deviceLabel)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        self.modalities = try c.decodeIfPresent([String].self, forKey: .modalities) ?? []
        self.installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(harnessLabel, forKey: .harnessLabel)
        try c.encodeIfPresent(modelLabel, forKey: .modelLabel)
        try c.encodeIfPresent(providerLabel, forKey: .providerLabel)
        try c.encodeIfPresent(accentCSS, forKey: .accentCSS)
        try c.encodeIfPresent(cursorSkinID, forKey: .cursorSkinID)
        try c.encode(presence, forKey: .presence)
        try c.encode(permission, forKey: .permission)
        try c.encodeIfPresent(deviceLabel, forKey: .deviceLabel)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(modalities, forKey: .modalities)
        try c.encode(installed, forKey: .installed)
    }

    public var monogram: String {
        let words = displayName
            .split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
            .prefix(2)
        let chars = words.compactMap { $0.first }.map { String($0).uppercased() }.joined()
        return chars.isEmpty ? "?" : chars
    }
}

public struct PeerCatalogItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var harnessKind: String
    public var category: String?
    public var provider: String?
    public var protocolDialect: String?
    public var defaultModel: String?
    public var endpointURL: String?
    public var installed: Bool
    public var billingTier: String?
    public var accentCSS: String?
    public var capabilities: [String]
    public var modalities: [String]
    public var operatedTargets: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case harnessKind = "harness_kind"
        case category
        case provider
        case protocolDialect = "protocol_dialect"
        case defaultModel = "default_model"
        case endpointURL = "endpoint_url"
        case installed
        case billingTier = "billing_tier"
        case accentCSS = "accent_css"
        case capabilities
        case modalities
        case operatedTargets = "operated_targets"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? self.id
        self.harnessKind = try c.decodeIfPresent(String.self, forKey: .harnessKind) ?? "turn"
        self.category = try c.decodeIfPresent(String.self, forKey: .category)
        self.provider = try c.decodeIfPresent(String.self, forKey: .provider)
        self.protocolDialect = try c.decodeIfPresent(String.self, forKey: .protocolDialect)
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        self.endpointURL = try c.decodeIfPresent(String.self, forKey: .endpointURL)
        self.installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? true
        self.billingTier = try c.decodeIfPresent(String.self, forKey: .billingTier)
        self.accentCSS = try c.decodeIfPresent(String.self, forKey: .accentCSS)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        self.modalities = try c.decodeIfPresent([String].self, forKey: .modalities) ?? []
        self.operatedTargets = try c.decodeIfPresent([String].self, forKey: .operatedTargets) ?? []
    }

    public func toRoomPeer() -> RoomPeer {
        RoomPeer(
            id: id,
            displayName: name,
            kind: PeerKind(rawValue: harnessKind),
            harnessLabel: category ?? harnessKind,
            modelLabel: defaultModel,
            providerLabel: provider,
            accentCSS: accentCSS,
            presence: .silent,
            permission: .draw,
            capabilities: capabilities,
            modalities: modalities,
            installed: installed
        )
    }
}

public struct PeerCatalogGroup: Codable, Sendable, Equatable, Identifiable {
    public var kind: String
    public var label: String
    public var defaultCapabilities: [String]
    public var items: [PeerCatalogItem]

    public var id: String { kind }

    enum CodingKeys: String, CodingKey {
        case kind
        case label
        case defaultCapabilities = "default_capabilities"
        case items
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? self.kind
        self.defaultCapabilities = try c.decodeIfPresent([String].self, forKey: .defaultCapabilities) ?? []
        self.items = try c.decodeIfPresent([PeerCatalogItem].self, forKey: .items) ?? []
    }
}

/// Decodes both grouped service `/api/peer-catalog` responses and flat `peers`/`actors` arrays.
public struct PeerCatalogResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var allowCustom: Bool
    public var groups: [PeerCatalogGroup]
    public var flatPeers: [RoomPeer]

    enum CodingKeys: String, CodingKey {
        case ok
        case allowCustom = "allow_custom"
        case groups
        case peers
        case actors
    }

    public init(ok: Bool = true, allowCustom: Bool = true, groups: [PeerCatalogGroup] = [], flatPeers: [RoomPeer] = []) {
        self.ok = ok
        self.allowCustom = allowCustom
        self.groups = groups
        self.flatPeers = flatPeers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.allowCustom = try c.decodeIfPresent(Bool.self, forKey: .allowCustom) ?? true
        self.groups = try c.decodeIfPresent([PeerCatalogGroup].self, forKey: .groups) ?? []
        let peers = try c.decodeIfPresent([RoomPeer].self, forKey: .peers) ?? []
        let actors = try c.decodeIfPresent([RoomPeer].self, forKey: .actors) ?? []
        self.flatPeers = peers.isEmpty ? actors : peers
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(allowCustom, forKey: .allowCustom)
        try c.encode(groups, forKey: .groups)
        try c.encode(flatPeers, forKey: .peers)
    }

    public var allPeers: [RoomPeer] {
        var seen: Set<String> = []
        var result: [RoomPeer] = []
        for peer in flatPeers {
            if seen.insert(peer.id).inserted {
                result.append(peer)
            }
        }
        for group in groups {
            for item in group.items {
                if seen.insert(item.id).inserted {
                    result.append(item.toRoomPeer())
                }
            }
        }
        return result
    }
}

/// Honest 5-state remote host wake model — never reports fake online state.
public enum DeviceWakeState: String, Codable, Sendable, Equatable, CaseIterable {
    case awakeUnlocked = "awake_unlocked"
    case awakeLocked = "awake_locked"
    case sleeping = "sleeping"
    case waking = "waking"
    case offline = "offline"

    public var label: String {
        switch self {
        case .awakeUnlocked: return "Live"
        case .awakeLocked: return "Locked"
        case .sleeping: return "Sleeping"
        case .waking: return "Waking"
        case .offline: return "Offline"
        }
    }
}

public enum ReachabilityRouteKind: String, Codable, Sendable, Equatable {
    case lan
    case joinRelay = "join_relay"
    case customRelay = "custom_relay"
}

public struct ReachabilityRoute: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: ReachabilityRouteKind
    public var origin: URL
    public var priority: Int
    public var supportsWebSocket: Bool
    public var label: String

    public init(
        id: String,
        kind: ReachabilityRouteKind,
        origin: URL,
        priority: Int,
        supportsWebSocket: Bool = true,
        label: String
    ) {
        self.id = id
        self.kind = kind
        self.origin = origin
        self.priority = priority
        self.supportsWebSocket = supportsWebSocket
        self.label = label
    }
}

public struct RoomSurfaceDescriptor: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var aspectRatio: Double

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case aspectRatio = "aspect_ratio"
    }

    /// The room server's own names for the same things.
    private enum ServerKeys: String, CodingKey {
        case id = "surface_id"
        case title, width, height
    }

    public init(id: String, label: String, aspectRatio: Double = 16.0 / 10.0) {
        self.id = id
        self.label = label
        self.aspectRatio = aspectRatio
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), server = try decoder.container(keyedBy: ServerKeys.self)
        let id = try c.decodeIfPresent(String.self, forKey: .id) ?? server.decode(String.self, forKey: .id)
        let width = try server.decodeIfPresent(Double.self, forKey: .width) ?? 0, height = try server.decodeIfPresent(Double.self, forKey: .height) ?? 0
        self.init(
            id: id,
            label: try c.decodeIfPresent(String.self, forKey: .label) ?? server.decodeIfPresent(String.self, forKey: .title) ?? id,
            aspectRatio: try c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? (width > 0 && height > 0 ? width / height : 16.0 / 10.0)
        )
    }
}

public struct ConfirmActionItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var actorID: String
    public var actorLabel: String
    public var summary: String
    public var risk: String
    public var expiresAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case actorID = "actor_id"
        case actorLabel = "actor_label"
        case summary
        case risk
        case expiresAtMs = "expires_at_ms"
    }

    public init(
        id: String,
        actorID: String,
        actorLabel: String,
        summary: String,
        risk: String = "low",
        expiresAtMs: Int64? = nil
    ) {
        self.id = id
        self.actorID = actorID
        self.actorLabel = actorLabel
        self.summary = summary
        self.risk = risk
        self.expiresAtMs = expiresAtMs
    }

    public var isDestructive: Bool {
        let normalized = risk.lowercased()
        return normalized == "destructive" || normalized == "spend" || normalized == "high"
    }
}

public struct RoomSnapshot: Codable, Sendable, Equatable {
    public var roomID: String
    public var title: String
    public var wakeState: DeviceWakeState
    public var myPermission: RoomPermission
    public var peers: [RoomPeer]
    public var surfaces: [RoomSurfaceDescriptor]
    public var activeSurfaceID: String?
    public var activeCaption: String?
    public var attentionHolder: String?
    public var attentionSeq: UInt64
    public var pendingConfirm: ConfirmActionItem?
    public var revoked: Bool
    public var updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case roomID = "room_id"
        case title
        case wakeState = "wake_state"
        case myPermission = "my_permission"
        case peers
        case surfaces
        case activeSurfaceID = "active_surface_id"
        case activeCaption = "active_caption"
        case attentionHolder = "attention_holder"
        case attentionSeq = "attention_seq"
        case pendingConfirm = "pending_confirm"
        case revoked
        case updatedAtMs = "updated_at_ms"
    }

    public init(
        roomID: String,
        title: String = "Live room",
        wakeState: DeviceWakeState = .offline,
        myPermission: RoomPermission = .draw,
        peers: [RoomPeer] = [],
        surfaces: [RoomSurfaceDescriptor] = [],
        activeSurfaceID: String? = nil,
        activeCaption: String? = nil,
        attentionHolder: String? = nil,
        attentionSeq: UInt64 = 0,
        pendingConfirm: ConfirmActionItem? = nil,
        revoked: Bool = false,
        updatedAtMs: Int64 = 0
    ) {
        self.roomID = roomID
        self.title = title
        self.wakeState = wakeState
        self.myPermission = myPermission
        self.peers = peers
        self.surfaces = surfaces
        self.activeSurfaceID = activeSurfaceID
        self.activeCaption = activeCaption
        self.attentionHolder = attentionHolder
        self.attentionSeq = attentionSeq
        self.pendingConfirm = pendingConfirm
        self.revoked = revoked
        self.updatedAtMs = updatedAtMs
    }

    /// Reads a room as the computer beside the phone writes it, and as the room server does (it names no title, wake state
    /// or permission: RoomFacts fills those in from the people).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            roomID: try c.decode(String.self, forKey: .roomID),
            title: try c.decodeIfPresent(String.self, forKey: .title) ?? "Live room",
            wakeState: try c.decodeIfPresent(DeviceWakeState.self, forKey: .wakeState) ?? .offline,
            myPermission: RoomPermission(word: try c.decodeIfPresent(String.self, forKey: .myPermission)),
            peers: try c.decodeIfPresent([RoomPeer].self, forKey: .peers) ?? [],
            surfaces: try c.decodeIfPresent([RoomSurfaceDescriptor].self, forKey: .surfaces) ?? [],
            activeSurfaceID: try c.decodeIfPresent(String.self, forKey: .activeSurfaceID),
            activeCaption: try c.decodeIfPresent(String.self, forKey: .activeCaption),
            attentionHolder: try c.decodeIfPresent(String.self, forKey: .attentionHolder),
            attentionSeq: try c.decodeIfPresent(UInt64.self, forKey: .attentionSeq) ?? 0,
            pendingConfirm: try c.decodeIfPresent(ConfirmActionItem.self, forKey: .pendingConfirm),
            revoked: try c.decodeIfPresent(Bool.self, forKey: .revoked) ?? false,
            updatedAtMs: try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        )
    }
}

public enum SurfaceEdge: String, Codable, Sendable, Equatable, CaseIterable {
    case left
    case right
    case top
    case bottom

    public var opposite: SurfaceEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}

/// Wire contract matching `xdive-service` `/v1/surfaces/cursor-handoff` and `xdive-cursors` DataChannel.
public struct CursorHandoffEvent: Codable, Sendable, Equatable, Identifiable {
    public var handoffID: String
    public var roomID: String?
    public var fromDeviceID: String
    public var toDeviceID: String
    public var fromEdge: SurfaceEdge
    public var toEdge: SurfaceEdge
    public var normalizedY: Double
    public var targetXNorm: Double
    public var targetYNorm: Double
    public var velocityPtS: Double
    public var sentMonoMs: Int64
    public var cursorSkinID: String?
    public var peerID: String?
    public var accentCSS: String?
    public var ttlMs: Int64

    public var id: String { handoffID }

    enum CodingKeys: String, CodingKey {
        case handoffID = "handoff_id"
        case roomID = "room_id"
        case fromDeviceID = "from_device_id"
        case toDeviceID = "to_device_id"
        case fromEdge = "from_edge"
        case toEdge = "to_edge"
        case normalizedY = "normalized_y"
        case targetXNorm = "target_x_norm"
        case targetYNorm = "target_y_norm"
        case velocityPtS = "velocity_pt_s"
        case sentMonoMs = "sent_mono_ms"
        case cursorSkinID = "cursor_skin_id"
        case peerID = "peer_id"
        case accentCSS = "accent_css"
        case ttlMs = "ttl_ms"
    }

    public init(
        handoffID: String = "hf_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))",
        roomID: String? = nil,
        fromDeviceID: String,
        toDeviceID: String,
        fromEdge: SurfaceEdge = .right,
        toEdge: SurfaceEdge = .left,
        normalizedY: Double = 0.48,
        targetXNorm: Double = 0.50,
        targetYNorm: Double = 0.50,
        velocityPtS: Double = 1480.0,
        sentMonoMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        cursorSkinID: String? = nil,
        peerID: String? = nil,
        accentCSS: String? = nil,
        ttlMs: Int64 = 1200
    ) {
        self.handoffID = handoffID
        self.roomID = roomID
        self.fromDeviceID = fromDeviceID
        self.toDeviceID = toDeviceID
        self.fromEdge = fromEdge
        self.toEdge = toEdge
        self.normalizedY = min(max(normalizedY, 0.05), 0.95)
        self.targetXNorm = min(max(targetXNorm, 0.05), 0.95)
        self.targetYNorm = min(max(targetYNorm, 0.05), 0.95)
        self.velocityPtS = max(velocityPtS, 0.0)
        self.sentMonoMs = sentMonoMs
        self.cursorSkinID = cursorSkinID
        self.peerID = peerID
        self.accentCSS = accentCSS
        self.ttlMs = max(ttlMs, 200)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.handoffID = try c.decode(String.self, forKey: .handoffID)
        self.roomID = try c.decodeIfPresent(String.self, forKey: .roomID)
        self.fromDeviceID = try c.decodeIfPresent(String.self, forKey: .fromDeviceID) ?? "host"
        self.toDeviceID = try c.decodeIfPresent(String.self, forKey: .toDeviceID) ?? "phone"
        self.fromEdge = try c.decodeIfPresent(SurfaceEdge.self, forKey: .fromEdge) ?? .right
        self.toEdge = try c.decodeIfPresent(SurfaceEdge.self, forKey: .toEdge) ?? self.fromEdge.opposite
        let ny = try c.decodeIfPresent(Double.self, forKey: .normalizedY) ?? 0.48
        self.normalizedY = min(max(ny, 0.05), 0.95)
        let tx = try c.decodeIfPresent(Double.self, forKey: .targetXNorm) ?? 0.50
        let ty = try c.decodeIfPresent(Double.self, forKey: .targetYNorm) ?? 0.50
        self.targetXNorm = min(max(tx, 0.05), 0.95)
        self.targetYNorm = min(max(ty, 0.05), 0.95)
        self.velocityPtS = max(try c.decodeIfPresent(Double.self, forKey: .velocityPtS) ?? 1480.0, 0.0)
        self.sentMonoMs = try c.decodeIfPresent(Int64.self, forKey: .sentMonoMs) ?? Int64(Date().timeIntervalSince1970 * 1000)
        self.cursorSkinID = try c.decodeIfPresent(String.self, forKey: .cursorSkinID)
        self.peerID = try c.decodeIfPresent(String.self, forKey: .peerID)
        self.accentCSS = try c.decodeIfPresent(String.self, forKey: .accentCSS)
        self.ttlMs = max(try c.decodeIfPresent(Int64.self, forKey: .ttlMs) ?? 1200, 200)
    }
}

public struct WatchPairMintResult: Codable, Sendable, Equatable {
    public var code: String
    public var roomID: String
    public var expiresAtMs: Int64
    public var originURL: String

    enum CodingKeys: String, CodingKey {
        case code
        case roomID = "room_id"
        case expiresAtMs = "expires_at_ms"
        case originURL = "origin_url"
    }

    public init(code: String, roomID: String, expiresAtMs: Int64, originURL: String) {
        self.code = code
        self.roomID = roomID
        self.expiresAtMs = expiresAtMs
        self.originURL = originURL
    }
}

public struct WatchPairRedeemResult: Codable, Sendable, Equatable {
    public var roomID: String
    public var watchRoomToken: String
    public var originURL: String
    public var e2eeKeyBase64URL: String?
    public var scopes: [String]
    public var expiresAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case roomID = "room_id"
        case watchRoomToken = "watch_room_token"
        case originURL = "origin_url"
        case e2eeKeyBase64URL = "e2ee_key_b64"
        case scopes
        case expiresAtMs = "expires_at_ms"
    }

    public init(
        roomID: String,
        watchRoomToken: String,
        originURL: String,
        e2eeKeyBase64URL: String? = nil,
        scopes: [String] = ["room:read", "room:steer", "room:approve:low", "audio:attention", "haptic:recv"],
        expiresAtMs: Int64
    ) {
        self.roomID = roomID
        self.watchRoomToken = watchRoomToken
        self.originURL = originURL
        self.e2eeKeyBase64URL = e2eeKeyBase64URL
        self.scopes = scopes
        self.expiresAtMs = expiresAtMs
    }
}

public struct WatchHapticEvent: Codable, Sendable, Equatable {
    public var type: String
    public var at: Double
    public var intensity: Double
    public var sharpness: Double
    public var duration: Double?

    public init(type: String, at: Double = 0.0, intensity: Double = 0.7, sharpness: Double = 0.6, duration: Double? = nil) {
        self.type = type
        self.at = at
        self.intensity = intensity
        self.sharpness = sharpness
        self.duration = duration
    }
}

public struct WatchFeelMoment: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var feel: String
    public var eventKind: String
    public var matchKey: String
    public var matchValue: String
    public var repeatGapMs: Int64
    public var events: [WatchHapticEvent]

    public init(
        id: String,
        feel: String,
        eventKind: String,
        matchKey: String,
        matchValue: String,
        repeatGapMs: Int64 = 1500,
        events: [WatchHapticEvent]
    ) {
        self.id = id
        self.feel = feel
        self.eventKind = eventKind
        self.matchKey = matchKey
        self.matchValue = matchValue
        self.repeatGapMs = repeatGapMs
        self.events = events
    }
}

/// Offline-safe action queued in FIFO order when Wi-Fi <-> cellular transitions drop packets.
public enum SurfaceActionKind: String, Codable, Sendable, Equatable {
    case voiceSteer = "actor_steer"
    case spatialStroke = "spatial_stroke"
    case pointPing = "point_ping"
    case confirmDecision = "confirm_decision"
    case cursorHandoff = "cursor_handoff"
    case attentionClaim = "attention_claim"
}

public struct SurfaceAction: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var roomID: String
    public var kind: SurfaceActionKind
    public var payloadJSON: Data
    public var createdAtMs: Int64
    public var attempts: Int

    public init(
        id: String = UUID().uuidString,
        roomID: String,
        kind: SurfaceActionKind,
        payloadJSON: Data,
        createdAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        attempts: Int = 0
    ) {
        self.id = id
        self.roomID = roomID
        self.kind = kind
        self.payloadJSON = payloadJSON
        self.createdAtMs = createdAtMs
        self.attempts = attempts
    }
}
