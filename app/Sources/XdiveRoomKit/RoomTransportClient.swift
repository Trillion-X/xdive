import Foundation
import Network
import SwiftUI

/// Persistent FIFO queue for offline voice steers, spatial ink, pings, and confirm decisions.
/// Survives Wi-Fi <-> cellular handoffs and app relaunches without dropping user intent.
@MainActor
public final class SurfaceActionQueue: ObservableObject {
    @Published public private(set) var items: [SurfaceAction] = []

    private let storageKey: String
    private let defaults: UserDefaults
    private let maxItems: Int

    public init(
        storageKey: String = "ai.xdive.room.action-queue.v1",
        appGroupSuite: String? = nil,
        maxItems: Int = 200
    ) {
        self.storageKey = storageKey
        self.defaults = appGroupSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.maxItems = max(1, maxItems)
        load()
    }

    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }

    public func enqueue(_ action: SurfaceAction) {
        guard !items.contains(where: { $0.id == action.id }) else { return }
        items.append(action)
        if items.count > maxItems {
            items.removeFirst(items.count - maxItems)
        }
        persist()
    }

    public func peek() -> SurfaceAction? {
        items.first
    }

    @discardableResult
    public func removeFirst(matchingID id: String) -> SurfaceAction? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = items.remove(at: index)
        persist()
        return removed
    }

    public func markAttempted(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].attempts += 1
        persist()
    }

    public func clear(roomID: String? = nil) {
        if let roomID {
            items.removeAll { $0.roomID == roomID }
        } else {
            items.removeAll()
        }
        persist()
    }

    /// Replays actions strictly in FIFO order until empty or a transport error stops delivery.
    /// Returns the count of successfully delivered actions.
    @discardableResult
    public func replay(using sender: (SurfaceAction) async throws -> Void) async -> Int {
        var delivered = 0
        while let head = peek() {
            do {
                try await sender(head)
                removeFirst(matchingID: head.id)
                delivered += 1
            } catch {
                markAttempted(id: head.id)
                break
            }
        }
        return delivered
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey) else {
            items = []
            return
        }
        if let decoded = try? JSONDecoder().decode([SurfaceAction].self, from: data) {
            items = decoded
        } else {
            items = []
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

public enum RoomConnectionPhase: String, Sendable, Equatable {
    case idle
    case connecting
    case connected
    case reconnecting
    case offline
    case revoked
}

public enum RoomTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case tokenInQueryForbidden
    case roomRevoked
    case httpStatus(Int, String)
    case noActiveRoom
    case noBearerToken

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "No valid room server endpoint is configured."
        case .tokenInQueryForbidden: return "Refused to send a room token in a URL query string."
        case .roomRevoked: return "This share has ended."
        case let .httpStatus(code, message): return "Server returned \(code): \(message)"
        case .noActiveRoom: return "Not connected to a room."
        case .noBearerToken: return "Missing room authorization token."
        }
    }
}

/// Ordered open-DATA transport client handling LAN -> join relay -> custom relay fallback,
/// `NWPathMonitor` network transitions, offline FIFO replay, `/api/peer-catalog`,
/// spatial ink, actor steering, `cursor_handoff`, and watch pairing.
@MainActor
public final class RoomTransportClient: ObservableObject {
    @Published public private(set) var phase: RoomConnectionPhase = .idle
    @Published public private(set) var snapshot: RoomSnapshot?
    @Published public private(set) var catalogPeers: [RoomPeer] = []
    @Published public private(set) var strokes: [SpatialStroke] = []
    @Published public private(set) var pings: [PointPing] = []
    @Published public private(set) var activeRoute: ReachabilityRoute?
    @Published public private(set) var isPathSatisfied: Bool = true
    @Published public private(set) var lastPathSignature: String = "unknown"
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var activeRoomURL: URL?
    @Published public private(set) var lastSpokenText: String?
    @Published public private(set) var lastDeliveryNotice: String?
    @Published public private(set) var lastHandoff: CursorHandoffEvent?
    @Published public private(set) var handoffCount: Int = 0
    @Published public private(set) var talkAndReadEnabled: Bool = false
    @Published public private(set) var isMicLive: Bool = false

    public let hostConfig: XdiveHostConfig
    public let actionQueue: SurfaceActionQueue
    public let deviceID: String
    public var onHandoffReceived: ((CursorHandoffEvent) -> Void)?

    private var activeLink: RoomFragmentLink?
    private var bearerToken: String?
    // The room key from the invite's fragment, held in memory only, for sealing ink and pings.
    private var roomKeyData: Data?
    private var overlaySeq = 0
    private var customRoutes: [ReachabilityRoute] = []
    private var seenHandoffIDs: [String] = []
    private var seenHandoffSet: Set<String> = []
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "ai.xdive.room.path-monitor")
    private let session: URLSession
    private var pollTask: Task<Void, Never>?
    private var routeCacheInvalidated = false

    public init(
        hostConfig: XdiveHostConfig = .default,
        actionQueue: SurfaceActionQueue? = nil,
        deviceID: String? = nil,
        session: URLSession? = nil
    ) {
        self.hostConfig = hostConfig
        self.actionQueue = actionQueue ?? SurfaceActionQueue(appGroupSuite: hostConfig.appGroupSuite)
        self.deviceID = deviceID ?? "dev_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))"
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 8
            cfg.timeoutIntervalForResource = 20
            cfg.waitsForConnectivity = true
            self.session = URLSession(configuration: cfg)
        }
        self.customRoutes = Self.defaultRoutes(hostConfig: hostConfig, lanOrigin: nil, roomOrigin: nil)
        clearStaleDemoQueueIfIdle()
    }

    deinit {
        pollTask?.cancel()
        pathMonitor?.cancel()
    }

    /// Builds the ordered open-DATA reachability ladder: LAN -> join relay -> custom relays.
    public static func defaultRoutes(
        hostConfig: XdiveHostConfig,
        lanOrigin: URL?,
        roomOrigin: URL?
    ) -> [ReachabilityRoute] {
        var routes: [ReachabilityRoute] = []
        if let lanOrigin {
            routes.append(
                ReachabilityRoute(
                    id: "lan-direct",
                    kind: .lan,
                    origin: lanOrigin,
                    priority: 5,
                    label: "Local network"
                )
            )
        }
        let relayURL = roomOrigin ?? hostConfig.defaultJoinOrigin
        routes.append(
            ReachabilityRoute(
                id: "join-relay",
                kind: .joinRelay,
                origin: relayURL,
                priority: 10,
                label: relayURL.host ?? "Relay"
            )
        )
        for (idx, origin) in hostConfig.relayOrigins.enumerated() {
            if origin == relayURL { continue }
            routes.append(
                ReachabilityRoute(
                    id: "custom-relay-\(idx)",
                    kind: .customRelay,
                    origin: origin,
                    priority: 20 + idx,
                    label: origin.host ?? "Custom relay"
                )
            )
        }
        return routes.sorted { $0.priority < $1.priority }
    }

    /// Starts observing Wi-Fi <-> cellular transitions via `NWPathMonitor`.
    public func startPathMonitoring() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            let iface: String
            if path.usesInterfaceType(.wifi) {
                iface = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                iface = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                iface = "ethernet"
            } else {
                iface = "other"
            }
            let signature = "\(satisfied ? "up" : "down"):\(iface):exp=\(path.isExpensive)"
            Task { @MainActor [weak self] in
                self?.handlePathTransition(satisfied: satisfied, signature: signature)
            }
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    public func stopPathMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handlePathTransition(satisfied: Bool, signature: String) {
        let changed = (signature != lastPathSignature)
        isPathSatisfied = satisfied
        lastPathSignature = signature
        guard changed else { return }
        routeCacheInvalidated = true
        if !satisfied {
            if phase == .connected || phase == .reconnecting {
                phase = .offline
            }
            return
        }
        if activeLink != nil || bearerToken != nil {
            phase = .reconnecting
            Task {
                await reconnectAndFlush()
            }
        }
    }

    /// Joins a room using a strict fragment-only `#t=<token>&k=<key>&e=<origin>` link.
    public func join(linkString: String, lanOrigin: URL? = nil) async throws {
        let link = try RoomFragmentLink.parse(linkString, defaultOrigin: hostConfig.defaultJoinOrigin)
        try await join(link: link, lanOrigin: lanOrigin)
    }

    public func join(link: RoomFragmentLink, lanOrigin: URL? = nil) async throws {
        activeLink = link
        bearerToken = link.token
        roomKeyData = link.keyData
        activeRoomURL = link.buildURL()
        customRoutes = Self.defaultRoutes(hostConfig: hostConfig, lanOrigin: lanOrigin, roomOrigin: link.origin)
        phase = .connecting
        lastErrorMessage = nil
        lastDeliveryNotice = nil
        startPathMonitoring()

        await reconnectAndFlush()
        startPollingLoop()
    }

    /// Joins directly via a host origin + bearer token (used by Watch token vault or LAN sessions).
    public func connect(roomID: String, origin: URL, bearerToken: String, lanOrigin: URL? = nil) async {
        let syntheticKey = RoomEnvelopeCrypto.generateRoomKey(byteCount: 32)
        activeLink = try? RoomFragmentLink(roomID: roomID, token: bearerToken, keyData: syntheticKey, origin: origin)
        self.bearerToken = bearerToken
        roomKeyData = nil
        activeRoomURL = nil
        customRoutes = Self.defaultRoutes(hostConfig: hostConfig, lanOrigin: lanOrigin, roomOrigin: origin)
        phase = .connecting
        lastErrorMessage = nil
        lastDeliveryNotice = nil
        startPathMonitoring()

        await reconnectAndFlush()
        startPollingLoop()
    }

    public func disconnect() {
        pollTask?.cancel()
        pollTask = nil
        activeLink = nil
        bearerToken = nil
        roomKeyData = nil
        activeRoomURL = nil
        activeRoute = nil
        phase = .idle
        snapshot = nil
        catalogPeers.removeAll()
        strokes.removeAll()
        pings.removeAll()
        isMicLive = false
        lastErrorMessage = nil
        lastDeliveryNotice = nil
        clearStaleDemoQueueIfIdle()
    }

    /// Clears all queued offline actions (e.g. stale preview taps).
    public func clearOfflineQueue() {
        actionQueue.clear()
        lastDeliveryNotice = nil
    }

    private func clearStaleDemoQueueIfIdle() {
        guard phase == .idle, activeLink == nil, bearerToken == nil else { return }
        let demoRoomIDs: Set<String> = ["preview-room", "local", "trillion-live-demo"]
        for roomID in demoRoomIDs {
            actionQueue.clear(roomID: roomID)
        }
    }

    /// Immediately ends and revokes the active room (`DELETE /rooms/:id`).
    public func revokeAndLeave() async {
        guard let roomID = snapshot?.roomID ?? activeLink?.roomID else {
            disconnect()
            return
        }
        if let route = activeRoute ?? customRoutes.first {
            let url = route.origin.appendingPathComponent("rooms").appendingPathComponent(roomID)
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            applyAuthHeader(to: &req)
            _ = try? await session.data(for: req)
        }
        markRevoked()
    }

    public func markRevoked() {
        pollTask?.cancel()
        pollTask = nil
        phase = .revoked
        isMicLive = false
        strokes.removeAll()
        pings.removeAll()
        if var snap = snapshot {
            snap.revoked = true
            snap.wakeState = .offline
            snapshot = snap
        }
        activeLink = nil
        bearerToken = nil
        roomKeyData = nil
        activeRoomURL = nil
        lastDeliveryNotice = "This share has ended."
    }

    public func reconnectAndFlush() async {
        if routeCacheInvalidated {
            activeRoute = nil
            routeCacheInvalidated = false
        }
        guard let route = await selectReachableRoute() else {
            phase = isPathSatisfied ? .reconnecting : .offline
            return
        }
        activeRoute = route
        phase = .connected
        lastErrorMessage = nil
        await refreshPeerCatalog()
        await pollCursorHandoffs()
        await actionQueue.replay { [weak self] action in
            guard let self else { throw RoomTransportError.noActiveRoom }
            try await self.sendQueuedAction(action, over: route)
        }
    }

    private func selectReachableRoute() async -> ReachabilityRoute? {
        for route in customRoutes {
            if let ok = try? await probe(route: route), ok {
                return route
            }
        }
        return nil
    }

    private func probe(route: ReachabilityRoute) async throws -> Bool {
        let healthPaths = route.kind == .lan ? ["health", "healthz"] : ["healthz", "health"]
        for path in healthPaths {
            let url = route.origin.appendingPathComponent(path)
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 2.5
            applyAuthHeader(to: &req)
            guard let (_, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse else {
                continue
            }
            if http.statusCode == 410 {
                markRevoked()
                throw RoomTransportError.roomRevoked
            }
            if http.statusCode == 200 {
                await fetchPeerCatalogOpportunistically(from: route)
                return true
            }
        }
        return false
    }

    private func fetchPeerCatalogOpportunistically(from route: ReachabilityRoute) async {
        let url = route.origin.appendingPathComponent("api").appendingPathComponent("peer-catalog")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 2.5
        applyAuthHeader(to: &req)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let catalog = try? JSONDecoder().decode(PeerCatalogResponse.self, from: data) else {
            return
        }
        catalogPeers = catalog.allPeers
        if var snap = snapshot, snap.peers.isEmpty {
            snap.peers = catalogPeers
            snapshot = snap
        }
    }

    /// Loads open-DATA peer entries dynamically from `/api/peer-catalog`.
    public func refreshPeerCatalog() async {
        guard let route = activeRoute ?? customRoutes.first else { return }
        let url = route.origin.appendingPathComponent("api").appendingPathComponent("peer-catalog")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuthHeader(to: &req)
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 410 {
                markRevoked()
                return
            }
            guard http.statusCode == 200 else { return }
            let catalog = try JSONDecoder().decode(PeerCatalogResponse.self, from: data)
            catalogPeers = catalog.allPeers
            if var snap = snapshot {
                let existingIDs = Set(snap.peers.map(\.id))
                let merged = snap.peers + catalogPeers.filter { !existingIDs.contains($0.id) }
                snap.peers = merged
                snapshot = snap
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Emits a `cursor_handoff` event to move the cursor smoothly across device bezels.
    @discardableResult
    public func emitCursorHandoff(
        toDeviceID: String,
        fromEdge: SurfaceEdge = .right,
        toEdge: SurfaceEdge = .left,
        normalizedY: Double = 0.48,
        targetXNorm: Double = 0.50,
        targetYNorm: Double = 0.50,
        velocityPtS: Double = 1480.0,
        peerID: String? = nil,
        accentCSS: String? = nil
    ) async -> CursorHandoffEvent {
        let event = CursorHandoffEvent(
            roomID: snapshot?.roomID ?? activeLink?.roomID,
            fromDeviceID: deviceID,
            toDeviceID: toDeviceID,
            fromEdge: fromEdge,
            toEdge: toEdge,
            normalizedY: normalizedY,
            targetXNorm: targetXNorm,
            targetYNorm: targetYNorm,
            velocityPtS: velocityPtS,
            peerID: peerID,
            accentCSS: accentCSS
        )
        ingestHandoff(event)

        if let data = try? JSONEncoder().encode(event) {
            let action = SurfaceAction(
                id: event.handoffID,
                roomID: event.roomID ?? "local",
                kind: .cursorHandoff,
                payloadJSON: data
            )
            await dispatchOrQueue(action)
        }
        return event
    }

    /// Polls `GET /v1/surfaces/cursor-handoff` and ingests any unseen handoff events.
    public func pollCursorHandoffs() async {
        guard let route = activeRoute else { return }
        let url = route.origin
            .appendingPathComponent("v1")
            .appendingPathComponent("surfaces")
            .appendingPathComponent("cursor-handoff")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuthHeader(to: &req)
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 410 {
                markRevoked()
                return
            }
            guard http.statusCode == 200 else { return }
            if let single = try? JSONDecoder().decode(CursorHandoffEvent.self, from: data) {
                ingestHandoff(single)
                return
            }
            struct Envelope: Decodable {
                let events: [CursorHandoffEvent]?
                let handoffs: [CursorHandoffEvent]?
            }
            if let env = try? JSONDecoder().decode(Envelope.self, from: data) {
                for ev in env.events ?? env.handoffs ?? [] {
                    ingestHandoff(ev)
                }
            }
        } catch {
            // Keep quiet during transient cellular hiccups.
        }
    }

    /// Deduplicates incoming handoffs by `handoff_id` before notifying overlays.
    @discardableResult
    public func ingestHandoff(_ event: CursorHandoffEvent) -> Bool {
        guard !seenHandoffSet.contains(event.handoffID) else { return false }
        seenHandoffSet.insert(event.handoffID)
        seenHandoffIDs.append(event.handoffID)
        if seenHandoffIDs.count > 256 {
            let dropped = seenHandoffIDs.removeFirst()
            seenHandoffSet.remove(dropped)
        }
        lastHandoff = event
        handoffCount += 1
        onHandoffReceived?(event)
        return true
    }

    /// Sends a normalized spatial ink stroke to `POST /rooms/:id/draw` (or queues offline).
    public func sendStroke(_ stroke: SpatialStroke) async {
        strokes.append(stroke)
        if strokes.count > 120 {
            strokes.removeFirst(strokes.count - 120)
        }
        guard let data = try? JSONEncoder().encode(stroke) else { return }
        let roomID = snapshot?.roomID ?? activeLink?.roomID ?? "local"
        let action = SurfaceAction(id: stroke.id, roomID: roomID, kind: .spatialStroke, payloadJSON: data)
        await dispatchOrQueue(action)
    }

    /// Drops an ephemeral 600 ms tap-to-ping ring without clicking host UI.
    public func sendPing(_ ping: PointPing) async {
        pings.append(ping)
        if pings.count > 24 {
            pings.removeFirst(pings.count - 24)
        }
        guard let data = try? JSONEncoder().encode(ping) else { return }
        let roomID = snapshot?.roomID ?? activeLink?.roomID ?? "local"
        let action = SurfaceAction(id: ping.id, roomID: roomID, kind: .pointPing, payloadJSON: data)
        await dispatchOrQueue(action)
    }

    public func pruneExpiredInk(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000), ephemeralMs: Int64 = 4500) {
        strokes.removeAll { !$0.pinned && (nowMs - $0.createdAtMs) > ephemeralMs }
        pings.removeAll { (nowMs - $0.createdAtMs) > 750 }
    }

    /// Sends a broadcast or targeted `actor_steer` payload (queued FIFO only when connected to a room).
    public func sendActorSteer(targetIDs: [String]?, text: String, modality: String = "voice") async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSpokenText = trimmed

        guard activeLink != nil || bearerToken != nil else {
            lastDeliveryNotice = "Heard: '\(trimmed)' — scan Mac QR to connect"
            return
        }

        struct SteerPayload: Codable {
            let room_id: String
            let actor_ids: [String]?
            let text: String
            let modality: String
            let from_device_id: String
        }
        let roomID = snapshot?.roomID ?? activeLink?.roomID ?? "local"
        let payload = SteerPayload(
            room_id: roomID,
            actor_ids: targetIDs,
            text: trimmed,
            modality: modality,
            from_device_id: deviceID
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let action = SurfaceAction(roomID: roomID, kind: .voiceSteer, payloadJSON: data)
        await dispatchOrQueue(action)
    }

    /// Submits an Allow or Pause decision for a pending confirm pill.
    public func respondToConfirm(item: ConfirmActionItem, allow: Bool) async {
        struct ConfirmPayload: Codable {
            let action_id: String
            let allow: Bool
            let device_id: String
        }
        let roomID = snapshot?.roomID ?? activeLink?.roomID ?? "local"
        let payload = ConfirmPayload(action_id: item.id, allow: allow, device_id: deviceID)
        if var snap = snapshot, snap.pendingConfirm?.id == item.id {
            snap.pendingConfirm = nil
            snapshot = snap
        }
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let action = SurfaceAction(roomID: roomID, kind: .confirmDecision, payloadJSON: data)
        await dispatchOrQueue(action)
    }

    /// Claims monotonic audio/reply attention on this device.
    public func claimAttentionHere() async {
        struct AttentionPayload: Codable {
            let device_id: String
            let prev_seq: UInt64
        }
        let nextSeq = (snapshot?.attentionSeq ?? 0) + 1
        if var snap = snapshot {
            snap.attentionHolder = deviceID
            snap.attentionSeq = nextSeq
            snapshot = snap
        }
        let roomID = snapshot?.roomID ?? activeLink?.roomID ?? "local"
        let payload = AttentionPayload(device_id: deviceID, prev_seq: nextSeq - 1)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let action = SurfaceAction(roomID: roomID, kind: .attentionClaim, payloadJSON: data)
        await dispatchOrQueue(action)
    }

    /// Mints a short-lived 6-char watch pairing code (`POST /api/devices/watch-pair`).
    public func mintWatchPairCode(origin: URL? = nil) async throws -> WatchPairMintResult {
        guard let base = origin ?? activeRoute?.origin ?? customRoutes.first?.origin else {
            throw RoomTransportError.invalidEndpoint
        }
        let url = base.appendingPathComponent("api").appendingPathComponent("devices").appendingPathComponent("watch-pair")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(to: &req)
        let body: [String: String] = [
            "action": "mint",
            "room_id": snapshot?.roomID ?? activeLink?.roomID ?? "default",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw RoomTransportError.invalidEndpoint }
        if http.statusCode == 410 { throw RoomTransportError.roomRevoked }
        guard (200..<300).contains(http.statusCode) else {
            throw RoomTransportError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(WatchPairMintResult.self, from: data)
    }

    /// Redeems a 6-char pairing code (`POST /api/devices/watch-pair`) for a scoped watch room token.
    public func redeemWatchPairCode(_ code: String, origin: URL? = nil) async throws -> WatchPairRedeemResult {
        guard let base = origin ?? activeRoute?.origin ?? customRoutes.first?.origin else {
            throw RoomTransportError.invalidEndpoint
        }
        let url = base.appendingPathComponent("api").appendingPathComponent("devices").appendingPathComponent("watch-pair")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "action": "redeem",
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "device_id": deviceID,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw RoomTransportError.invalidEndpoint }
        if http.statusCode == 410 { throw RoomTransportError.roomRevoked }
        guard (200..<300).contains(http.statusCode) else {
            throw RoomTransportError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(WatchPairRedeemResult.self, from: data)
    }

    public func toggleTalkAndRead() {
        talkAndReadEnabled.toggle()
    }

    public func setMicLive(_ live: Bool) {
        isMicLive = live
    }

    public func loadSnapshot(_ newSnapshot: RoomSnapshot) {
        self.snapshot = newSnapshot
        if newSnapshot.revoked {
            markRevoked()
        }
    }

    /// Clean interactive preview snapshot containing zero vendor names or inline literals.
    public func loadInteractivePreview() {
        let palette = hostConfig.darkTokens
        let previewPeers = [
            RoomPeer(
                id: "peer-local-alpha",
                displayName: "Local Reasoner",
                kind: .ai,
                harnessLabel: "CLI",
                modelLabel: "local-weights",
                accentCSS: palette.info.cssHex,
                presence: .speaking,
                permission: .draw,
                modalities: ["voice", "ink", "screen"]
            ),
            RoomPeer(
                id: "peer-browser-beta",
                displayName: "Browser Agent",
                kind: .ai,
                harnessLabel: "Browser",
                modelLabel: "custom-endpoint",
                accentCSS: palette.success.cssHex,
                presence: .listening,
                permission: .draw,
                modalities: ["screen", "ink"]
            ),
            RoomPeer(
                id: "peer-human-gamma",
                displayName: "Room Host",
                kind: .human,
                harnessLabel: "Desktop",
                accentCSS: palette.warning.cssHex,
                presence: .silent,
                permission: .host,
                modalities: ["voice", "ink", "control"]
            ),
            RoomPeer(
                id: "peer-device-delta",
                displayName: "Pocket Display",
                kind: .device,
                harnessLabel: "Phone",
                accentCSS: palette.portalGlow.cssHex,
                presence: .listening,
                permission: .draw,
                modalities: ["voice", "ink"]
            ),
        ]
        snapshot = RoomSnapshot(
            roomID: "preview-room",
            title: "Shared Surface",
            wakeState: .awakeUnlocked,
            myPermission: .draw,
            peers: previewPeers,
            surfaces: [
                RoomSurfaceDescriptor(id: "surf-main", label: "Primary Display"),
                RoomSurfaceDescriptor(id: "surf-side", label: "Notes Window"),
            ],
            activeSurfaceID: "surf-main",
            activeCaption: "Ready to collaborate by voice, spatial ink, or cursor handoff.",
            attentionHolder: deviceID,
            attentionSeq: 1,
            pendingConfirm: nil,
            revoked: false,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        catalogPeers = previewPeers
        phase = .connected
    }

    private func dispatchOrQueue(_ action: SurfaceAction) async {
        guard activeLink != nil || bearerToken != nil else {
            lastDeliveryNotice = "Not connected yet — scan Mac QR or paste a room link to send."
            return
        }
        guard let route = activeRoute, phase == .connected else {
            actionQueue.enqueue(action)
            lastDeliveryNotice = "Offline — queued to send when reconnected."
            return
        }
        do {
            try await sendQueuedAction(action, over: route)
            if action.kind == .voiceSteer {
                lastDeliveryNotice = "Sent to room"
            }
        } catch RoomTransportError.roomRevoked {
            markRevoked()
        } catch {
            actionQueue.enqueue(action)
            phase = isPathSatisfied ? .reconnecting : .offline
            lastDeliveryNotice = "Connection paused — saved to send when back online."
        }
    }

    private func sendQueuedAction(_ action: SurfaceAction, over route: ReachabilityRoute) async throws {
        let url: URL
        var bodyData = action.payloadJSON
        switch action.kind {
        case .cursorHandoff:
            if route.kind == .lan {
                url = route.origin.appendingPathComponent("v1").appendingPathComponent("surfaces").appendingPathComponent("cursor-handoff")
            } else {
                url = route.origin.appendingPathComponent("rooms").appendingPathComponent(action.roomID).appendingPathComponent("handoff")
            }
        case .spatialStroke, .pointPing:
            url = route.origin.appendingPathComponent("rooms").appendingPathComponent(action.roomID).appendingPathComponent("draw")
            if let keyData = roomKeyData {
                // In a room with a key nothing goes out in the clear. A payload that cannot be sealed is not sent.
                guard let sealed = sealedOverlayBody(action, keyData: keyData) else { return }
                bodyData = sealed
            }
        case .voiceSteer:
            struct IncomingSteer: Decodable { let text: String }
            let spokenText = (try? JSONDecoder().decode(IncomingSteer.self, from: action.payloadJSON).text)
                ?? String(data: action.payloadJSON, encoding: .utf8)
                ?? ""
            if route.kind == .lan {
                url = route.origin.appendingPathComponent("api").appendingPathComponent("desk").appendingPathComponent("send")
                let deskBody: [String: String] = ["text": spokenText, "sender": "iPhone"]
                bodyData = try JSONSerialization.data(withJSONObject: deskBody)
            } else {
                url = route.origin.appendingPathComponent("rooms").appendingPathComponent(action.roomID).appendingPathComponent("signal")
                let signalBody: [String: String] = [
                    "type": "voice_steer",
                    "text": spokenText,
                    "from_device_id": deviceID,
                ]
                bodyData = try JSONSerialization.data(withJSONObject: signalBody)
            }
        case .confirmDecision:
            url = route.origin.appendingPathComponent("rooms").appendingPathComponent(action.roomID).appendingPathComponent("confirm")
        case .attentionClaim:
            url = route.origin.appendingPathComponent("api").appendingPathComponent("devices").appendingPathComponent("attention")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(action.id, forHTTPHeaderField: "Idempotency-Key")
        req.httpBody = bodyData
        applyAuthHeader(to: &req)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RoomTransportError.invalidEndpoint
        }
        if http.statusCode == 410 {
            throw RoomTransportError.roomRevoked
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RoomTransportError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
    }

    private func sealedOverlayBody(_ action: SurfaceAction, keyData: Data) -> Data? {
        guard let roomID = activeLink?.roomID,
              let token = bearerToken,
              let actorID = RoomOverlaySeal.actorID(fromBearerToken: token) else { return nil }
        let decoder = JSONDecoder()
        let event: [String: Any]
        let surfaceID: String
        switch action.kind {
        case .spatialStroke:
            guard let stroke = try? decoder.decode(SpatialStroke.self, from: action.payloadJSON) else { return nil }
            event = RoomOverlaySeal.strokeEvent(stroke, actorID: actorID)
            surfaceID = stroke.surfaceID ?? ""
        case .pointPing:
            guard let ping = try? decoder.decode(PointPing.self, from: action.payloadJSON) else { return nil }
            event = RoomOverlaySeal.pingEvent(ping, actorID: actorID)
            surfaceID = ping.surfaceID ?? ""
        default:
            return nil
        }
        overlaySeq += 1
        return try? RoomOverlaySeal.sealedBody(
            event: event,
            surfaceID: surfaceID,
            actorID: actorID,
            keyData: keyData,
            roomID: roomID,
            seq: overlaySeq
        )
    }

    private func applyAuthHeader(to request: inout URLRequest) {
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
    }

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self else { break }
                if self.phase == .connected {
                    await self.pollCursorHandoffs()
                    self.pruneExpiredInk()
                }
            }
        }
    }
}
