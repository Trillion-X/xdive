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

/// Knows one room: who is in it, what this person may do, and whether it is still there. All of it comes from the room
/// server's own event stream (`RoomFacts`), so nothing here is guessed. The picture, the voices and the drawings are the room
/// page's (`RoomPage`); this client sends the few things that are not the page's: a cursor that crosses over, words for an
/// AI, and the answer to what an AI asks.
///
/// On the computer's own network it can also talk to the computer beside it, which has no event stream and is asked again
/// and again.
@MainActor
public final class RoomTransportClient: ObservableObject {
    @Published public private(set) var phase: RoomConnectionPhase = .idle
    @Published public private(set) var snapshot: RoomSnapshot?
    @Published public private(set) var catalogPeers: [RoomPeer] = []
    @Published public private(set) var activeRoute: ReachabilityRoute?
    @Published public private(set) var isPathSatisfied: Bool = true
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var activeRoomURL: URL?
    @Published public private(set) var lastSpokenText: String?
    @Published public private(set) var lastDeliveryNotice: String?
    @Published public private(set) var lastHandoff: CursorHandoffEvent?
    @Published public private(set) var handoffCount: Int = 0
    @Published public private(set) var isMicLive: Bool = false
    /// Why the last room ended, while its end is still on the screen.
    @Published public private(set) var end: RoomEnd?

    public let hostConfig: XdiveHostConfig
    public let actionQueue: SurfaceActionQueue
    public let deviceID: String
    public var onHandoffReceived: ((CursorHandoffEvent) -> Void)?
    /// What just happened in the room, once each.
    public var onNews: ((RoomNews) -> Void)?

    private var facts: RoomFacts?
    private var activeLink: RoomFragmentLink?
    private var bearerToken: String?
    private var needsVisitorPass = false
    private var visitID: String?
    private var routes: [ReachabilityRoute] = []
    private var seenHandoffIDs: [String] = []
    private var pathMonitor: NWPathMonitor?
    private var pathSignature = ""
    private let session: URLSession
    private let streams: URLSession
    private var following: Task<Void, Never>?

    /// Made-up people and rooms are only for an app started to be shown (on the phone, on the watch).
    public static let isDemo = ProcessInfo.processInfo.arguments.contains { $0 == "-xdive-room-demo" || $0 == "-xdive-watch-demo" }

    public init(
        hostConfig: XdiveHostConfig = .default,
        actionQueue: SurfaceActionQueue? = nil,
        deviceID: String? = nil,
        session: URLSession? = nil
    ) {
        self.hostConfig = hostConfig
        self.actionQueue = actionQueue ?? SurfaceActionQueue(appGroupSuite: hostConfig.appGroupSuite)
        self.deviceID = deviceID ?? "dev_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))"
        let asks = URLSessionConfiguration.ephemeral
        asks.timeoutIntervalForRequest = 8
        asks.timeoutIntervalForResource = 20
        self.session = session ?? URLSession(configuration: asks)
        // The server says something every fifteen seconds. Longer than this without a word is a line that is gone.
        let listens = URLSessionConfiguration.ephemeral
        listens.timeoutIntervalForRequest = 24
        self.streams = session ?? URLSession(configuration: listens)
        clearStaleDemoQueueIfIdle()
    }

    deinit {
        following?.cancel()
        pathMonitor?.cancel()
    }

    /// This phone's own id in the room, from its link (or its visitor id once the page joins a shared link).
    public var myID: String? { facts?.me }

    /// Records the visitor id the room page received after joining with a shared link.
    public func useVisitorID(_ id: String) {
        guard var facts else { return }
        facts.useVisitorID(id)
        self.facts = facts
        if snapshot != facts.snapshot { snapshot = facts.snapshot }
    }

    /// Whose voice one of the room page's connections carries.
    func person(ofConnection name: String) -> String? { facts?.voices[name] }

    /// Where a room can be reached, in the order it is tried: the computer beside the phone, the room's server, any other.
    public static func defaultRoutes(
        hostConfig: XdiveHostConfig,
        lanOrigin: URL?,
        roomOrigin: URL?
    ) -> [ReachabilityRoute] {
        let relay = roomOrigin ?? hostConfig.defaultJoinOrigin
        var routes = lanOrigin.map { [ReachabilityRoute(id: "lan-direct", kind: .lan, origin: $0, priority: 5, label: "Local network")] } ?? []
        routes.append(ReachabilityRoute(id: "join-relay", kind: .joinRelay, origin: relay, priority: 10, label: relay.host ?? "Relay"))
        for (index, origin) in hostConfig.relayOrigins.enumerated() where origin != relay {
            routes.append(ReachabilityRoute(id: "custom-relay-\(index)", kind: .customRelay, origin: origin, priority: 20 + index, label: origin.host ?? "Custom relay"))
        }
        return routes
    }

    // MARK: Coming in and going

    /// Joins a room by its link. Both secrets are in the part after the #, and are never written or sent anywhere but there.
    public func join(linkString: String, lanOrigin: URL? = nil) async throws {
        try await join(link: RoomFragmentLink.parse(linkString, defaultOrigin: hostConfig.defaultJoinOrigin), lanOrigin: lanOrigin)
    }

    public func join(link: RoomFragmentLink, lanOrigin: URL? = nil) async throws {
        await begin(roomID: link.roomID, token: link.token, origin: link.origin, lanOrigin: lanOrigin, link: link)
    }

    /// Joins with a room's token alone (the watch, a room code). Without the room's key there is no page to show.
    public func connect(roomID: String, origin: URL, bearerToken: String, lanOrigin: URL? = nil) async {
        await begin(roomID: roomID, token: bearerToken, origin: origin, lanOrigin: lanOrigin, link: nil)
    }

    private func begin(roomID: String, token: String, origin: URL, lanOrigin: URL?, link: RoomFragmentLink?) async {
        following?.cancel()
        let isShared = RoomFacts.Claims.read(token)?.isSharedPass == true
        activeLink = link
        bearerToken = token
        needsVisitorPass = isShared
        visitID = isShared ? UUID().uuidString.lowercased() : nil
        // For a shared link, wait for the visitor pass before opening the page so the page and stream share one visit
        // and any later WebView reload comes back as the same visitor.
        activeRoomURL = isShared ? nil : link?.pageURL
        routes = Self.defaultRoutes(hostConfig: hostConfig, lanOrigin: lanOrigin, roomOrigin: origin)
        facts = RoomFacts(roomID: roomID, token: token)
        snapshot = facts?.snapshot
        catalogPeers = []
        activeRoute = nil
        end = nil
        lastErrorMessage = nil
        lastDeliveryNotice = nil
        phase = .connecting
        startPathMonitoring()
        follow()
        // Whoever asked waits for the first word from the room, but never long.
        for _ in 0..<80 where phase == .connecting { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    public func disconnect() {
        forgetRoom()
        end = nil
        snapshot = nil
        catalogPeers = []
        phase = .idle
        lastErrorMessage = nil
        lastDeliveryNotice = nil
        clearStaleDemoQueueIfIdle()
    }

    private func forgetRoom() {
        following?.cancel()
        following = nil
        facts = nil
        activeLink = nil
        bearerToken = nil
        needsVisitorPass = false
        visitID = nil
        activeRoomURL = nil
        activeRoute = nil
        isMicLive = false
    }

    /// Ends the room for everyone (`DELETE /rooms/:id`). Only its host may.
    public func revokeAndLeave() async {
        if let route = activeRoute ?? routes.first, let room = snapshot?.roomID {
            _ = try? await call(route, "rooms", room, method: "DELETE")
        }
        markRevoked()
    }

    /// Takes somebody out of the room for good (`POST /rooms/:id/acl`): their line is closed and their link opens nothing any
    /// more. Only the host may.
    public func takeOut(_ id: String) async throws {
        guard let route = activeRoute ?? routes.first, let room = snapshot?.roomID else { throw RoomTransportError.invalidEndpoint }
        struct Out: Encodable { let actor_id: String; let revoke = true }
        _ = try await call(route, "rooms", room, "acl", body: JSONEncoder().encode(Out(actor_id: id)))
    }

    public func markRevoked() { ended(.closed) }

    private func ended(_ why: RoomEnd) {
        guard phase != .revoked else { return }
        if let room = snapshot?.roomID { actionQueue.clear(roomID: room) }
        forgetRoom()
        end = why
        phase = .revoked
        snapshot?.revoked = true
        snapshot?.wakeState = .offline
        snapshot?.pendingConfirm = nil
        lastDeliveryNotice = "This share has ended."
        onNews?(.ended(why))
    }

    // MARK: Staying in

    /// Follows Wi-Fi and cellular as the phone moves between them.
    public func startPathMonitoring() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            let signature = "\(isUp) \(path.availableInterfaces.map(\.name).joined(separator: ","))"
            Task { @MainActor [weak self] in self?.pathMoved(isUp: isUp, signature: signature) }
        }
        monitor.start(queue: DispatchQueue(label: "ai.xdive.room.path-monitor"))
        pathMonitor = monitor
    }

    private func pathMoved(isUp: Bool, signature: String) {
        let isFirst = pathSignature.isEmpty, isNew = signature != pathSignature
        pathSignature = signature
        isPathSatisfied = isUp
        guard isNew, !isFirst, bearerToken != nil else { return }
        if isUp { Task { await reconnectAndFlush() } } else { lost() }
    }

    /// Opens the line again at once, without waiting its turn (the app is back in front, the network changed).
    public func reconnectAndFlush() async {
        guard bearerToken != nil else { return }
        if phase != .connecting { phase = .reconnecting }
        follow()
    }

    private func follow() {
        following?.cancel()
        following = Task { [weak self] in
            var wait: UInt64 = 250
            while !Task.isCancelled {
                let began = Date()
                await self?.stayOnce()
                guard !Task.isCancelled, let self, self.bearerToken != nil else { return }
                self.lost()
                if Date().timeIntervalSince(began) > 10 { wait = 250 }
                try? await Task.sleep(nanoseconds: wait * 1_000_000)
                wait = min(wait * 2, 4000)
            }
        }
    }

    private func lost() {
        guard phase != .idle, phase != .revoked else { return }
        activeRoute = nil
        phase = isPathSatisfied ? .reconnecting : .offline
    }

    /// Stays with the first place that answers, until it stops answering.
    private func stayOnce() async {
        for route in routes where !Task.isCancelled && bearerToken != nil {
            do {
                if route.kind == .lan { try await stayBeside(route) } else { try await listen(to: route) }
                return
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    /// Trades a shared pass ("link") once for this visit's own pass and adopts it for the stream, requests, and page URL
    /// in one step. Retries on network errors carry the same `visit_id`, so a lost answer never creates a second guest.
    private func adoptVisitorPass(on route: ReachabilityRoute) async throws -> Bool {
        guard needsVisitorPass, let room = facts?.snapshot.roomID else { return true }
        var request = URLRequest(url: route.origin.appendingPathComponent("rooms").appendingPathComponent(room).appendingPathComponent("join"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(to: &request)
        var body: [String: Any] = ["visitor_pass": true]
        if let visitID { body["visit_id"] = visitID }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RoomTransportError.invalidEndpoint }
        if status == 410 { ended(.closed); return false }
        if status == 403 || status == 404 { ended(.gone); return false }
        if status == 429 {
            lastErrorMessage = "This room is full."
            ended(.gone)
            return false
        }
        guard (200..<300).contains(status) else { throw RoomTransportError.httpStatus(status, "") }
        struct JoinReply: Decodable {
            struct Peer: Decodable { let actor_id: String? }
            let token: String?
            let peer: Peer?
        }
        let reply = try? JSONDecoder().decode(JoinReply.self, from: data)
        if let visitorToken = reply?.token, !visitorToken.isEmpty {
            bearerToken = visitorToken
            let nextFacts = RoomFacts(roomID: room, token: visitorToken)
            facts = nextFacts
            snapshot = nextFacts.snapshot
            if let link = activeLink {
                let updated = link.withToken(visitorToken)
                activeLink = updated
                activeRoomURL = updated.pageURL
            }
        } else {
            if let actorID = reply?.peer?.actor_id, !actorID.isEmpty {
                useVisitorID(actorID)
            }
            activeRoomURL = activeLink?.pageURL
        }
        needsVisitorPass = false
        return true
    }

    private func listen(to route: ReachabilityRoute) async throws {
        if needsVisitorPass {
            guard try await adoptVisitorPass(on: route) else { return }
        }
        guard let room = facts?.snapshot.roomID else { return }
        var request = URLRequest(url: route.origin.appendingPathComponent("rooms").appendingPathComponent(room).appendingPathComponent("events"))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAuthHeader(to: &request)
        let (bytes, response) = try await streams.bytes(for: request)
        try Task.checkCancellation()
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RoomTransportError.invalidEndpoint }
        if status == 410 { return ended(.closed) }
        if status == 403 || status == 404 { return ended(.gone) }
        if status == 429 {
            lastErrorMessage = "This room is full."
            return ended(.gone)
        }
        guard status == 200 else { throw RoomTransportError.httpStatus(status, "") }
        var reader = RoomEventReader()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let event = reader.take(line: line) else { continue }
            take(event)
            guard bearerToken != nil else { return }
            if phase != .connected { arrived(by: route) }
        }
    }

    private func take(_ event: RoomEvent) {
        guard var facts else { return }
        let news = facts.take(event)
        self.facts = facts
        if snapshot != facts.snapshot { snapshot = facts.snapshot }
        for piece in news {
            switch piece {
            case let .crossed(handoff): if ingestHandoff(handoff) { onNews?(piece) }
            case let .ended(why): return ended(why)
            default: onNews?(piece)
            }
        }
    }

    private func arrived(by route: ReachabilityRoute) {
        activeRoute = route
        phase = .connected
        lastErrorMessage = nil
        Task {
            await actionQueue.replay { [weak self] action in
                guard let self else { throw RoomTransportError.noActiveRoom }
                try await self.send(action, over: route)
            }
        }
    }

    // MARK: The computer beside the phone

    /// The computer on the same network answers questions, but sends no events.
    private func stayBeside(_ route: ReachabilityRoute) async throws {
        var isHere = false
        for path in ["health", "healthz"] where !isHere { isHere = (try? await call(route, path)) != nil }
        guard isHere else { throw RoomTransportError.invalidEndpoint }
        if needsVisitorPass {
            guard let relay = routes.first(where: { $0.kind != .lan }) else {
                throw RoomTransportError.invalidEndpoint
            }
            guard try await adoptVisitorPass(on: relay) else { return }
        }
        if activeRoomURL == nil { activeRoomURL = activeLink?.pageURL }
        arrived(by: route)
        if let data = try? await call(route, "api", "peer-catalog"), let catalog = try? JSONDecoder().decode(PeerCatalogResponse.self, from: data) {
            catalogPeers = catalog.allPeers
        }
        while !Task.isCancelled {
            let data = try await call(route, "v1", "surfaces", "cursor-handoff")
            struct Many: Decodable { let events: [CursorHandoffEvent]?; let handoffs: [CursorHandoffEvent]? }
            let many = try? JSONDecoder().decode(Many.self, from: data)
            for event in (try? JSONDecoder().decode(CursorHandoffEvent.self, from: data)).map({ [$0] }) ?? many?.events ?? many?.handoffs ?? [] where ingestHandoff(event) {
                onNews?(.crossed(event))
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    // MARK: The cursor

    /// Brings the cursor over to this phone, or sends it back.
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
            roomID: snapshot?.roomID,
            fromDeviceID: deviceID,
            toDeviceID: toDeviceID,
            fromEdge: fromEdge,
            toEdge: toEdge,
            normalizedY: normalizedY,
            targetXNorm: targetXNorm,
            targetYNorm: targetYNorm,
            velocityPtS: velocityPtS,
            peerID: peerID ?? myID,
            accentCSS: accentCSS
        )
        ingestHandoff(event)
        if let data = try? JSONEncoder().encode(event) {
            await dispatchOrQueue(SurfaceAction(id: event.handoffID, roomID: event.roomID ?? "local", kind: .cursorHandoff, payloadJSON: data))
        }
        return event
    }

    /// Takes each crossing once, however many ways it arrives.
    @discardableResult
    public func ingestHandoff(_ event: CursorHandoffEvent) -> Bool {
        guard !seenHandoffIDs.contains(event.handoffID) else { return false }
        seenHandoffIDs = seenHandoffIDs.suffix(255) + [event.handoffID]
        lastHandoff = event
        handoffCount += 1
        onHandoffReceived?(event)
        return true
    }

    // MARK: Words, and answers

    /// Sends words to the AIs of the room, or to the ones named.
    public func sendActorSteer(targetIDs: [String]?, text: String, modality: String = "voice") async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastSpokenText = trimmed
        guard bearerToken != nil else {
            lastDeliveryNotice = "Not in a room, so nobody got “\(trimmed)”."
            return
        }
        let words = Steer(actor_ids: targetIDs, text: trimmed, modality: modality, from_device_id: deviceID)
        guard let data = try? JSONEncoder().encode(words) else { return }
        await dispatchOrQueue(SurfaceAction(roomID: snapshot?.roomID ?? "local", kind: .voiceSteer, payloadJSON: data))
    }

    /// Answers what an AI asked: go on, or stop.
    public func respondToConfirm(item: ConfirmActionItem, allow: Bool) async {
        facts?.answered(item.id)
        if snapshot?.pendingConfirm?.id == item.id { snapshot?.pendingConfirm = nil }
        guard let data = try? JSONEncoder().encode(Answer(action_id: item.id, allow: allow, device_id: deviceID, to_actor: item.actorID)) else { return }
        await dispatchOrQueue(SurfaceAction(roomID: snapshot?.roomID ?? "local", kind: .confirmDecision, payloadJSON: data))
    }

    /// Says that this device now listens and answers for the person. Only the computer beside the phone keeps that.
    public func claimAttentionHere() async {
        struct Claim: Codable { let device_id: String; let prev_seq: UInt64 }
        let before = snapshot?.attentionSeq ?? 0
        snapshot?.attentionHolder = deviceID
        snapshot?.attentionSeq = before + 1
        guard activeRoute?.kind == .lan, let data = try? JSONEncoder().encode(Claim(device_id: deviceID, prev_seq: before)) else { return }
        await dispatchOrQueue(SurfaceAction(roomID: snapshot?.roomID ?? "local", kind: .attentionClaim, payloadJSON: data))
    }

    private struct Steer: Codable { let actor_ids: [String]?; let text: String; let modality: String; let from_device_id: String }
    private struct Answer: Codable { let action_id: String; let allow: Bool; let device_id: String; let to_actor: String }

    /// Takes everything not sent yet out of the queue.
    public func clearOfflineQueue() {
        actionQueue.clear()
        lastDeliveryNotice = nil
    }

    private func clearStaleDemoQueueIfIdle() {
        guard phase == .idle, bearerToken == nil else { return }
        for room in ["preview-room", "local", "trillion-live-demo"] { actionQueue.clear(roomID: room) }
    }

    private func dispatchOrQueue(_ action: SurfaceAction) async {
        guard bearerToken != nil else {
            lastDeliveryNotice = "Not connected yet. Join a room first."
            return
        }
        // A cursor crosses now or not at all. Words and answers can wait for the room.
        let canWait = action.kind == .voiceSteer || action.kind == .confirmDecision
        guard let route = activeRoute, phase == .connected else {
            if canWait { actionQueue.enqueue(action) }
            lastDeliveryNotice = canWait ? "Waits for the room." : nil
            return
        }
        do {
            try await send(action, over: route)
            if action.kind == .voiceSteer { lastDeliveryNotice = "Sent" }
        } catch RoomTransportError.roomRevoked {
            ended(.closed)
        } catch let RoomTransportError.httpStatus(_, words) {
            // The room answered, and said no. Asking again changes nothing, and the line is fine.
            lastDeliveryNotice = words
        } catch {
            if canWait { actionQueue.enqueue(action) }
            lastDeliveryNotice = canWait ? "Waits for the room." : nil
        }
    }

    private func send(_ action: SurfaceAction, over route: ReachabilityRoute) async throws {
        let isBeside = route.kind == .lan
        switch action.kind {
        case .cursorHandoff where isBeside:
            try await call(route, "v1", "surfaces", "cursor-handoff", body: action.payloadJSON, key: action.id)
        case .cursorHandoff:
            try await call(route, "rooms", action.roomID, "handoff", body: action.payloadJSON, key: action.id)
        case .voiceSteer:
            guard let words = try? JSONDecoder().decode(Steer.self, from: action.payloadJSON) else { return }
            if isBeside {
                try await call(route, "api", "desk", "send", body: JSONEncoder().encode(["text": words.text, "sender": "iPhone"]), key: action.id)
            } else {
                try await signal("voice_steer", words, to: words.actor_ids?.count == 1 ? words.actor_ids?.first : nil, action, over: route)
            }
        case .confirmDecision where isBeside:
            try await call(route, "rooms", action.roomID, "confirm", body: action.payloadJSON, key: action.id)
        case .confirmDecision:
            guard let answer = try? JSONDecoder().decode(Answer.self, from: action.payloadJSON) else { return }
            try await signal("confirm_decision", answer, to: answer.to_actor, action, over: route)
        case .attentionClaim:
            if isBeside { try await call(route, "api", "devices", "attention", body: action.payloadJSON, key: action.id) }
        case .spatialStroke, .pointPing:
            // Kept by an older version of the app. The room page draws and points now.
            break
        }
    }

    /// The room server hands on only what is in `payload`.
    private func signal<Payload: Encodable>(_ type: String, _ payload: Payload, to person: String?, _ action: SurfaceAction, over route: ReachabilityRoute) async throws {
        let data = try await call(route, "rooms", action.roomID, "signal", body: JSONEncoder().encode(Signal(type: type, to_actor: person, payload: payload)), key: action.id)
        if (try? JSONDecoder().decode(Heard.self, from: data))?.delivered == 0 { throw RoomTransportError.httpStatus(200, "Nobody is listening.") }
    }
    private struct Signal<Payload: Encodable>: Encodable { let type: String; let to_actor: String?; let payload: Payload }
    private struct Heard: Decodable { let delivered: Int? }

    /// One question to the room, answered or thrown. The token goes only in its header.
    @discardableResult
    private func call(_ route: ReachabilityRoute, _ path: String..., method: String? = nil, body: Data? = nil, key: String? = nil) async throws -> Data {
        var request = URLRequest(url: path.reduce(route.origin) { $0.appendingPathComponent($1) })
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let key { request.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        applyAuthHeader(to: &request)
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RoomTransportError.invalidEndpoint }
        if status == 410 { throw RoomTransportError.roomRevoked }
        struct Refusal: Decodable { let error: String }
        guard (200..<300).contains(status) else {
            throw RoomTransportError.httpStatus(status, (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "The room said no.")
        }
        return data
    }

    private func applyAuthHeader(to request: inout URLRequest) {
        if let bearerToken, !bearerToken.isEmpty { request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization") }
    }

    // MARK: Codes

    /// Makes a short code that lets a watch in (`POST /api/devices/watch-pair`).
    public func mintWatchPairCode(origin: URL? = nil) async throws -> WatchPairMintResult {
        try await pairCode(["action": "mint", "room_id": snapshot?.roomID ?? "default"], origin: origin, isKnown: true)
    }

    /// Trades a six-character code for a room's token.
    public func redeemWatchPairCode(_ code: String, origin: URL? = nil) async throws -> WatchPairRedeemResult {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return try await pairCode(["action": "redeem", "code": code, "device_id": deviceID], origin: origin, isKnown: false)
    }

    private func pairCode<Answer: Decodable>(_ body: [String: String], origin: URL?, isKnown: Bool) async throws -> Answer {
        guard let base = origin ?? activeRoute?.origin ?? routes.first?.origin else { throw RoomTransportError.invalidEndpoint }
        var request = URLRequest(url: base.appendingPathComponent("api/devices/watch-pair"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if isKnown { applyAuthHeader(to: &request) }
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RoomTransportError.invalidEndpoint }
        if status == 410 { throw RoomTransportError.roomRevoked }
        guard (200..<300).contains(status) else { throw RoomTransportError.httpStatus(status, "") }
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    // MARK: What the screens set

    public func setMicLive(_ live: Bool) {
        if isMicLive != live { isMicLive = live }
    }

    public func loadSnapshot(_ newSnapshot: RoomSnapshot) {
        snapshot = newSnapshot
        if newSnapshot.revoked { markRevoked() }
    }

    /// Made-up people in a made-up room, for an app started to be shown. Anywhere else it does nothing.
    public func loadInteractivePreview() {
        guard Self.isDemo else { return }
        let palette = hostConfig.darkTokens
        let people = [
            RoomPeer(id: "peer-human-gamma", displayName: "Ana", kind: .human, accentCSS: palette.warning.cssHex, presence: .speaking, permission: .host),
            RoomPeer(id: "peer-local-alpha", displayName: "Mira", kind: .ai, modelLabel: "local-weights", accentCSS: palette.info.cssHex, presence: .listening),
            RoomPeer(id: "peer-browser-beta", displayName: "Kit", kind: .ai, modelLabel: "custom-endpoint", accentCSS: palette.success.cssHex, presence: .thinking),
            RoomPeer(id: deviceID, displayName: "You", kind: .human, accentCSS: palette.portalGlow.cssHex, presence: .silent),
        ]
        snapshot = RoomSnapshot(
            roomID: "preview-room",
            title: "Shared Surface",
            wakeState: .awakeUnlocked,
            myPermission: .draw,
            peers: people,
            surfaces: [RoomSurfaceDescriptor(id: "surf-main", label: "Primary Display"), RoomSurfaceDescriptor(id: "surf-side", label: "Notes Window")],
            activeSurfaceID: "surf-main",
            attentionHolder: deviceID,
            attentionSeq: 1,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        catalogPeers = people
        phase = .connected
    }
}
