import AppKit
import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Open-DATA Peer Catalog & Multi-Room Wire Models (Zero Closed Vendor Enums)

struct PeerCatalogPayload: Codable, Equatable, Sendable {
    var ok: Bool
    var allowCustom: Bool
    var groups: [PeerCatalogGroup]

    enum CodingKeys: String, CodingKey {
        case ok
        case allowCustom = "allow_custom"
        case groups
    }

    init(ok: Bool = true, allowCustom: Bool = true, groups: [PeerCatalogGroup] = []) {
        self.ok = ok
        self.allowCustom = allowCustom
        self.groups = groups
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.allowCustom = try c.decodeIfPresent(Bool.self, forKey: .allowCustom) ?? true
        self.groups = try c.decodeIfPresent([PeerCatalogGroup].self, forKey: .groups) ?? []
    }
}

struct PeerCatalogGroup: Codable, Equatable, Identifiable, Sendable {
    var kind: String
    var label: String
    var items: [PeerCatalogItem]

    var id: String { kind }

    enum CodingKeys: String, CodingKey {
        case kind
        case label
        case items
    }

    init(kind: String, label: String, items: [PeerCatalogItem] = []) {
        self.kind = kind
        self.label = label
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedKind = try c.decode(String.self, forKey: .kind)
        self.kind = decodedKind
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? decodedKind
        self.items = try c.decodeIfPresent([PeerCatalogItem].self, forKey: .items) ?? []
    }
}

struct PeerSetupMethod: Codable, Equatable, Identifiable, Sendable {
    var kind: String
    var label: String?
    var envVar: String?
    var keychainAccount: String?
    var provider: String?
    var verifyProvider: String?
    var keyURL: String?
    var binary: String?
    var installCommand: String?
    var docsURL: String?
    var mcpHarnessID: String?
    var mcpConnected: Bool?
    var configPath: String?
    var endpoint: String?
    var endpointEnv: String?
    var localCacheHint: String?
    var hfRepoID: String?
    var connectHint: String?

    var id: String {
        let token = envVar ?? binary ?? mcpHarnessID ?? endpoint ?? hfRepoID ?? label ?? "default"
        return "\(kind):\(token)"
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case label
        case envVar = "env_var"
        case keychainAccount = "keychain_account"
        case provider
        case verifyProvider = "verify_provider"
        case keyURL = "key_url"
        case binary
        case installCommand = "install_command"
        case installCmd = "install_cmd"
        case docsURL = "docs_url"
        case mcpHarnessID = "mcp_harness_id"
        case mcpConnected = "mcp_connected"
        case configPath = "config_path"
        case endpoint
        case defaultEndpoint = "default_endpoint"
        case endpointEnv = "endpoint_env"
        case localCacheHint = "local_cache_hint"
        case hfRepoID = "hf_repo_id"
        case connectHint = "connect_hint"
    }

    init(
        kind: String,
        label: String? = nil,
        envVar: String? = nil,
        keychainAccount: String? = nil,
        provider: String? = nil,
        verifyProvider: String? = nil,
        keyURL: String? = nil,
        binary: String? = nil,
        installCommand: String? = nil,
        docsURL: String? = nil,
        mcpHarnessID: String? = nil,
        mcpConnected: Bool? = nil,
        configPath: String? = nil,
        endpoint: String? = nil,
        endpointEnv: String? = nil,
        localCacheHint: String? = nil,
        hfRepoID: String? = nil,
        connectHint: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.envVar = envVar
        self.keychainAccount = keychainAccount
        self.provider = provider
        self.verifyProvider = verifyProvider
        self.keyURL = keyURL
        self.binary = binary
        self.installCommand = installCommand
        self.docsURL = docsURL
        self.mcpHarnessID = mcpHarnessID
        self.mcpConnected = mcpConnected
        self.configPath = configPath
        self.endpoint = endpoint
        self.endpointEnv = endpointEnv
        self.localCacheHint = localCacheHint
        self.hfRepoID = hfRepoID
        self.connectHint = connectHint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "custom_hint"
        self.label = try c.decodeIfPresent(String.self, forKey: .label)
        self.envVar = try c.decodeIfPresent(String.self, forKey: .envVar)
        self.keychainAccount = try c.decodeIfPresent(String.self, forKey: .keychainAccount)
        self.provider = try c.decodeIfPresent(String.self, forKey: .provider)
        self.verifyProvider = try c.decodeIfPresent(String.self, forKey: .verifyProvider)
        self.keyURL = try c.decodeIfPresent(String.self, forKey: .keyURL)
        self.binary = try c.decodeIfPresent(String.self, forKey: .binary)
        let cmdA = try c.decodeIfPresent(String.self, forKey: .installCommand)
        let cmdB = try c.decodeIfPresent(String.self, forKey: .installCmd)
        self.installCommand = cmdA ?? cmdB
        self.docsURL = try c.decodeIfPresent(String.self, forKey: .docsURL)
        self.mcpHarnessID = try c.decodeIfPresent(String.self, forKey: .mcpHarnessID)
        self.mcpConnected = try c.decodeIfPresent(Bool.self, forKey: .mcpConnected)
        self.configPath = try c.decodeIfPresent(String.self, forKey: .configPath)
        let epA = try c.decodeIfPresent(String.self, forKey: .endpoint)
        let epB = try c.decodeIfPresent(String.self, forKey: .defaultEndpoint)
        self.endpoint = epA ?? epB
        self.endpointEnv = try c.decodeIfPresent(String.self, forKey: .endpointEnv)
        self.localCacheHint = try c.decodeIfPresent(String.self, forKey: .localCacheHint)
        self.hfRepoID = try c.decodeIfPresent(String.self, forKey: .hfRepoID)
        self.connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(envVar, forKey: .envVar)
        try c.encodeIfPresent(keychainAccount, forKey: .keychainAccount)
        try c.encodeIfPresent(provider, forKey: .provider)
        try c.encodeIfPresent(verifyProvider, forKey: .verifyProvider)
        try c.encodeIfPresent(keyURL, forKey: .keyURL)
        try c.encodeIfPresent(binary, forKey: .binary)
        try c.encodeIfPresent(installCommand, forKey: .installCommand)
        try c.encodeIfPresent(docsURL, forKey: .docsURL)
        try c.encodeIfPresent(mcpHarnessID, forKey: .mcpHarnessID)
        try c.encodeIfPresent(mcpConnected, forKey: .mcpConnected)
        try c.encodeIfPresent(configPath, forKey: .configPath)
        try c.encodeIfPresent(endpoint, forKey: .endpoint)
        try c.encodeIfPresent(endpointEnv, forKey: .endpointEnv)
        try c.encodeIfPresent(localCacheHint, forKey: .localCacheHint)
        try c.encodeIfPresent(hfRepoID, forKey: .hfRepoID)
        try c.encodeIfPresent(connectHint, forKey: .connectHint)
    }
}

struct PeerSetupSpec: Codable, Equatable, Sendable {
    var readyState: String?
    var methods: [PeerSetupMethod]
    var envVar: String?
    var endpointEnv: String?
    var installCommand: String?
    var docsURL: String?
    var connectHint: String?

    enum CodingKeys: String, CodingKey {
        case readyState = "ready_state"
        case methods
        case envVar = "env_var"
        case endpointEnv = "endpoint_env"
        case installCommand = "install_command"
        case installCmd = "install_cmd"
        case docsURL = "docs_url"
        case connectHint = "connect_hint"
    }

    init(
        readyState: String? = nil,
        methods: [PeerSetupMethod] = [],
        envVar: String? = nil,
        endpointEnv: String? = nil,
        installCommand: String? = nil,
        docsURL: String? = nil,
        connectHint: String? = nil
    ) {
        self.readyState = readyState
        self.methods = methods
        self.envVar = envVar
        self.endpointEnv = endpointEnv
        self.installCommand = installCommand
        self.docsURL = docsURL
        self.connectHint = connectHint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.readyState = try c.decodeIfPresent(String.self, forKey: .readyState)
        self.methods = try c.decodeIfPresent([PeerSetupMethod].self, forKey: .methods) ?? []
        self.envVar = try c.decodeIfPresent(String.self, forKey: .envVar)
        self.endpointEnv = try c.decodeIfPresent(String.self, forKey: .endpointEnv)
        let cmdA = try c.decodeIfPresent(String.self, forKey: .installCommand)
        let cmdB = try c.decodeIfPresent(String.self, forKey: .installCmd)
        self.installCommand = cmdA ?? cmdB
        self.docsURL = try c.decodeIfPresent(String.self, forKey: .docsURL)
        self.connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(readyState, forKey: .readyState)
        try c.encode(methods, forKey: .methods)
        try c.encodeIfPresent(envVar, forKey: .envVar)
        try c.encodeIfPresent(endpointEnv, forKey: .endpointEnv)
        try c.encodeIfPresent(installCommand, forKey: .installCommand)
        try c.encodeIfPresent(docsURL, forKey: .docsURL)
        try c.encodeIfPresent(connectHint, forKey: .connectHint)
    }
}

struct PeerContextPointer: Codable, Equatable, Identifiable, Sendable {
    var kind: String
    var uri: String
    var label: String?
    var readOnly: Bool
    var optional: Bool

    var id: String { "\(kind):\(uri)" }

    enum CodingKeys: String, CodingKey {
        case kind
        case uri
        case label
        case readOnly = "read_only"
        case optional
    }

    init(
        kind: String = "file",
        uri: String,
        label: String? = nil,
        readOnly: Bool = true,
        optional: Bool = true
    ) {
        self.kind = kind
        self.uri = uri
        self.label = label
        self.readOnly = readOnly
        self.optional = optional
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "file"
        self.uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? ""
        self.label = try c.decodeIfPresent(String.self, forKey: .label)
        self.readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? true
        self.optional = try c.decodeIfPresent(Bool.self, forKey: .optional) ?? true
    }
}

struct PeerContextProfile: Codable, Equatable, Sendable {
    var mode: String
    var pointers: [PeerContextPointer]
    var maxBytes: Int?
    var inheritRoomContext: Bool?

    enum CodingKeys: String, CodingKey {
        case mode
        case pointers
        case maxBytes = "max_bytes"
        case inheritRoomContext = "inherit_room_context"
    }

    init(
        mode: String = "none",
        pointers: [PeerContextPointer] = [],
        maxBytes: Int? = nil,
        inheritRoomContext: Bool? = nil
    ) {
        self.mode = mode
        self.pointers = pointers
        self.maxBytes = maxBytes
        self.inheritRoomContext = inheritRoomContext
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "none"
        self.pointers = try c.decodeIfPresent([PeerContextPointer].self, forKey: .pointers) ?? []
        self.maxBytes = try c.decodeIfPresent(Int.self, forKey: .maxBytes)
        self.inheritRoomContext = try c.decodeIfPresent(Bool.self, forKey: .inheritRoomContext)
    }
}

struct TeamMemberDefinition: Codable, Equatable, Identifiable, Sendable {
    var peerID: String
    var roleLabel: String?
    var autoJoin: Bool?

    var id: String { peerID }

    enum CodingKeys: String, CodingKey {
        case peerID = "peer_id"
        case roleLabel = "role_label"
        case autoJoin = "auto_join"
    }

    init(peerID: String, roleLabel: String? = nil, autoJoin: Bool? = true) {
        self.peerID = peerID
        self.roleLabel = roleLabel
        self.autoJoin = autoJoin
    }
}

struct TeamDefinition: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var slug: String
    var name: String
    var members: [TeamMemberDefinition]
    var sharedContextProfile: PeerContextProfile?

    enum CodingKeys: String, CodingKey {
        case id
        case slug
        case name
        case members
        case sharedContextProfile = "shared_context_profile"
    }

    init(
        id: String,
        slug: String,
        name: String,
        members: [TeamMemberDefinition] = [],
        sharedContextProfile: PeerContextProfile? = nil
    ) {
        self.id = id
        self.slug = slug
        self.name = name
        self.members = members
        self.sharedContextProfile = sharedContextProfile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        self.id = decodedID
        self.slug = try c.decodeIfPresent(String.self, forKey: .slug) ?? decodedID
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? decodedID
        self.members = try c.decodeIfPresent([TeamMemberDefinition].self, forKey: .members) ?? []
        self.sharedContextProfile = try c.decodeIfPresent(PeerContextProfile.self, forKey: .sharedContextProfile)
    }
}

struct SelectedHarnessesPayload: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var completedOnboardingMultiselect: Bool
    var selectedTurnIDs: [String]
    var selectedStreamIDs: [String]
    var selectedIDs: [String]?
    var hiddenIDs: [String]
    var importedCatalogPacks: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case completedOnboardingMultiselect = "completed_onboarding_multiselect"
        case selectedTurnIDs = "selected_turn_ids"
        case selectedStreamIDs = "selected_stream_ids"
        case selectedIDs = "selected_ids"
        case hiddenIDs = "hidden_ids"
        case importedCatalogPacks = "imported_catalog_packs"
    }

    init(
        schemaVersion: Int = 1,
        completedOnboardingMultiselect: Bool = true,
        selectedTurnIDs: [String] = [],
        selectedStreamIDs: [String] = [],
        selectedIDs: [String]? = nil,
        hiddenIDs: [String] = [],
        importedCatalogPacks: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.completedOnboardingMultiselect = completedOnboardingMultiselect
        self.selectedTurnIDs = selectedTurnIDs
        self.selectedStreamIDs = selectedStreamIDs
        self.selectedIDs = selectedIDs
        self.hiddenIDs = hiddenIDs
        self.importedCatalogPacks = importedCatalogPacks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.completedOnboardingMultiselect = try c.decodeIfPresent(Bool.self, forKey: .completedOnboardingMultiselect) ?? false
        self.selectedTurnIDs = try c.decodeIfPresent([String].self, forKey: .selectedTurnIDs) ?? []
        self.selectedStreamIDs = try c.decodeIfPresent([String].self, forKey: .selectedStreamIDs) ?? []
        self.selectedIDs = try c.decodeIfPresent([String].self, forKey: .selectedIDs)
        self.hiddenIDs = try c.decodeIfPresent([String].self, forKey: .hiddenIDs) ?? []
        self.importedCatalogPacks = try c.decodeIfPresent([String].self, forKey: .importedCatalogPacks) ?? []
    }

    var allSelectedIDs: Set<String> {
        var set = Set(selectedTurnIDs)
        set.formUnion(selectedStreamIDs)
        if let selectedIDs {
            set.formUnion(selectedIDs)
        }
        return set
    }
}

struct CustomAdapterRegistrationRequest: Codable, Equatable, Sendable {
    var id: String?
    var name: String
    var harnessKind: String
    var protocolDialect: String?
    var endpointURL: String?
    var command: String?
    var defaultModel: String?
    var apiKeyEnv: String?
    var modalities: [String]?
    var operatedTargets: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case harnessKind = "harness_kind"
        case protocolDialect = "protocol_dialect"
        case endpointURL = "endpoint_url"
        case command
        case defaultModel = "default_model"
        case apiKeyEnv = "api_key_env"
        case modalities
        case operatedTargets = "operated_targets"
    }

    init(
        id: String? = nil,
        name: String,
        harnessKind: String,
        protocolDialect: String? = nil,
        endpointURL: String? = nil,
        command: String? = nil,
        defaultModel: String? = nil,
        apiKeyEnv: String? = nil,
        modalities: [String]? = nil,
        operatedTargets: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.harnessKind = harnessKind
        self.protocolDialect = protocolDialect
        self.endpointURL = endpointURL
        self.command = command
        self.defaultModel = defaultModel
        self.apiKeyEnv = apiKeyEnv
        self.modalities = modalities
        self.operatedTargets = operatedTargets
    }
}

struct HarnessOverrideEntry: Codable, Equatable, Sendable {
    var endpointURL: String?
    var contextProfile: PeerContextProfile?

    enum CodingKeys: String, CodingKey {
        case endpointURL = "endpoint_url"
        case contextProfile = "context_profile"
    }

    init(endpointURL: String? = nil, contextProfile: PeerContextProfile? = nil) {
        self.endpointURL = endpointURL
        self.contextProfile = contextProfile
    }
}

/// Atomic local store for `~/.xdive/harness-overrides.json` (context pointers & custom local endpoints;
/// NEVER stores API keys or secrets).
enum HarnessOverridesStore {
    struct Document: Codable, Equatable, Sendable {
        var schemaVersion: Int
        var overrides: [String: HarnessOverrideEntry]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case overrides
        }

        init(schemaVersion: Int = 1, overrides: [String: HarnessOverrideEntry] = [:]) {
            self.schemaVersion = schemaVersion
            self.overrides = overrides
        }
    }

    static func defaultURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".xdive/harness-overrides.json")
    }

    static func load(url: URL = defaultURL()) -> [String: HarnessOverrideEntry] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        if let doc = try? JSONDecoder().decode(Document.self, from: data) {
            return doc.overrides
        }
        if let direct = try? JSONDecoder().decode([String: HarnessOverrideEntry].self, from: data) {
            return direct
        }
        return [:]
    }

    @discardableResult
    static func save(_ overrides: [String: HarnessOverrideEntry], url: URL = defaultURL()) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Document(schemaVersion: 1, overrides: overrides))
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func override(for harnessID: String, url: URL = defaultURL()) -> HarnessOverrideEntry {
        load(url: url)[harnessID] ?? HarnessOverrideEntry()
    }

    @discardableResult
    static func upsert(harnessID: String, entry: HarnessOverrideEntry, url: URL = defaultURL()) -> Bool {
        var map = load(url: url)
        map[harnessID] = entry
        return save(map, url: url)
    }
}

struct PeerCatalogItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var harnessKind: String
    var modalities: [String]?
    var operatedTargets: [String]?
    var category: String?
    var provider: String?
    var protocolDialect: String?
    var defaultModel: String?
    var endpointURL: String?
    var installed: Bool
    var billingTier: String?
    var setup: PeerSetupSpec?
    var contextSlots: [String]?
    var selected: Bool?
    var apiKeyEnv: String?
    var endpointEnv: String?
    var connectHint: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case harnessKind = "harness_kind"
        case modalities
        case operatedTargets = "operated_targets"
        case category
        case provider
        case protocolDialect = "protocol_dialect"
        case defaultModel = "default_model"
        case endpointURL = "endpoint_url"
        case installed
        case billingTier = "billing_tier"
        case setup
        case contextSlots = "context_slots"
        case selected
        case apiKeyEnv = "api_key_env"
        case endpointEnv = "endpoint_env"
        case connectHint = "connect_hint"
    }

    init(
        id: String,
        name: String,
        harnessKind: String,
        modalities: [String]? = nil,
        operatedTargets: [String]? = nil,
        category: String? = nil,
        provider: String? = nil,
        protocolDialect: String? = nil,
        defaultModel: String? = nil,
        endpointURL: String? = nil,
        installed: Bool = true,
        billingTier: String? = nil,
        setup: PeerSetupSpec? = nil,
        contextSlots: [String]? = nil,
        selected: Bool? = nil,
        apiKeyEnv: String? = nil,
        endpointEnv: String? = nil,
        connectHint: String? = nil
    ) {
        self.id = id
        self.name = name
        self.harnessKind = harnessKind
        self.modalities = modalities
        self.operatedTargets = operatedTargets
        self.category = category
        self.provider = provider
        self.protocolDialect = protocolDialect
        self.defaultModel = defaultModel
        self.endpointURL = endpointURL
        self.installed = installed
        self.billingTier = billingTier
        self.setup = setup
        self.contextSlots = contextSlots
        self.selected = selected
        self.apiKeyEnv = apiKeyEnv
        self.endpointEnv = endpointEnv
        self.connectHint = connectHint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        self.id = decodedID
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? decodedID
        self.harnessKind = try c.decodeIfPresent(String.self, forKey: .harnessKind) ?? ""
        self.modalities = try c.decodeIfPresent([String].self, forKey: .modalities)
        self.operatedTargets = try c.decodeIfPresent([String].self, forKey: .operatedTargets)
        self.category = try c.decodeIfPresent(String.self, forKey: .category)
        self.provider = try c.decodeIfPresent(String.self, forKey: .provider)
        self.protocolDialect = try c.decodeIfPresent(String.self, forKey: .protocolDialect)
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        self.endpointURL = try c.decodeIfPresent(String.self, forKey: .endpointURL)
        self.installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? true
        self.billingTier = try c.decodeIfPresent(String.self, forKey: .billingTier)
        self.setup = try c.decodeIfPresent(PeerSetupSpec.self, forKey: .setup)
        self.contextSlots = try c.decodeIfPresent([String].self, forKey: .contextSlots)
        self.selected = try c.decodeIfPresent(Bool.self, forKey: .selected)
        self.apiKeyEnv = try c.decodeIfPresent(String.self, forKey: .apiKeyEnv)
        self.endpointEnv = try c.decodeIfPresent(String.self, forKey: .endpointEnv)
        self.connectHint = try c.decodeIfPresent(String.self, forKey: .connectHint)
    }

    /// Resolves setup methods directly from open DATA `setup.methods`, falling back
    /// gracefully from top-level fields (`apiKeyEnv`, `endpointURL`, `installCommand`, `harnessKind`).
    var resolvedSetupMethods: [PeerSetupMethod] {
        if let explicit = setup?.methods, !explicit.isEmpty {
            return explicit
        }
        var inferred: [PeerSetupMethod] = []
        if let envVar = (setup?.envVar ?? apiKeyEnv)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envVar.isEmpty {
            inferred.append(PeerSetupMethod(
                kind: "api_key",
                label: "\(name) API key",
                envVar: envVar,
                keychainAccount: envVar,
                provider: provider
            ))
        }
        if let cmd = setup?.installCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cmd.isEmpty {
            inferred.append(PeerSetupMethod(
                kind: "local_cli",
                label: "Install CLI",
                installCommand: cmd,
                docsURL: setup?.docsURL
            ))
        }
        let kindLower = harnessKind.lowercased()
        if (kindLower == "turn" || category == "cli" || category == "ide"),
           HarnessMCPInstaller.loadCatalog().contains(where: { $0.id == id || ($0.aliases?.contains(id) ?? false) }) {
            inferred.append(PeerSetupMethod(
                kind: "mcp_attach",
                label: "Connect MCP",
                mcpHarnessID: id,
                mcpConnected: HarnessMCPInstaller.isConnected(harnessID: id)
            ))
        }
        let ep = endpointURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let epEnv = (setup?.endpointEnv ?? endpointEnv)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (ep != nil && !ep!.isEmpty) || (epEnv != nil && !epEnv!.isEmpty) {
            inferred.append(PeerSetupMethod(
                kind: "local_endpoint",
                label: "Endpoint",
                endpoint: ep,
                endpointEnv: epEnv
            ))
        }
        if inferred.isEmpty {
            let hint = setup?.connectHint ?? connectHint
            if let hint, !hint.isEmpty {
                inferred.append(PeerSetupMethod(kind: "custom_hint", label: "Setup", connectHint: hint))
            } else if billingTier == "paid" {
                let derivedEnv = ((provider ?? id).uppercased().replacingOccurrences(of: "-", with: "_")) + "_API_KEY"
                inferred.append(PeerSetupMethod(
                    kind: "api_key",
                    label: "\(name) API key",
                    envVar: derivedEnv,
                    keychainAccount: derivedEnv,
                    provider: provider
                ))
            } else {
                inferred.append(PeerSetupMethod(
                    kind: "local_endpoint",
                    label: "Endpoint",
                    endpoint: ep ?? "http://127.0.0.1:8765"
                ))
            }
        }
        return inferred
    }
}

struct PeerSpawnRequest: Codable, Equatable, Sendable {
    var roomID: String?
    var name: String?
    var harnessKind: String
    var modalities: [String]?
    var operatedTargets: [String]?
    var adapterID: String?
    var model: String?
    var endpointURL: String?
    var protocolDialect: String?
    var apiKeyEnv: String?
    var ephemeralRole: String?

    enum CodingKeys: String, CodingKey {
        case roomID = "room_id"
        case name
        case harnessKind = "harness_kind"
        case modalities
        case operatedTargets = "operated_targets"
        case adapterID = "adapter_id"
        case model
        case endpointURL = "endpoint_url"
        case protocolDialect = "protocol_dialect"
        case apiKeyEnv = "api_key_env"
        case ephemeralRole = "ephemeral_role"
    }

    init(
        roomID: String? = nil,
        name: String? = nil,
        harnessKind: String,
        modalities: [String]? = nil,
        operatedTargets: [String]? = nil,
        adapterID: String? = nil,
        model: String? = nil,
        endpointURL: String? = nil,
        protocolDialect: String? = nil,
        apiKeyEnv: String? = nil,
        ephemeralRole: String? = nil
    ) {
        self.roomID = roomID
        self.name = name
        self.harnessKind = harnessKind
        self.modalities = modalities
        self.operatedTargets = operatedTargets
        self.adapterID = adapterID
        self.model = model
        self.endpointURL = endpointURL
        self.protocolDialect = protocolDialect
        self.apiKeyEnv = apiKeyEnv
        self.ephemeralRole = ephemeralRole
    }
}

struct SpawnedPeerSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var harnessKind: String?
    var modalities: [String]?
    var operatedTargets: [String]?
    var adapterID: String?
    var provider: String?
    var model: String?
    var roomID: String?
    var ephemeralRole: String?
    var status: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case harnessKind = "harness_kind"
        case modalities
        case operatedTargets = "operated_targets"
        case adapterID = "adapter_id"
        case provider
        case model
        case roomID = "room_id"
        case ephemeralRole = "ephemeral_role"
        case status
    }
}

struct PeerSpawnResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var peer: SpawnedPeerSummary?
    var error: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.peer = try c.decodeIfPresent(SpawnedPeerSummary.self, forKey: .peer)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

struct PeerRoleResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var id: String?
    var ephemeralRole: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case id
        case ephemeralRole = "ephemeral_role"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.id = try c.decodeIfPresent(String.self, forKey: .id)
        self.ephemeralRole = try c.decodeIfPresent(String.self, forKey: .ephemeralRole)
    }
}

struct PeerRemoveResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var id: String?
    var removed: Bool?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.id = try c.decodeIfPresent(String.self, forKey: .id)
        self.removed = try c.decodeIfPresent(Bool.self, forKey: .removed)
    }
}

struct RoomSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var peerCount: Int
    var shared: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case peerCount = "peer_count"
        case shared
    }

    init(id: String, name: String, peerCount: Int = 0, shared: Bool = false) {
        self.id = id
        self.name = name
        self.peerCount = peerCount
        self.shared = shared
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        self.id = decodedID
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? decodedID
        self.peerCount = try c.decodeIfPresent(Int.self, forKey: .peerCount) ?? 0
        self.shared = try c.decodeIfPresent(Bool.self, forKey: .shared) ?? false
    }
}

struct RoomsPayload: Codable, Equatable, Sendable {
    var ok: Bool
    var activeRoomID: String
    var rooms: [RoomSummary]

    enum CodingKeys: String, CodingKey {
        case ok
        case activeRoomID = "active_room_id"
        case rooms
    }

    init(ok: Bool = true, activeRoomID: String = "main", rooms: [RoomSummary] = []) {
        self.ok = ok
        self.activeRoomID = activeRoomID
        self.rooms = rooms
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.activeRoomID = try c.decodeIfPresent(String.self, forKey: .activeRoomID) ?? "main"
        self.rooms = try c.decodeIfPresent([RoomSummary].self, forKey: .rooms) ?? []
    }
}

struct CreateRoomResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var activeRoomID: String?
    var room: RoomSummary?

    enum CodingKeys: String, CodingKey {
        case ok
        case activeRoomID = "active_room_id"
        case room
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.activeRoomID = try c.decodeIfPresent(String.self, forKey: .activeRoomID)
        self.room = try c.decodeIfPresent(RoomSummary.self, forKey: .room)
    }
}

// MARK: - AppState Open-DATA Peer Catalog & Multi-Room Methods

extension AppState {
    private var peerAPIBaseURL: URL {
        coordinatorDecisionsBaseURL
    }

    private func performPeerHTTPRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if let transport = peerTransport {
            return try await transport(request)
        }
        if let transport = decisionsTransport {
            return try await transport(request)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = request.timeoutInterval
        cfg.timeoutIntervalForResource = max(request.timeoutInterval, 3.0)
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    private func makePeerURL(path: String) -> URL {
        Self.decisionsEndpointURL(base: peerAPIBaseURL, path: path)
    }

    /// Returns actors scoped to `roomID` (`nil`/empty `roomID` on an actor defaults to `"main"`).
    func actors(inRoom roomID: String) -> [ActorSeen] {
        let normalizedTarget = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = normalizedTarget.isEmpty ? "main" : normalizedTarget
        return actors.filter { actor in
            let raw = actor.roomID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let effective = raw.isEmpty ? "main" : raw
            return effective == target
        }
    }

    /// Actors visible in the currently selected room (`activeRoomID`).
    /// Preserves 100% backward compatibility when only `"main"` exists.
    var visibleRoomActors: [ActorSeen] {
        if rooms.count <= 1 && activeRoomID == "main" {
            return actors
        }
        return actors(inRoom: activeRoomID)
    }

    /// Display label for the active room header.
    var activeRoomDisplayName: String {
        if let match = rooms.first(where: { $0.id == activeRoomID }) {
            let trimmed = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return activeRoomID
    }

    /// Loads open-DATA peer catalog groups from `GET /api/peer-catalog`.
    @MainActor
    func refreshPeerCatalog() async {
        var req = URLRequest(url: makePeerURL(path: "api/peer-catalog"))
        req.httpMethod = "GET"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            let decoded = try JSONDecoder().decode(PeerCatalogPayload.self, from: data)
            if decoded.ok && peerCatalog != decoded {
                peerCatalog = decoded
            }
        } catch {
            // Daemon may be offline or older; keep existing catalog quietly.
        }
    }

    /// Spawns a peer from open catalog DATA or a custom endpoint via `POST /api/peers/spawn`.
    @MainActor
    @discardableResult
    func spawnPeer(_ request: PeerSpawnRequest) async -> SpawnedPeerSummary? {
        var req = URLRequest(url: makePeerURL(path: "api/peers/spawn"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var bodyReq = request
        if bodyReq.roomID == nil || bodyReq.roomID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            bodyReq.roomID = activeRoomID
        }
        guard let encoded = try? JSONEncoder().encode(bodyReq) else { return nil }
        req.httpBody = encoded

        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(PeerSpawnResponse.self, from: data)
            guard (200..<300).contains(status), decoded?.ok == true, let spawned = decoded?.peer else {
                peerDispatchError = decoded?.error ?? "Could not add peer."
                return nil
            }
            peerDispatchError = nil
            let seen = ActorSeen(
                id: spawned.id,
                name: spawned.name,
                voice: nil,
                working_on: spawned.status,
                speaking: false,
                provider: spawned.provider,
                on_call: true,
                is_idle_zombie: false,
                harnessKind: spawned.harnessKind ?? bodyReq.harnessKind,
                modalities: spawned.modalities ?? bodyReq.modalities,
                operatedTargets: spawned.operatedTargets ?? bodyReq.operatedTargets,
                roomID: spawned.roomID ?? bodyReq.roomID,
                ephemeralRole: spawned.ephemeralRole ?? bodyReq.ephemeralRole,
                model: spawned.model ?? bodyReq.model,
                adapterID: spawned.adapterID ?? bodyReq.adapterID
            )
            if let idx = actors.firstIndex(where: { $0.id == seen.id }) {
                actors[idx] = seen
            } else {
                actors.append(seen)
            }
            if peerTransport == nil && decisionsTransport == nil {
                Task { @MainActor [weak self] in
                    await self?.refreshActors()
                    await self?.refreshRooms()
                }
            }
            return spawned
        } catch {
            peerDispatchError = "Could not reach daemon to add peer."
            return nil
        }
    }

    /// Sets or clears an optional ephemeral role tag via `POST /api/peers/<id>/role`.
    @MainActor
    @discardableResult
    func setPeerRole(peerID: String, role: String?) async -> Bool {
        let trimmedID = peerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return false }
        let normalizedRole: String? = {
            guard let r = role?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else { return nil }
            return r
        }()
        var req = URLRequest(url: makePeerURL(path: "api/peers/\(trimmedID)/role"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload: [String: Any] = ["role": normalizedRole ?? NSNull()]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return false }
        req.httpBody = body

        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return false }
            let decoded = try? JSONDecoder().decode(PeerRoleResponse.self, from: data)
            guard decoded?.ok ?? true else { return false }
            let appliedRole = (decoded != nil) ? decoded?.ephemeralRole : normalizedRole
            if let idx = actors.firstIndex(where: { $0.id == trimmedID }) {
                actors[idx].ephemeralRole = appliedRole
            }
            return true
        } catch {
            return false
        }
    }

    /// Stops and removes a peer from its room via `DELETE /api/peers/<id>`.
    @MainActor
    @discardableResult
    func stopPeer(peerID: String) async -> Bool {
        let trimmedID = peerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return false }
        var req = URLRequest(url: makePeerURL(path: "api/peers/\(trimmedID)"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return false }
            let decoded = try? JSONDecoder().decode(PeerRemoveResponse.self, from: data)
            guard decoded?.ok ?? true else { return false }
            actors.removeAll { $0.id == trimmedID }
            if peerTransport == nil && decisionsTransport == nil {
                Task { @MainActor [weak self] in
                    await self?.refreshRooms()
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Loads room summaries and the daemon's active room via `GET /api/rooms`.
    @MainActor
    func refreshRooms() async {
        var req = URLRequest(url: makePeerURL(path: "api/rooms"))
        req.httpMethod = "GET"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            let decoded = try JSONDecoder().decode(RoomsPayload.self, from: data)
            guard decoded.ok else { return }
            if rooms != decoded.rooms {
                rooms = decoded.rooms
            }
            if !decoded.activeRoomID.isEmpty && activeRoomID != decoded.activeRoomID {
                activeRoomID = decoded.activeRoomID
            }
        } catch {
            // Daemon may be older or offline; retain current room list quietly.
        }
    }

    /// Creates and activates a new room via `POST /api/rooms`.
    @MainActor
    @discardableResult
    func createRoom(name: String, id: String? = nil) async -> RoomSummary? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        var req = URLRequest(url: makePeerURL(path: "api/rooms"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var bodyObj: [String: Any] = [
            "name": trimmedName,
            "activate": true,
        ]
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            bodyObj["id"] = id
        }
        guard let body = try? JSONSerialization.data(withJSONObject: bodyObj, options: []) else { return nil }
        req.httpBody = body

        do {
            let (data, resp) = try await performPeerHTTPRequest(req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return nil }
            let decoded = try JSONDecoder().decode(CreateRoomResponse.self, from: data)
            guard decoded.ok, let room = decoded.room else { return nil }
            if let idx = rooms.firstIndex(where: { $0.id == room.id }) {
                rooms[idx] = room
            } else {
                rooms.append(room)
            }
            let nextActive = (decoded.activeRoomID?.isEmpty == false) ? decoded.activeRoomID! : room.id
            activeRoomID = nextActive
            return room
        } catch {
            return nil
        }
    }

    /// Switches the active room view locally and keeps room selection consistent.
    @MainActor
    func selectRoom(id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if activeRoomID != trimmed {
            activeRoomID = trimmed
        }
    }

    /// Opens a lightweight native prompt to set or clear a peer's optional ephemeral role tag.
    @MainActor
    func promptSetPeerRole(for actor: ActorSeen) {
        let short = ActiveActors.shortName(for: actor.name)
        let display = short.isEmpty ? actor.name : short
        let alert = NSAlert()
        alert.messageText = "Set role for \(display)"
        alert.informativeText = "Optional temporary tag for this room. Leave blank to clear."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "e.g. referee, reviewer, scribe"
        field.stringValue = actor.ephemeralRole ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerID = actor.id
        Task { @MainActor [weak self] in
            await self?.setPeerRole(peerID: peerID, role: value.isEmpty ? nil : value)
        }
    }

    /// Opens a lightweight native prompt to create and switch into a new room.
    @MainActor
    func promptCreateRoom() {
        let alert = NSAlert()
        alert.messageText = "New room"
        alert.informativeText = "Create a separate room for a group of peers."
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "Room name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        Task { @MainActor [weak self] in
            await self?.createRoom(name: name)
        }
    }

    /// Renames an existing room in place via `POST /api/rooms`.
    @MainActor
    func promptRenameRoom(room: RoomSummary) {
        let alert = NSAlert()
        alert.messageText = "Rename room"
        alert.informativeText = "Give this room a clear name."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = room.name
        field.placeholderString = "Room name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let nextName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nextName.isEmpty, nextName != room.name else { return }
        let roomID = room.id
        Task { @MainActor [weak self] in
            await self?.createRoom(name: nextName, id: roomID)
        }
    }

    // MARK: - Open-DATA Harness Selection, Custom Adapters & Catalog Pack Import

    private static let forbiddenSecretKeyFragments: [String] = [
        "api_key_value", "secret_key", "private_key", "access_token", "auth_token", "password", "bearer_token",
    ]

    static func containsForbiddenSecretKey(_ object: Any) -> String? {
        if let dict = object as? [String: Any] {
            for (k, v) in dict {
                let lower = k.lowercased()
                if lower == "api_key" || lower == "apikey" || lower == "secret"
                    || forbiddenSecretKeyFragments.contains(where: { lower.contains($0) }) {
                    return k
                }
                if let nested = containsForbiddenSecretKey(v) {
                    return nested
                }
            }
        } else if let arr = object as? [Any] {
            for item in arr {
                if let nested = containsForbiddenSecretKey(item) {
                    return nested
                }
            }
        }
        return nil
    }

    static func selectedHarnessesFileURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".xdive/selected-harnesses.json")
    }

    static func customAdaptersFileURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".xdive/custom-peer-adapters.json")
    }

    static func catalogPacksDirectoryURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".xdive/catalog-packs", isDirectory: true)
    }

    /// Reads selected harnesses via `GET /api/selected-harnesses` with local `~/.xdive/selected-harnesses.json` fallback.
    @MainActor
    func fetchSelectedHarnesses() async -> SelectedHarnessesPayload {
        var req = URLRequest(url: makePeerURL(path: "api/selected-harnesses"))
        req.httpMethod = "GET"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let (data, resp) = try? await performPeerHTTPRequest(req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode),
           let decoded = try? JSONDecoder().decode(SelectedHarnessesPayload.self, from: data) {
            return decoded
        }
        let localURL = Self.selectedHarnessesFileURL()
        if let data = try? Data(contentsOf: localURL),
           let decoded = try? JSONDecoder().decode(SelectedHarnessesPayload.self, from: data) {
            return decoded
        }
        return SelectedHarnessesPayload(completedOnboardingMultiselect: false)
    }

    /// Persists selected harnesses via `PUT /api/selected-harnesses` and local `~/.xdive/selected-harnesses.json`.
    @MainActor
    @discardableResult
    func saveSelectedHarnesses(_ payload: SelectedHarnessesPayload) async -> Bool {
        var req = URLRequest(url: makePeerURL(path: "api/selected-harnesses"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let encoded = try? encoder.encode(payload) else { return false }
        req.httpBody = encoded

        var remoteOK = false
        if let (_, resp) = try? await performPeerHTTPRequest(req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            remoteOK = true
        }

        var localOK = false
        if peerTransport == nil && decisionsTransport == nil {
            let localURL = Self.selectedHarnessesFileURL()
            do {
                try FileManager.default.createDirectory(
                    at: localURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try encoded.write(to: localURL, options: .atomic)
                localOK = true
            } catch {
                localOK = false
            }
        }
        if remoteOK || localOK {
            await refreshPeerCatalog()
        }
        return remoteOK || localOK
    }

    /// Registers an open-DATA custom harness/engine adapter via `POST /api/custom-adapters`
    /// (never writes raw API key secrets — only optional `api_key_env` names).
    @MainActor
    @discardableResult
    func registerCustomAdapter(_ adapter: CustomAdapterRegistrationRequest) async -> (ok: Bool, message: String) {
        let trimmedName = adapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKind = adapter.harnessKind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return (false, "Enter a name for the harness or engine.")
        }
        guard !trimmedKind.isEmpty else {
            return (false, "Enter a kind (for example stream, turn, or any custom kind).")
        }

        var normalized = adapter
        normalized.name = trimmedName
        normalized.harnessKind = trimmedKind
        if normalized.id == nil || normalized.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            let slug = trimmedName
                .lowercased()
                .map { ($0.isLetter || $0.isNumber) ? $0 : "-" }
                .reduce(into: "") { acc, ch in
                    if ch == "-" && acc.last == "-" { return }
                    acc.append(ch)
                }
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            normalized.id = "custom-\(slug.isEmpty ? UUID().uuidString.prefix(8) : Substring(slug))"
        }

        var req = URLRequest(url: makePeerURL(path: "api/custom-adapters"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let encoded = try? JSONEncoder().encode(normalized) else {
            return (false, "Could not encode adapter definition.")
        }
        req.httpBody = encoded

        if let (data, resp) = try? await performPeerHTTPRequest(req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let okFlag = obj["ok"] as? Bool, !okFlag {
                let err = (obj["error"] as? String) ?? "Daemon refused adapter."
                return (false, err)
            }
            await refreshPeerCatalog()
            return (true, "Added \(trimmedName).")
        }

        // Offline / local fallback: persist metadata-only JSON to ~/.xdive/custom-peer-adapters.json.
        guard peerTransport == nil && decisionsTransport == nil else {
            return (false, "Could not register custom adapter.")
        }
        let localURL = Self.customAdaptersFileURL()
        do {
            try FileManager.default.createDirectory(
                at: localURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var existing: [CustomAdapterRegistrationRequest] = []
            if let data = try? Data(contentsOf: localURL) {
                if let list = try? JSONDecoder().decode([CustomAdapterRegistrationRequest].self, from: data) {
                    existing = list
                }
            }
            existing.removeAll { $0.id == normalized.id }
            existing.append(normalized)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let out = try encoder.encode(existing)
            try out.write(to: localURL, options: .atomic)
            await refreshPeerCatalog()
            return (true, "Saved \(trimmedName) locally.")
        } catch {
            return (false, "Could not save custom adapter: \(error.localizedDescription)")
        }
    }

    /// Imports an open-DATA catalog pack from raw JSON text or HTTPS URL via `POST /api/peer-catalog/import`.
    @MainActor
    @discardableResult
    func importCatalogPack(jsonText: String?, url: String?) async -> (ok: Bool, message: String) {
        let trimmedJSON = jsonText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedURL = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedJSON.isEmpty || !trimmedURL.isEmpty else {
            return (false, "Paste catalog pack JSON or enter a pack URL.")
        }

        var rawJSONObject: Any? = nil
        if !trimmedJSON.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmedJSON.utf8)) else {
                return (false, "Invalid JSON. Check syntax and try again.")
            }
            if let secretKey = Self.containsForbiddenSecretKey(parsed) {
                return (false, "Catalog packs must not contain raw secret field '\(secretKey)'. Use env var names only.")
            }
            rawJSONObject = parsed
        } else if !trimmedURL.isEmpty {
            guard let parsedURL = URL(string: trimmedURL),
                  let scheme = parsedURL.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" || scheme == "file" else {
                return (false, "Enter a valid https://, http://, or file:// catalog pack URL.")
            }
        }

        var req = URLRequest(url: makePeerURL(path: "api/peer-catalog/import"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        var bodyObj: [String: Any] = [:]
        if let rawJSONObject {
            bodyObj["pack"] = rawJSONObject
            bodyObj["json"] = trimmedJSON
        }
        if !trimmedURL.isEmpty {
            bodyObj["url"] = trimmedURL
        }
        guard let body = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            return (false, "Could not encode import request.")
        }
        req.httpBody = body

        if let (data, resp) = try? await performPeerHTTPRequest(req),
           let http = resp as? HTTPURLResponse,
           (200..<300).contains(http.statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let okFlag = obj["ok"] as? Bool, !okFlag {
                return (false, (obj["error"] as? String) ?? "Import rejected.")
            }
            await refreshPeerCatalog()
            return (true, "Catalog pack imported.")
        }

        // Offline local fallback for raw JSON packs (stores in ~/.xdive/catalog-packs/).
        guard peerTransport == nil && decisionsTransport == nil, !trimmedJSON.isEmpty else {
            return (false, "Could not reach daemon to import catalog pack.")
        }
        let dir = Self.catalogPacksDirectoryURL()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let packID: String = {
                if let dict = rawJSONObject as? [String: Any],
                   let id = dict["id"] as? String,
                   !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return id.replacingOccurrences(of: "/", with: "-")
                }
                return "pack-\(Int(Date().timeIntervalSince1970))"
            }()
            let dest = dir.appendingPathComponent("\(packID).json")
            try Data(trimmedJSON.utf8).write(to: dest, options: .atomic)
            await refreshPeerCatalog()
            return (true, "Saved catalog pack to ~/.xdive/catalog-packs/\(packID).json.")
        } catch {
            return (false, "Could not write catalog pack: \(error.localizedDescription)")
        }
    }

    /// Builds a clean offline fallback catalog from local disk detection when daemon is not running.
    static func fallbackPeerCatalogFromLocalFiles() -> PeerCatalogPayload {
        let probed = HarnessCatalog.probe()
        let turnItems: [PeerCatalogItem] = probed.map { status in
            let mcpConnected = status.socketConfigured || HarnessMCPInstaller.isConnected(harnessID: status.id)
            var methods: [PeerSetupMethod] = []
            if let binary = status.definition.binaries.first {
                methods.append(PeerSetupMethod(
                    kind: "local_cli",
                    label: "\(status.definition.name) CLI",
                    binary: binary
                ))
            }
            if status.definition.protocols.contains("mcp") {
                methods.append(PeerSetupMethod(
                    kind: "mcp_attach",
                    label: "Connect MCP",
                    mcpHarnessID: status.id,
                    mcpConnected: mcpConnected
                ))
            }
            return PeerCatalogItem(
                id: status.id,
                name: status.definition.name,
                harnessKind: "turn",
                modalities: ["text", "code"],
                category: status.definition.category,
                provider: status.definition.provider,
                installed: status.installed || mcpConnected,
                billingTier: "local",
                setup: PeerSetupSpec(
                    readyState: (status.installed || mcpConnected) ? "ready" : "needs_install",
                    methods: methods,
                    connectHint: status.definition.connectHint
                ),
                connectHint: status.definition.connectHint
            )
        }
        var groups: [PeerCatalogGroup] = []
        if !turnItems.isEmpty {
            groups.append(PeerCatalogGroup(kind: "turn", label: "Turn-based", items: turnItems))
        }
        return PeerCatalogPayload(ok: true, allowCustom: true, groups: groups)
    }
}

// MARK: - Canonical Shared Inline Harness Setup Drawer (Popover + Settings Harnesses Parity)

struct InlineHarnessSetupDrawer: View {
    let item: PeerCatalogItem
    var state: AppState? = nil
    var onRefreshCatalog: (() async -> Void)? = nil
    var onKeySaved: ((String) -> Void)? = nil
    var onEndpointSaved: ((String, String) -> Void)? = nil
    var onBecameReady: (() -> Void)? = nil

    @State private var apiKeyDraft: String = ""
    @State private var apiKeyBusy: Bool = false
    @State private var apiKeyStatus: String? = nil
    @State private var apiKeyStatusIsError: Bool = false
    @State private var apiKeyRefusedOfferSaveAnyway: Bool = false

    @State private var copiedInstallCommand: Bool = false
    @State private var cliBusy: Bool = false
    @State private var cliStatus: String? = nil

    @State private var mcpBusy: Bool = false
    @State private var mcpConnectedLocal: Bool = false
    @State private var mcpStatus: String? = nil

    @State private var endpointDraft: String = ""
    @State private var endpointBusy: Bool = false
    @State private var endpointStatus: String? = nil
    @State private var endpointStatusIsError: Bool = false
    @State private var copiedRepoID: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private var methods: [PeerSetupMethod] {
        item.resolvedSetupMethods
    }

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 7) {
            ForEach(methods) { method in
                methodView(for: method)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                .fill(isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.04))
        )
        .onAppear {
            hydrateInitialState()
        }
        .onChange(of: item.id) { _, _ in
            hydrateInitialState()
        }
    }

    private func hydrateInitialState() {
        let savedOverride = HarnessOverridesStore.override(for: item.id)
        let firstEndpoint = methods.first(where: { $0.kind == "local_endpoint" || $0.kind == "local_runtime" })?.endpoint
        endpointDraft = savedOverride.endpointURL ?? firstEndpoint ?? item.endpointURL ?? ""
        if let mcpMethod = methods.first(where: { $0.kind == "mcp_attach" }) {
            let harnessID = mcpMethod.mcpHarnessID ?? item.id
            mcpConnectedLocal = (mcpMethod.mcpConnected == true) || HarnessMCPInstaller.isConnected(harnessID: harnessID)
        }
    }

    @ViewBuilder
    private func methodView(for method: PeerSetupMethod) -> some View {
        switch method.kind.lowercased() {
        case "api_key":
            apiKeySection(method)
        case "local_cli":
            localCLISection(method)
        case "mcp_attach":
            mcpAttachSection(method)
        case "local_endpoint", "local_runtime":
            localEndpointSection(method)
        case "download_weights":
            downloadWeightsSection(method)
        default:
            if let hint = method.connectHint ?? item.setup?.connectHint ?? item.connectHint, !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func apiKeySection(_ method: PeerSetupMethod) -> some View {
        let envVar = (method.keychainAccount ?? method.envVar ?? item.setup?.envVar ?? item.apiKeyEnv ?? "API_KEY")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSavedKey = state?.keyIsSaved(envVar) ?? KeychainStore.has(account: envVar)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(method.label ?? envVar)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if hasSavedKey {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.landed)
                }
                if let urlStr = method.keyURL ?? item.setup?.docsURL, let url = URL(string: urlStr) {
                    Button("Get key ↗") {
                        NSWorkspace.shared.open(url)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(P.canopy)
                }
            }

            HStack(spacing: 6) {
                ScreenLookTextField(
                    placeholder: "Paste \(envVar)",
                    text: $apiKeyDraft,
                    monospaced: true,
                    isSecure: true,
                    height: 26,
                    onSubmit: { saveAndVerifyAPIKey(method: method, account: envVar, skipVerify: false) }
                )
                .accessibilityLabel("\(item.name) \(envVar)")

                Button {
                    saveAndVerifyAPIKey(method: method, account: envVar, skipVerify: false)
                } label: {
                    Text(apiKeyBusy ? "Saving…" : "Save & Verify")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.buttonPrimaryText)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background {
                            TactileButtonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                }
                .buttonStyle(TactilePressStyle())
                .disabled(apiKeyBusy || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let apiKeyStatus {
                HStack(spacing: 6) {
                    Text(apiKeyStatus)
                        .font(.system(size: 10))
                        .foregroundStyle(apiKeyStatusIsError ? P.cutaway : P.landed)
                        .fixedSize(horizontal: false, vertical: true)
                    if apiKeyRefusedOfferSaveAnyway {
                        Button("Save anyway") {
                            saveAndVerifyAPIKey(method: method, account: envVar, skipVerify: true)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.canopy)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func localCLISection(_ method: PeerSetupMethod) -> some View {
        let command = (method.installCommand ?? item.setup?.installCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let binary = (method.binary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayCmd = command.isEmpty ? (binary.isEmpty ? "Install \(item.name)" : binary) : command

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(method.label ?? (binary.isEmpty ? "Local CLI" : "CLI: \(binary)"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let urlStr = method.docsURL ?? item.setup?.docsURL, let url = URL(string: urlStr) {
                    Button("Docs ↗") {
                        NSWorkspace.shared.open(url)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(P.canopy)
                }
            }

            Text(displayCmd)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(P.ink2)
                .lineLimit(2)
                .textSelection(.enabled)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.28) : Color.black.opacity(0.05))
                )

            HStack(spacing: 6) {
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(displayCmd, forType: .string)
                    copiedInstallCommand = true
                } label: {
                    Text(copiedInstallCommand ? "Copied" : "Copy command")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(copiedInstallCommand ? P.landed : P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())

                Button {
                    openTerminalApp()
                } label: {
                    Text("Open Terminal")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())

                Spacer(minLength: 2)

                Button {
                    recheckLocalCLI(binary: binary)
                } label: {
                    Text(cliBusy ? "Checking…" : "Recheck")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .disabled(cliBusy)
            }

            if let cliStatus {
                Text(cliStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(cliStatus.contains("Ready") ? P.landed : P.ink2)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func mcpAttachSection(_ method: PeerSetupMethod) -> some View {
        let harnessID = method.mcpHarnessID ?? item.id

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(method.label ?? "MCP integration")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    if let cfg = method.configPath, !cfg.isEmpty {
                        Text(cfg)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if mcpConnectedLocal {
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.landed)
                } else {
                    Button {
                        connectMCP(harnessID: harnessID)
                    } label: {
                        Text(mcpBusy ? "Connecting…" : "Connect MCP")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(P.buttonPrimaryText)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background {
                                TactileButtonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.chip)
                            }
                    }
                    .buttonStyle(TactilePressStyle())
                    .disabled(mcpBusy)
                }
                Button {
                    recheckMCP(harnessID: harnessID)
                } label: {
                    Text("Recheck")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(P.ink2)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .disabled(mcpBusy)
            }

            if let mcpStatus {
                Text(mcpStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(mcpConnectedLocal ? P.landed : P.ink2)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func localEndpointSection(_ method: PeerSetupMethod) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(method.label ?? "Endpoint URL")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let envName = method.endpointEnv, !envName.isEmpty {
                    Text(envName)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
            }

            ScreenLookTextField(
                placeholder: method.endpoint ?? "http://127.0.0.1:8765",
                text: $endpointDraft,
                monospaced: true,
                height: 26,
                onSubmit: { saveEndpoint() }
            )
            .accessibilityLabel("\(item.name) endpoint URL")

            HStack(spacing: 6) {
                Button {
                    testEndpoint()
                } label: {
                    Text(endpointBusy ? "Testing…" : "Test endpoint")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .disabled(endpointBusy || endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer(minLength: 2)

                Button {
                    saveEndpoint()
                } label: {
                    Text("Save")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.buttonPrimaryText)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            TactileButtonFace(primary: true, pressed: false, cornerRadius: Theme.Radius.chip)
                        }
                }
                .buttonStyle(TactilePressStyle())
                .disabled(endpointBusy || endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let endpointStatus {
                Text(endpointStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(endpointStatusIsError ? P.cutaway : P.landed)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func downloadWeightsSection(_ method: PeerSetupMethod) -> some View {
        let repo = method.hfRepoID ?? method.localCacheHint ?? ""
        if !repo.isEmpty {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(method.label ?? "Model weights")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                    Text(repo)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(repo, forType: .string)
                    copiedRepoID = true
                } label: {
                    Text(copiedRepoID ? "Copied" : "Copy ID")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(copiedRepoID ? P.landed : P.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
            }
        }
    }

    // MARK: - Actions

    private static func resolveKeyCheckProvider(from raw: String?) -> String? {
        guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !candidate.isEmpty else { return nil }
        for p in BrainLaunch.providers {
            if p.name.lowercased() == candidate || KeyCheck.vendor(provider: p.name)?.lowercased() == candidate {
                return p.name
            }
        }
        return nil
    }

    private func triggerCatalogRefresh() async {
        if let onRefreshCatalog {
            await onRefreshCatalog()
        } else if let state {
            await state.refreshPeerCatalog()
        }
    }

    private func saveAndVerifyAPIKey(method: PeerSetupMethod, account: String, skipVerify: Bool) {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !apiKeyBusy else { return }
        apiKeyBusy = true
        apiKeyStatus = nil
        apiKeyStatusIsError = false
        apiKeyRefusedOfferSaveAnyway = false

        let checkProvider = skipVerify
            ? nil
            : Self.resolveKeyCheckProvider(from: method.verifyProvider ?? method.provider ?? item.provider)

        Task { @MainActor in
            if let checkProvider {
                let base = KeyCheck.vendor(provider: checkProvider).flatMap { state?.brainBaseURL(vendor: $0) }
                let env = ProcessInfo.processInfo.environment
                let cleartext = (env["XDIVE_ALLOW_CLEARTEXT_BASE_URL"] ?? XdiveDataMove.legacyEnv("ALLOW_CLEARTEXT_BASE_URL", in: env)) == "1"
                let verdict = await KeyCheck.check(
                    provider: checkProvider,
                    key: trimmed,
                    baseURL: base,
                    allowCleartext: cleartext,
                    send: { request in
                        let session = URLSession(configuration: .ephemeral)
                        defer { session.finishTasksAndInvalidate() }
                        guard let (_, resp) = try? await session.data(for: request) else { return nil }
                        return (resp as? HTTPURLResponse)?.statusCode
                    }
                )
                if !verdict.saves {
                    apiKeyBusy = false
                    apiKeyStatus = verdict.message
                    apiKeyStatusIsError = true
                    apiKeyRefusedOfferSaveAnyway = (verdict == .unreachable || verdict == .refused)
                    return
                }
            }

            let saved = KeychainStore.save(trimmed, account: account)
            guard saved else {
                apiKeyBusy = false
                apiKeyStatus = "Could not save key to Keychain."
                apiKeyStatusIsError = true
                return
            }

            AppState.keyPresence.clear()
            apiKeyDraft = ""
            onKeySaved?(account)
            state?.keySaved(account: account)
            await triggerCatalogRefresh()
            apiKeyBusy = false
            apiKeyStatus = "Ready — saved in Keychain."
            apiKeyStatusIsError = false
            onBecameReady?()
        }
    }

    private func openTerminalApp() {
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        if FileManager.default.fileExists(atPath: terminalURL.path) {
            NSWorkspace.shared.openApplication(
                at: terminalURL,
                configuration: NSWorkspace.OpenConfiguration(),
                completionHandler: nil
            )
        }
    }

    private func recheckLocalCLI(binary: String) {
        guard !cliBusy else { return }
        cliBusy = true
        cliStatus = nil
        Task { @MainActor in
            let found = await Task.detached(priority: .userInitiated) {
                Self.isBinaryOnPATH(binary)
            }.value
            await triggerCatalogRefresh()
            cliBusy = false
            if found {
                cliStatus = "Ready — \(binary) detected."
                onBecameReady?()
            } else {
                cliStatus = binary.isEmpty ? "Rechecked catalog." : "\(binary) not found on PATH yet."
            }
        }
    }

    private static func isBinaryOnPATH(_ binary: String) -> Bool {
        let trimmed = binary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let fm = FileManager.default
        if trimmed.hasPrefix("/") {
            return fm.isExecutableFile(atPath: trimmed)
        }
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let searchDirs = envPath.split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin"]
        for dir in searchDirs where !dir.isEmpty {
            let candidate = (dir as NSString).appendingPathComponent(trimmed)
            if fm.isExecutableFile(atPath: candidate) {
                return true
            }
        }
        return false
    }

    private func connectMCP(harnessID: String) {
        guard !mcpBusy else { return }
        mcpBusy = true
        mcpStatus = nil
        Task { @MainActor in
            let outcome = await Task.detached(priority: .userInitiated) {
                HarnessMCPInstaller.connect(harnessID: harnessID)
            }.value
            await triggerCatalogRefresh()
            mcpBusy = false
            mcpConnectedLocal = outcome.connected || HarnessMCPInstaller.isConnected(harnessID: harnessID)
            if mcpConnectedLocal {
                mcpStatus = "MCP connected."
                onBecameReady?()
            } else {
                mcpStatus = outcome.note ?? "Could not attach MCP config."
            }
        }
    }

    private func recheckMCP(harnessID: String) {
        guard !mcpBusy else { return }
        mcpBusy = true
        Task { @MainActor in
            let connected = HarnessMCPInstaller.isConnected(harnessID: harnessID)
            await triggerCatalogRefresh()
            mcpBusy = false
            mcpConnectedLocal = connected
            mcpStatus = connected ? "MCP connected." : "MCP not connected yet."
            if connected {
                onBecameReady?()
            }
        }
    }

    private static func probeURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("ws://") {
            return URL(string: "http://" + trimmed.dropFirst(5))
        }
        if trimmed.lowercased().hasPrefix("wss://") {
            return URL(string: "https://" + trimmed.dropFirst(6))
        }
        return URL(string: trimmed)
    }

    private func testEndpoint() {
        let raw = endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !endpointBusy else { return }
        guard let url = Self.probeURL(from: raw) else {
            endpointStatus = "Enter a valid http://, https://, ws://, or wss:// URL."
            endpointStatusIsError = true
            return
        }
        endpointBusy = true
        endpointStatus = nil
        endpointStatusIsError = false
        Task { @MainActor in
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 2.5
            cfg.timeoutIntervalForResource = 3.0
            let session = URLSession(configuration: cfg)
            defer { session.finishTasksAndInvalidate() }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            do {
                let (_, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
                endpointBusy = false
                if (200..<500).contains(code) {
                    endpointStatus = "Reachable (HTTP \(code))."
                    endpointStatusIsError = false
                } else {
                    endpointStatus = "Endpoint returned HTTP \(code)."
                    endpointStatusIsError = true
                }
            } catch {
                endpointBusy = false
                endpointStatus = "Endpoint unreachable right now."
                endpointStatusIsError = true
            }
        }
    }

    private func saveEndpoint() {
        let raw = endpointDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !endpointBusy else { return }
        guard Self.probeURL(from: raw) != nil else {
            endpointStatus = "Enter a valid endpoint URL."
            endpointStatusIsError = true
            return
        }
        endpointBusy = true
        var entry = HarnessOverridesStore.override(for: item.id)
        entry.endpointURL = raw
        _ = HarnessOverridesStore.upsert(harnessID: item.id, entry: entry)
        onEndpointSaved?(item.id, raw)
        Task { @MainActor in
            await triggerCatalogRefresh()
            endpointBusy = false
            endpointStatus = "Saved endpoint."
            endpointStatusIsError = false
            onBecameReady?()
        }
    }
}

// MARK: - 100% Open-DATA Inline `+ Add Peer` Launcher (Zero Dumb Inputs, Zero Borders)

struct AddPeerLauncherView: View {
    static let catalogRowHeight: CGFloat = 34
    static let catalogRowSpacing: CGFloat = 2
    static let inlineSetupDrawerHeight: CGFloat = 132

    /// Concrete deterministic height so `AddPeerLauncherView` never dips to 0pt on mount.
    static func computedCatalogListHeight(itemCount: Int, hasExpandedSetupDrawer: Bool) -> CGFloat {
        guard itemCount > 0 else { return 44 }
        let rowsHeight = CGFloat(itemCount) * catalogRowHeight
            + CGFloat(max(0, itemCount - 1)) * catalogRowSpacing
        let drawerHeight: CGFloat = hasExpandedSetupDrawer ? (inlineSetupDrawerHeight + catalogRowSpacing) : 0
        return min(240, max(44, rowsHeight + drawerHeight))
    }

    let catalog: PeerCatalogPayload?
    let activeRoomName: String
    let mcpCommand: String
    var initialTabKind: String? = nil
    var initialSelectedItemID: String? = nil
    var onOpenCustomSettings: ((String?) -> Void)? = nil
    var onRefreshCatalog: (() async -> Void)? = nil
    var onKeySaved: ((String) -> Void)? = nil
    let onSpawn: (PeerSpawnRequest) async -> Bool
    let onClose: () -> Void

    @State private var selectedTabKind: String = ""
    @State private var selectedItemID: String? = nil
    @State private var expandedSetupItemID: String? = nil
    @State private var locallyReadyItemIDs: Set<String> = []
    @State private var overriddenEndpoints: [String: String] = [:]
    @State private var isSubmitting: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private var groups: [PeerCatalogGroup] {
        catalog?.groups ?? []
    }

    private var effectiveTabKind: String {
        if !selectedTabKind.isEmpty, groups.contains(where: { $0.kind == selectedTabKind }) {
            return selectedTabKind
        }
        if let initTab = initialTabKind, !initTab.isEmpty, groups.contains(where: { $0.kind == initTab }) {
            return initTab
        }
        return groups.first?.kind ?? ""
    }

    private var activeGroup: PeerCatalogGroup? {
        groups.first(where: { $0.kind == effectiveTabKind })
    }

    private var selectedItem: PeerCatalogItem? {
        guard let group = activeGroup else { return nil }
        let targetID = selectedItemID ?? initialSelectedItemID
        if let targetID, let match = group.items.first(where: { $0.id == targetID }) {
            return match
        }
        return group.items.first
    }

    private func isItemReady(_ item: PeerCatalogItem) -> Bool {
        item.installed || locallyReadyItemIDs.contains(item.id)
    }

    init(
        catalog: PeerCatalogPayload?,
        activeRoomName: String,
        mcpCommand: String,
        initialTabKind: String? = nil,
        initialSelectedItemID: String? = nil,
        onOpenCustomSettings: ((String?) -> Void)? = nil,
        onRefreshCatalog: (() async -> Void)? = nil,
        onKeySaved: ((String) -> Void)? = nil,
        onSpawn: @escaping (PeerSpawnRequest) async -> Bool,
        onClose: @escaping () -> Void
    ) {
        self.catalog = catalog
        self.activeRoomName = activeRoomName
        self.mcpCommand = mcpCommand
        self.initialTabKind = initialTabKind
        self.initialSelectedItemID = initialSelectedItemID
        self.onOpenCustomSettings = onOpenCustomSettings
        self.onRefreshCatalog = onRefreshCatalog
        self.onKeySaved = onKeySaved
        self.onSpawn = onSpawn
        self.onClose = onClose
        _selectedTabKind = State(initialValue: initialTabKind ?? "")
        _selectedItemID = State(initialValue: initialSelectedItemID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Add to \(activeRoomName)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let onOpenCustomSettings {
                    Button {
                        onOpenCustomSettings(effectiveTabKind.isEmpty ? nil : effectiveTabKind)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 9.5, weight: .medium))
                            Text("Custom")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(P.ink2)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())
                    .xdiveTooltip("Configure harnesses and custom adapters in Settings")
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .frame(width: 22, height: 22)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .accessibilityLabel("Close add peer launcher")
            }

            // Dynamic open-DATA borderless tactile tab pills
            if shotStatic {
                tabPillsRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    tabPillsRow
                }
            }

            if let group = activeGroup {
                catalogGroupSection(group)
            } else {
                Text("Loading peers…")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, 4)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: true, cornerRadius: PopoverRoomMetrics.cardRadius)
    }

    private static func cleanDisplayName(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: " (") {
            let tail = String(text[range.lowerBound...])
            let hasNoise = tail.contains("Apache")
                || tail.contains("MIT")
                || tail.contains("CC-BY")
                || tail.contains("Cloud Paid")
                || tail.contains("Explicit Pick")
                || tail.contains("Own Fine-Tune")
                || tail.contains("arXiv")
                || tail.contains(":18")
                || tail.contains("—")
                || tail.contains("Full-Duplex")
                || tail.contains("MoE ")
                || tail.contains("Parakeet +")
            if hasNoise {
                text = String(text[..<range.lowerBound])
            }
        }
        return text
            .replacingOccurrences(of: " — ", with: " ")
            .replacingOccurrences(of: "—", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private func catalogItemRow(_ item: PeerCatalogItem, isSelected: Bool) -> some View {
        let displayName = Self.cleanDisplayName(item.name)
        let ready = isItemReady(item)
        let isExpanded = expandedSetupItemID == item.id

        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(Theme.Motion.snappy) {
                    selectedItemID = item.id
                    if !ready {
                        expandedSetupItemID = isExpanded ? nil : item.id
                    } else {
                        expandedSetupItemID = nil
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(ready ? P.landed : P.ink3.opacity(0.32))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)

                    Text(displayName.isEmpty ? item.name : displayName)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(ready ? P.ink : P.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 6)

                    if ready {
                        if locallyReadyItemIDs.contains(item.id) {
                            Text("Ready")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(P.landed)
                                .lineLimit(1)
                        }
                    } else {
                        HStack(spacing: 3) {
                            Text(item.billingTier == "paid" ? "Key" : "Setup")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(isExpanded ? P.canopy : P.ink3)
                                .lineLimit(1)
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(isExpanded ? P.canopy : P.ink3)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: Self.catalogRowHeight)
                .background(
                    RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                        .fill(isSelected ? P.glassHover : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(displayName.isEmpty ? item.name : displayName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if isExpanded {
                InlineHarnessSetupDrawer(
                    item: item,
                    onRefreshCatalog: onRefreshCatalog,
                    onKeySaved: onKeySaved,
                    onEndpointSaved: { id, url in
                        overriddenEndpoints[id] = url
                    },
                    onBecameReady: {
                        withAnimation(Theme.Motion.snappy) {
                            locallyReadyItemIDs.insert(item.id)
                            expandedSetupItemID = nil
                        }
                    }
                )
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func catalogGroupSection(_ group: PeerCatalogGroup) -> some View {
        let activeItem = selectedItem
        let hasOpenDrawer = expandedSetupItemID != nil
            && group.items.contains(where: { $0.id == expandedSetupItemID })
        let listHeight = Self.computedCatalogListHeight(
            itemCount: group.items.count,
            hasExpandedSetupDrawer: hasOpenDrawer
        )
        let listContent = VStack(spacing: Self.catalogRowSpacing) {
            ForEach(group.items) { item in
                catalogItemRow(item, isSelected: activeItem?.id == item.id)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            if shotStatic {
                listContent
                    .frame(height: listHeight, alignment: .top)
                    .clipped()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    listContent
                }
                .frame(height: listHeight)
            }

            if let item = activeItem {
                let ready = isItemReady(item)
                Button {
                    if !ready && expandedSetupItemID != item.id {
                        withAnimation(Theme.Motion.snappy) {
                            expandedSetupItemID = item.id
                        }
                    } else {
                        submitCatalogItem(item)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: ready ? "plus" : "wrench.and.screwdriver")
                            .font(.system(size: 10, weight: .semibold))
                        Text(isSubmitting ? "Adding…" : (ready ? "Add to room" : "Set up \(Self.cleanDisplayName(item.name))"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(P.buttonPrimaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background {
                        TactileButtonFace(primary: true, pressed: false, cornerRadius: PopoverRoomMetrics.decisionButtonRadius)
                    }
                }
                .buttonStyle(TactilePressStyle())
                .disabled(isSubmitting)
                .accessibilityLabel(ready ? "Add \(item.name) to room" : "Set up \(item.name)")
            }
        }
    }

    private var tabPillsRow: some View {
        HStack(spacing: 4) {
            ForEach(groups) { group in
                let isSelected = effectiveTabKind == group.kind
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        selectedTabKind = group.kind
                        selectedItemID = group.items.first?.id
                        expandedSetupItemID = nil
                    }
                } label: {
                    Text(group.label)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? P.ink : P.ink2)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                            } else {
                                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                    .fill(Color.clear)
                            }
                        }
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func submitCatalogItem(_ item: PeerCatalogItem) {
        guard !isSubmitting else { return }
        let req = PeerSpawnRequest(
            name: Self.cleanDisplayName(item.name),
            harnessKind: item.harnessKind,
            modalities: item.modalities,
            operatedTargets: item.operatedTargets,
            adapterID: item.id,
            model: item.defaultModel,
            endpointURL: overriddenEndpoints[item.id] ?? item.endpointURL,
            protocolDialect: item.protocolDialect
        )
        isSubmitting = true
        Task { @MainActor in
            let ok = await onSpawn(req)
            isSubmitting = false
            if ok {
                onClose()
            }
        }
    }
}
