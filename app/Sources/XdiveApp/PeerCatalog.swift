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
        billingTier: String? = nil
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
            if !rooms.contains(where: { $0.id == room.id }) {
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
}

// MARK: - 100% Open-DATA Inline `+ Add Peer` Launcher

struct AddPeerLauncherView: View {
    let catalog: PeerCatalogPayload?
    let activeRoomName: String
    let mcpCommand: String
    var initialTabKind: String? = nil
    var initialSelectedItemID: String? = nil
    let onSpawn: (PeerSpawnRequest) async -> Bool
    let onClose: () -> Void

    @State private var selectedTabKind: String = ""
    @State private var selectedItemID: String? = nil
    @State private var modelOverride: String = ""
    @State private var roleTag: String = ""
    @State private var customHarnessKind: String = ""
    @State private var customModalities: String = ""
    @State private var customOperatedTargets: String = ""
    @State private var customDialect: String = ""
    @State private var customEndpoint: String = ""
    @State private var customModel: String = ""
    @State private var customName: String = ""
    @State private var isSubmitting: Bool = false
    @State private var snippetCopied: Bool = false
    @State private var showUnavailableOptions: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private static let customTabKind = "__custom__"

    private var groups: [PeerCatalogGroup] {
        catalog?.groups ?? []
    }

    private var allowsCustom: Bool {
        catalog?.allowCustom ?? true
    }

    private var effectiveTabKind: String {
        if !selectedTabKind.isEmpty {
            if selectedTabKind == Self.customTabKind && allowsCustom { return selectedTabKind }
            if groups.contains(where: { $0.kind == selectedTabKind }) { return selectedTabKind }
        }
        if let initTab = initialTabKind, !initTab.isEmpty {
            if initTab == Self.customTabKind && allowsCustom { return initTab }
            if groups.contains(where: { $0.kind == initTab }) { return initTab }
        }
        if let first = groups.first { return first.kind }
        return allowsCustom ? Self.customTabKind : ""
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

    init(
        catalog: PeerCatalogPayload?,
        activeRoomName: String,
        mcpCommand: String,
        initialTabKind: String? = nil,
        initialSelectedItemID: String? = nil,
        onSpawn: @escaping (PeerSpawnRequest) async -> Bool,
        onClose: @escaping () -> Void
    ) {
        self.catalog = catalog
        self.activeRoomName = activeRoomName
        self.mcpCommand = mcpCommand
        self.initialTabKind = initialTabKind
        self.initialSelectedItemID = initialSelectedItemID
        self.onSpawn = onSpawn
        self.onClose = onClose
        _selectedTabKind = State(initialValue: initialTabKind ?? "")
        _selectedItemID = State(initialValue: initialSelectedItemID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack(spacing: 6) {
                Text("Add peer to \(activeRoomName)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(P.ink3)
                        .frame(width: 20, height: 20)
                        .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .accessibilityLabel("Close add peer launcher")
            }

            // Dynamic open-DATA tab pills + optional Custom tab
            if shotStatic {
                tabPillsRow
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    tabPillsRow
                }
            }

            if effectiveTabKind == Self.customTabKind {
                customEndpointForm
            } else if let group = activeGroup {
                catalogGroupSection(group)
            } else {
                Text("No adapters reported yet. Use Custom or attach over stdio below.")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, 4)
            }

            // External stdio attach snippet (always available)
            HStack(spacing: 6) {
                Text(mcpCommand)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(P.ink2)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(mcpCommand, forType: .string)
                    withAnimation(Theme.Motion.snappy) {
                        snippetCopied = true
                    }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1500))
                        withAnimation(Theme.Motion.snappy) {
                            snippetCopied = false
                        }
                    }
                } label: {
                    Text(snippetCopied ? "Copied" : "Copy")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(snippetCopied ? P.landed : P.ink2)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityLabel("Copy MCP setup command")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                BorderlessTonalGlassWell(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, lifted: false)
            )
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
            if hasNoise {
                text = String(text[..<range.lowerBound])
            }
        }
        return text
            .replacingOccurrences(of: " — ", with: " ")
            .replacingOccurrences(of: "—", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func rowStatusTag(for item: PeerCatalogItem) -> String {
        if item.installed {
            return "Ready"
        }
        if item.billingTier == "paid" {
            return "Key needed"
        }
        return "Not set up"
    }

    @ViewBuilder
    private func catalogItemRow(_ item: PeerCatalogItem, isSelected: Bool) -> some View {
        let displayName = Self.cleanDisplayName(item.name)
        let statusTag = Self.rowStatusTag(for: item)
        Button {
            withAnimation(Theme.Motion.snappy) {
                selectedItemID = item.id
                modelOverride = ""
            }
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(item.installed ? P.landed : P.ink3.opacity(0.38))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(displayName.isEmpty ? item.name : displayName)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(item.installed ? P.ink : P.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                Text(statusTag)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(item.installed ? P.landed : P.ink3)
                    .lineLimit(1)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(P.canopy)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                    .fill(isSelected ? P.canopy.opacity(colorScheme == .dark ? 0.16 : 0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(displayName.isEmpty ? item.name : displayName), \(statusTag)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func catalogGroupSection(_ group: PeerCatalogGroup) -> some View {
        let activeItem = selectedItem
        let readyItems = group.items.filter(\.installed)
        let moreItems = group.items.filter { !$0.installed }
        let showingMore = showUnavailableOptions || readyItems.isEmpty
            || moreItems.contains(where: { $0.id == activeItem?.id })
        let listContent = VStack(spacing: 2) {
            ForEach(readyItems) { item in
                catalogItemRow(item, isSelected: activeItem?.id == item.id)
            }
            if !moreItems.isEmpty {
                if !readyItems.isEmpty {
                    Button {
                        withAnimation(Theme.Motion.snappy) {
                            showUnavailableOptions.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showingMore ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(showingMore ? "Hide unconfigured (\(moreItems.count))" : "More options (\(moreItems.count))")
                                .font(.system(size: 10, weight: .medium))
                            Spacer(minLength: 4)
                        }
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if showingMore {
                    ForEach(moreItems) { item in
                        catalogItemRow(item, isSelected: activeItem?.id == item.id)
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            if shotStatic {
                listContent
                    .frame(maxHeight: 192, alignment: .top)
                    .clipped()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    listContent
                }
                .frame(maxHeight: 192)
            }

            if let item = activeItem {
                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        compactField(
                            title: "Model",
                            placeholder: item.defaultModel ?? "Model (optional)",
                            text: $modelOverride
                        )
                        compactField(
                            title: "Role",
                            placeholder: "Role (optional)",
                            text: $roleTag
                        )
                    }

                    Button {
                        submitCatalogItem(item)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isSubmitting ? "Adding…" : "Add to room")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(P.buttonPrimaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background {
                            TactileButtonFace(primary: true, pressed: false, cornerRadius: PopoverRoomMetrics.decisionButtonRadius)
                        }
                    }
                    .buttonStyle(TactilePressStyle())
                    .disabled(isSubmitting)
                    .accessibilityLabel("Add \(item.name) to room")
                }
            }
        }
    }

    private var customEndpointForm: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                compactField(title: "Name", placeholder: "Peer name", text: $customName)
                compactField(title: "Harness kind", placeholder: "harness_kind", text: $customHarnessKind)
            }
            HStack(spacing: 6) {
                compactField(title: "Modalities", placeholder: "modality (comma-sep)", text: $customModalities)
                compactField(title: "Operated targets", placeholder: "operated_target (comma-sep)", text: $customOperatedTargets)
            }
            HStack(spacing: 6) {
                compactField(title: "Dialect", placeholder: "protocol_dialect", text: $customDialect)
                compactField(title: "Model", placeholder: "model", text: $customModel)
            }
            compactField(title: "Endpoint URL", placeholder: "endpoint_url (e.g. wss:// or http://)", text: $customEndpoint)
            compactField(title: "Role", placeholder: "Role (optional)", text: $roleTag)

            let canSubmit = !customHarnessKind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !isSubmitting
            Button {
                submitCustomPeer()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text(isSubmitting ? "Adding…" : "Add to room")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(canSubmit ? P.buttonPrimaryText : P.ink3)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background {
                    if canSubmit {
                        TactileButtonFace(primary: true, pressed: false, cornerRadius: PopoverRoomMetrics.decisionButtonRadius)
                    } else {
                        RoundedRectangle(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, style: .continuous)
                            .fill(P.hairline)
                    }
                }
            }
            .buttonStyle(TactilePressStyle())
            .disabled(!canSubmit)
            .accessibilityLabel("Add custom peer to room")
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
                        modelOverride = ""
                        showUnavailableOptions = false
                    }
                } label: {
                    Text(group.label)
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? P.buttonPrimaryText : P.ink2)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background {
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(isSelected ? P.canopy : P.glassWell)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .strokeBorder(isSelected ? P.canopy.opacity(0.6) : P.hairline, lineWidth: 0.75)
                        )
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }

            if allowsCustom {
                let isCustom = effectiveTabKind == Self.customTabKind
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        selectedTabKind = Self.customTabKind
                    }
                } label: {
                    Text("Custom")
                        .font(.system(size: 10.5, weight: isCustom ? .semibold : .medium))
                        .foregroundStyle(isCustom ? P.buttonPrimaryText : P.ink2)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background {
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(isCustom ? P.canopy : P.glassWell)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .strokeBorder(isCustom ? P.canopy.opacity(0.6) : P.hairline, lineWidth: 0.75)
                        )
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityAddTraits(isCustom ? .isSelected : [])
            }
        }
    }

    private func compactField(title: String, placeholder: String, text: Binding<String>) -> some View {
        Group {
            if shotStatic {
                let isEmpty = text.wrappedValue.isEmpty
                Text(isEmpty ? placeholder : text.wrappedValue)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(isEmpty ? P.ink3 : P.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(placeholder, text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(P.ink)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(
            BorderlessTonalGlassWell(cornerRadius: PopoverRoomMetrics.decisionButtonRadius, lifted: false)
        )
        .accessibilityLabel(title)
    }

    private static func splitOpenTokens(_ raw: String) -> [String]? {
        let items = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? nil : items
    }

    private func submitCatalogItem(_ item: PeerCatalogItem) {
        guard !isSubmitting else { return }
        let chosenModel = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenRole = roleTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = PeerSpawnRequest(
            name: item.name,
            harnessKind: item.harnessKind,
            modalities: item.modalities,
            operatedTargets: item.operatedTargets,
            adapterID: item.id,
            model: chosenModel.isEmpty ? item.defaultModel : chosenModel,
            endpointURL: item.endpointURL,
            protocolDialect: item.protocolDialect,
            ephemeralRole: chosenRole.isEmpty ? nil : chosenRole
        )
        isSubmitting = true
        Task { @MainActor in
            let ok = await onSpawn(req)
            isSubmitting = false
            if ok {
                modelOverride = ""
                roleTag = ""
                onClose()
            }
        }
    }

    private func submitCustomPeer() {
        let kind = customHarnessKind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kind.isEmpty, !isSubmitting else { return }
        let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDialect = customDialect.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEndpoint = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRole = roleTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = PeerSpawnRequest(
            name: trimmedName.isEmpty ? nil : trimmedName,
            harnessKind: kind,
            modalities: Self.splitOpenTokens(customModalities),
            operatedTargets: Self.splitOpenTokens(customOperatedTargets),
            model: trimmedModel.isEmpty ? nil : trimmedModel,
            endpointURL: trimmedEndpoint.isEmpty ? nil : trimmedEndpoint,
            protocolDialect: trimmedDialect.isEmpty ? nil : trimmedDialect,
            ephemeralRole: trimmedRole.isEmpty ? nil : trimmedRole
        )
        isSubmitting = true
        Task { @MainActor in
            let ok = await onSpawn(req)
            isSubmitting = false
            if ok {
                customName = ""
                customHarnessKind = ""
                customModalities = ""
                customOperatedTargets = ""
                customDialect = ""
                customEndpoint = ""
                customModel = ""
                roleTag = ""
                onClose()
            }
        }
    }
}
