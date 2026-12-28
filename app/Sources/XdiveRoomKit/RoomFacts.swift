import Foundation

/// One event of a room, as the room server sends it (`GET /rooms/:id/events`).
struct RoomEvent: Equatable {
    let name: String
    let data: Data
}

/// Puts the stream's lines together: `event:` names what the next `data:` line holds. A line that starts with a colon only
/// keeps the connection open.
struct RoomEventReader {
    private var name = "message"

    mutating func take(line: String) -> RoomEvent? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        defer { name = "message" }
        return RoomEvent(name: name, data: Data(line.dropFirst(5).utf8))
    }
}

/// Something that just happened in the room, for whoever shows or plays it.
public enum RoomNews: Sendable, Equatable {
    case came(RoomPeer)
    case left(RoomPeer)
    /// What this person may do changed in the middle of the room.
    case mayNow(RoomPermission)
    case crossed(CursorHandoffEvent)
    case asked(ConfirmActionItem)
    /// Somebody answered what an AI asked.
    case settled(String)
    case ended(RoomEnd)
}

public enum RoomEnd: String, Sendable, Equatable {
    /// The host closed it, or its time was up.
    case closed
    /// The host took this person out.
    case removed
    /// The link opens nothing any more.
    case gone
}

/// What is true in one room now, kept from the room server's own events. It decides nothing about the network, so it can be
/// tried without one.
struct RoomFacts {
    /// This phone's own id in the room, from its token (or updated once the room page adopts a shared-link visitor id).
    private(set) var me: String?
    /// True when the link's token is a shared pass ("link") whose own visitor id comes from the room page's join.
    private let isSharedPass: Bool
    private let sharedParentID: String?
    private(set) var snapshot: RoomSnapshot
    /// Whose voice each of the room page's connections carries, by that connection's own short name (its ICE user name).
    private(set) var voices: [String: String] = [:]
    /// The room has said who is in it.
    private var isKnown = false

    /// This phone is in its own room from the start. The server never tells it that it came.
    init(roomID: String, token: String) {
        let claims = Claims.read(token)
        let shared = claims?.isSharedPass ?? false
        isSharedPass = shared
        sharedParentID = shared ? claims?.actor_id : nil
        me = claims?.actor_id
        snapshot = RoomSnapshot(
            roomID: roomID,
            wakeState: .offline,
            myPermission: claims?.permission ?? .view,
            peers: shared ? [] : (claims.map { [$0.peer] } ?? [])
        )
    }

    /// The room page joined a shared link and received this phone's real visitor id.
    mutating func useVisitorID(_ id: String) {
        guard !id.isEmpty, id != me else { return }
        let old = me
        me = id
        if let parent = sharedParentID {
            snapshot.peers.removeAll { $0.id == parent }
        }
        if let old, old != sharedParentID {
            snapshot.peers.removeAll { $0.id == old }
        }
        if let found = snapshot.peers.first(where: { $0.id == id }) {
            snapshot.myPermission = found.permission
        }
    }

    mutating func take(_ event: RoomEvent) -> [RoomNews] {
        let before = snapshot
        // A cursor that moves changes nothing here, so nobody draws anything again for it.
        defer { if snapshot != before { snapshot.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000) } }
        switch event.name {
        case "room.snapshot": return whole(event.data)
        case "peer.joined":
            if let peer = read(Joined.self, event.data)?.peer { return came(peer) }
        case "peer.left": return left(read(Named.self, event.data)?.actor_id)
        case "acl.updated":
            if let change = read(Access.self, event.data) { return access(change) }
        case "surface.published":
            guard let surface = read(Published.self, event.data)?.surface else { return [] }
            snapshot.surfaces = snapshot.surfaces.filter { $0.id != surface.id } + [surface]
            snapshot.activeSurfaceID = surface.id
        case "surface.removed":
            guard let id = read(Named.self, event.data)?.surface_id else { return [] }
            snapshot.surfaces.removeAll { $0.id == id }
            if snapshot.activeSurfaceID == id { snapshot.activeSurfaceID = snapshot.surfaces.first?.id }
        case "cursor_handoff": return read(CursorHandoffEvent.self, event.data).map { [.crossed($0)] } ?? []
        case "room.revoked": return [.ended(read(Revoked.self, event.data)?.reason == "removed_by_host" ? .removed : .closed)]
        case "webrtc.offer", "webrtc.answer":
            guard let line = read(Line.self, event.data), let name = line.sdp?.name else { return [] }
            voices[name] = line.from_actor
        case "room.signal.voice_state":
            guard let said = read(Voice.self, event.data), let index = index(of: said.from_actor) else { return [] }
            snapshot.peers[index].presence = said.payload.presence
        case "room.signal.confirm_request":
            if let ask = read(Asked.self, event.data) { return asked(ask) }
        case "room.signal.confirm_settled":
            guard let id = read(Settled.self, event.data)?.payload.action_id, snapshot.pendingConfirm?.id == id else { return [] }
            snapshot.pendingConfirm = nil
            return [.settled(id)]
        default: break
        }
        return []
    }

    // MARK: What each event changes

    /// Everything the room knows now, at the start and after each time the line was lost.
    private mutating func whole(_ data: Data) -> [RoomNews] {
        guard var now = read(RoomSnapshot.self, data) else { return [] }
        let before = snapshot, isFirst = !isKnown
        isKnown = true
        if let me, !(isSharedPass && me == sharedParentID), !now.peers.contains(where: { $0.id == me }) {
            now.peers += before.peers.filter { $0.id == me }
        }
        for index in now.peers.indices {
            // The room keeps no list of open microphones, so what was known stays.
            if let known = before.peers.first(where: { $0.id == now.peers[index].id }) { now.peers[index].presence = known.presence }
        }
        now.myPermission = now.peers.first { $0.id == me }?.permission ?? before.myPermission
        now.pendingConfirm = before.pendingConfirm.flatMap { ask in now.peers.contains { $0.id == ask.actorID } ? ask : nil }
        snapshot = now
        settleHost()
        // Whoever was here before this phone is no news.
        if isFirst { return [] }
        let old = Set(before.peers.map(\.id)), new = Set(now.peers.map(\.id))
        return now.peers.filter { !old.contains($0.id) && $0.id != me }.map(RoomNews.came)
            + before.peers.filter { !new.contains($0.id) && $0.id != me }.map(RoomNews.left)
            + (now.myPermission == before.myPermission ? [] : [.mayNow(now.myPermission)])
    }

    private mutating func came(_ peer: RoomPeer) -> [RoomNews] {
        defer { settleHost() }
        if let index = index(of: peer.id) {
            var peer = peer
            peer.presence = snapshot.peers[index].presence
            snapshot.peers[index] = peer
            return []
        }
        snapshot.peers.append(peer)
        if peer.id == me { snapshot.myPermission = peer.permission; return [] }
        return [.came(peer)]
    }

    private mutating func left(_ id: String?) -> [RoomNews] {
        guard let id, id != me, let index = index(of: id) else { return [] }
        let peer = snapshot.peers.remove(at: index)
        voices = voices.filter { $0.value != id }
        if snapshot.pendingConfirm?.actorID == id { snapshot.pendingConfirm = nil }
        settleHost()
        return [.left(peer)]
    }

    private mutating func access(_ change: Access) -> [RoomNews] {
        if change.revoked == true { return left(change.actor_id) }
        guard let word = change.acl_mode, let index = index(of: change.actor_id) else { return [] }
        // The host stays the host, whatever else is written about them.
        if snapshot.peers[index].permission != .host { snapshot.peers[index].permission = RoomPermission(word: word) }
        guard change.actor_id == me, snapshot.myPermission != snapshot.peers[index].permission else { return [] }
        snapshot.myPermission = snapshot.peers[index].permission
        return [.mayNow(snapshot.myPermission)]
    }

    /// Who asks is the person the server names, never a name in the message.
    private mutating func asked(_ ask: Asked) -> [RoomNews] {
        guard let peer = snapshot.peers.first(where: { $0.id == ask.from_actor }), !ask.payload.summary.isEmpty else { return [] }
        let item = ConfirmActionItem(id: ask.payload.id, actorID: peer.id, actorLabel: peer.displayName, summary: ask.payload.summary, risk: ask.payload.risk ?? "low")
        snapshot.pendingConfirm = item
        return [.asked(item)]
    }

    mutating func answered(_ id: String) {
        if snapshot.pendingConfirm?.id == id { snapshot.pendingConfirm = nil }
    }

    /// The room is called by its host, and it is awake while they are in it.
    private mutating func settleHost() {
        let host = snapshot.peers.first { $0.permission == .host }
        snapshot.title = host?.displayName ?? snapshot.title
        snapshot.wakeState = host == nil ? .offline : .awakeUnlocked
    }

    private func index(of id: String?) -> Int? { snapshot.peers.firstIndex { $0.id == id } }
    private func read<Row: Decodable>(_ row: Row.Type, _ data: Data) -> Row? { try? JSONDecoder().decode(row, from: data) }

    // MARK: The server's own words

    /// What the room's token says about its holder. The server checks the token; the phone only reads who it is for.
    struct Claims: Decodable {
        let actor_id: String
        let actor_kind: String?
        let display_name: String?
        let acl_mode: String?
        let is_host: Bool?
        let shared: Bool?
        let via_actor: String?
        var isSharedPass: Bool {
            if is_host == true || via_actor != nil { return false }
            return shared ?? (actor_id == "link")
        }
        var permission: RoomPermission { is_host == true ? .host : RoomPermission(word: acl_mode) }
        var peer: RoomPeer { RoomPeer(id: actor_id, displayName: display_name ?? actor_id, kind: actor_kind.map(PeerKind.init(rawValue:)) ?? .human, permission: permission) }

        static func read(_ token: String) -> Claims? {
            let parts = token.split(separator: ".")
            guard parts.count == 3, let body = RoomFragmentLink.base64URLDecode(String(parts[1])) else { return nil }
            return try? JSONDecoder().decode(Claims.self, from: body)
        }
    }

    private struct Joined: Decodable { let peer: RoomPeer }
    private struct Named: Decodable { let actor_id: String?; let surface_id: String? }
    private struct Access: Decodable { let actor_id: String; let acl_mode: String?; let revoked: Bool? }
    private struct Published: Decodable { let surface: RoomSurfaceDescriptor }
    private struct Revoked: Decodable { let reason: String? }
    private struct Voice: Decodable {
        struct State: Decodable { let presence: PeerPresenceState }
        let from_actor: String
        let payload: State
    }
    private struct Asked: Decodable {
        struct Item: Decodable { let id: String; let summary: String; let risk: String? }
        let from_actor: String
        let payload: Item
    }
    private struct Settled: Decodable {
        struct Item: Decodable { let action_id: String }
        let payload: Item
    }
    private struct Line: Decodable {
        struct Description: Decodable {
            let sdp: String?
            var name: String? {
                sdp?.split(whereSeparator: \.isNewline).first { $0.hasPrefix("a=ice-ufrag:") }.map { String($0.dropFirst(12)) }
            }
        }
        let from_actor: String
        let sdp: Description?
    }
}
