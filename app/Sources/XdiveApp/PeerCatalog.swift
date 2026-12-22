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
}

// MARK: - 100% Open-DATA Inline `+ Add Peer` Launcher (Zero Dumb Inputs, Zero Borders)

struct AddPeerLauncherView: View {
    let catalog: PeerCatalogPayload?
    let activeRoomName: String
    let mcpCommand: String
    var initialTabKind: String? = nil
    var initialSelectedItemID: String? = nil
    var onOpenCustomSettings: (() -> Void)? = nil
    let onSpawn: (PeerSpawnRequest) async -> Bool
    let onClose: () -> Void

    @State private var selectedTabKind: String = ""
    @State private var selectedItemID: String? = nil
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

    init(
        catalog: PeerCatalogPayload?,
        activeRoomName: String,
        mcpCommand: String,
        initialTabKind: String? = nil,
        initialSelectedItemID: String? = nil,
        onOpenCustomSettings: (() -> Void)? = nil,
        onSpawn: @escaping (PeerSpawnRequest) async -> Bool,
        onClose: @escaping () -> Void
    ) {
        self.catalog = catalog
        self.activeRoomName = activeRoomName
        self.mcpCommand = mcpCommand
        self.initialTabKind = initialTabKind
        self.initialSelectedItemID = initialSelectedItemID
        self.onOpenCustomSettings = onOpenCustomSettings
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
                    Button(action: onOpenCustomSettings) {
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
                    .xdiveTooltip("Configure custom adapters in Settings")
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
        Button {
            withAnimation(Theme.Motion.snappy) {
                selectedItemID = item.id
            }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(item.installed ? P.landed : P.ink3.opacity(0.32))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(displayName.isEmpty ? item.name : displayName)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(item.installed ? P.ink : P.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if !item.installed {
                    Text(item.billingTier == "paid" ? "Key" : "Setup")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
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
    }

    @ViewBuilder
    private func catalogGroupSection(_ group: PeerCatalogGroup) -> some View {
        let activeItem = selectedItem
        let listContent = VStack(spacing: 2) {
            ForEach(group.items) { item in
                catalogItemRow(item, isSelected: activeItem?.id == item.id)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            if shotStatic {
                listContent
                    .frame(maxHeight: 196, alignment: .top)
                    .clipped()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    listContent
                }
                .frame(maxHeight: 196)
            }

            if let item = activeItem {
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
                    .frame(height: 29)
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

    private var tabPillsRow: some View {
        HStack(spacing: 4) {
            ForEach(groups) { group in
                let isSelected = effectiveTabKind == group.kind
                Button {
                    withAnimation(Theme.Motion.snappy) {
                        selectedTabKind = group.kind
                        selectedItemID = group.items.first?.id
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
            endpointURL: item.endpointURL,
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
