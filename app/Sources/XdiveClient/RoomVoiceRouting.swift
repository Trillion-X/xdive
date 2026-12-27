import Foundation

/// The service sends a complete projection for this actor. Recipients are outgoing only.
public struct RoomVoiceSnapshot: Decodable, Equatable, Sendable {
    public let revision: Int
    public let allowed, members, recipients: Set<String>

    public let ringing: Set<String>?

    static func parse(_ value: Any?, selfID: String) -> Self? {
        guard !selfID.isEmpty, let data = value as? [String: Any],
              let json = try? JSONSerialization.data(withJSONObject: data),
              let state = try? JSONDecoder().decode(Self.self, from: json),
              state.revision >= 0, !state.allowed.contains(""),
              (state.ringing ?? []).isSubset(of: state.allowed.subtracting(state.members)),
              state.members.isSubset(of: state.allowed),
              state.recipients.isSubset(of: state.members), !state.recipients.contains(selfID),
              state.recipients.isEmpty || state.members.contains(selfID) else { return nil }
        return state
    }
}

@MainActor protocol RoomVoiceTrack: AnyObject {
    var isEnabled: Bool { get set }
}

@MainActor protocol RoomVoiceLink: AnyObject {
    associatedtype Track: RoomVoiceTrack
    var remoteID: String { get }
    var voiceReady: Bool { get }
    func attachVoice(_ track: Track?) -> Bool
}

/// Consent belongs to one set of verified connections, never to a future connection of the same actor.
@MainActor final class RoomVoiceRouting<Link: RoomVoiceLink> {
    private(set) var snapshot: RoomVoiceSnapshot?
    private var localID = ""
    private var source: Link.Track?
    private var attached: [Link] = []
    var talking: Bool { source != nil }
    var joined: Bool { snapshot?.members.contains(localID) == true }

    func hears(_ link: Link) -> Bool {
        joined && link.voiceReady && snapshot?.members.contains(link.remoteID) == true
    }

    func receive(_ value: Any?, selfID: String, links: [Link]) {
        guard let next = RoomVoiceSnapshot.parse(value, selfID: selfID) else {
            disconnect(links: links)
            return
        }
        if let old = snapshot {
            if next.revision < old.revision { return }
            if next.revision == old.revision && next != old {
                disconnect(links: links)
                return
            }
            // Each update is a complete snapshot. A missed transition still invalidates a live press.
            if next.revision - old.revision > 1 { close(links: links) }
        }
        snapshot = next
        localID = selfID
        recheck(links: links)
    }

    func recheck(links: [Link]) {
        guard talking else { return }
        if snapshot?.recipients != Set(attached.map(\.remoteID)) ||
            !attached.allSatisfy({ old in old.voiceReady && links.contains(where: { $0 === old }) }) {
            close(links: links)
        }
    }

    /// The only path to an enabled source. Attach a disabled, fresh track to all selected
    /// connections and verify each sender before enabling the first sample.
    func open(links: [Link], make: () -> Link.Track) -> Bool {
        guard close(links: links), joined, let ids = snapshot?.recipients, !ids.isEmpty else { return false }
        let selected = links.filter { ids.contains($0.remoteID) }
        guard selected.count == ids.count, selected.allSatisfy(\.voiceReady) else { return false }
        let track = make()
        track.isEnabled = false
        attached = selected
        guard selected.allSatisfy({ $0.attachVoice(track) }), selected.allSatisfy(\.voiceReady) else {
            close(links: links)
            return false
        }
        source = track
        track.isEnabled = true
        return true
    }

    @discardableResult func close(links: [Link]) -> Bool {
        source?.isEnabled = false
        source = nil
        var detached = true
        let old = attached
        attached = []
        for link in old + links.filter({ next in !old.contains { $0 === next } }) {
            if !link.attachVoice(nil) { detached = false }
        }
        return detached
    }

    func disconnect(links: [Link]) {
        close(links: links)
        snapshot = nil
        localID = ""
    }
}
