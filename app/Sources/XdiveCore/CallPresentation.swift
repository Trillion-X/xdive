import Foundation

/// Complete replacements. Sequence includes activity and receipts, revision
/// changes only when a control or the current audience changes.
public struct CallPresentation: Equatable, Sendable {
    public private(set) var revision = 0
    public private(set) var sequence = -1
    public private(set) var room = ""
    public private(set) var here: [String] = []
    public private(set) var members: [String] = []
    public private(set) var recipients: [String] = []
    public private(set) var speakers: [String] = []
    public private(set) var activity: [String: String] = [:]
    public private(set) var lastDelivery: [String] = []
    public private(set) var held = false
    public private(set) var canUndo = false
    public private(set) var asking: String?
    public private(set) var pickup: String?
    public private(set) var automatic = false
    public private(set) var autoPickup = false
    public private(set) var messageFor: String?
    private var named: Set<String> = []
    private var ringing: Set<String> = []
    public private(set) var departed: [String] = []
    private var away: [String: String] = [:]
    public init() {}

    public struct Face: Equatable, Sendable {
        public let here, member, hears, named, ringing, left, speaking: Bool
        public let activity, backAt: String?
    }

    public func face(_ id: String) -> Face {
        Face(here: here.contains(id), member: members.contains(id), hears: recipients.contains(id),
             named: named.contains(id), ringing: ringing.contains(id), left: departed.contains(id),
             speaking: speakers.contains(id), activity: activity[id], backAt: away[id])
    }

    @discardableResult
    public mutating func receive(_ event: [String: Any]) -> Bool {
        guard let next = event["sequence"] as? Int, next > sequence,
              let change = event["revision"] as? Int, change >= revision,
              let space = event["room"] as? String,
              let admitted = event["members"] as? [String],
              let hearing = event["recipients"] as? [String] else { return false }
        func unique(_ ids: [String]) -> [String] {
            var seen = Set<String>()
            return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        }
        revision = change
        sequence = next
        room = space
        held = event["held"] as? Bool == true
        canUndo = event["can_undo"] as? Bool == true
        members = unique(admitted)
        here = unique((event["here"] as? [String] ?? []) + members)
        recipients = held ? [] : unique(hearing).filter(members.contains)
        speakers = held ? [] : unique(event["speakers"] as? [String] ?? []).filter(members.contains)
        activity = event["activity"] as? [String: String] ?? [:]
        lastDelivery = unique(event["last_delivery"] as? [String] ?? [])
        asking = event["asking"] as? String
        pickup = event["pickup"] as? String
        automatic = event["automatic"] as? Bool == true
        autoPickup = event["auto_pickup"] as? Bool == true
        messageFor = event["message_for"] as? String
        named = Set(event["named"] as? [String] ?? [])
        ringing = Set(event["ringing"] as? [String] ?? [])
        departed = unique(event["left"] as? [String] ?? [])
        away = event["away_until"] as? [String: String] ?? [:]
        return true
    }
}
