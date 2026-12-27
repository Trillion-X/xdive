import Foundation

/// The cursor lane's newest message per person and type: where their cursor is, or how their game stands. The lane may drop messages, so the newest position is sent when it
/// changes, and once more 250 ms after the last change: a cursor that stopped is left where it stopped on every screen.
struct RoomCursorLane {
    struct Slot: Equatable {
        var payload: String
        var changedAt: TimeInterval
        var needsSend: Bool
        var repeatDue: Bool
    }

    struct Whose: Hashable {
        var actor: String
        /// The type of the message. One type never throws another one away.
        var type: String
    }

    static let quiet: TimeInterval = 0.25
    private(set) var slots: [Whose: Slot] = [:]

    /// Something new from one person. Only the newest of its type is kept.
    mutating func record(actor: String, type: String = "", payload: String, now: TimeInterval) {
        slots[Whose(actor: actor, type: type)] = Slot(payload: payload, changedAt: now, needsSend: true, repeatDue: true)
    }

    /// Clears everything of a person when they leave.
    mutating func remove(actor: String) {
        slots = slots.filter { $0.key.actor != actor }
    }

    /// The payloads to send now: a changed position at once, and the last one again once the person has been quiet.
    mutating func due(now: TimeInterval) -> [String] {
        var out: [String] = []
        for (whose, var slot) in slots {
            if slot.needsSend {
                out.append(slot.payload)
                slot.needsSend = false
                slots[whose] = slot
            } else if slot.repeatDue, now - slot.changedAt >= Self.quiet {
                out.append(slot.payload)
                slots.removeValue(forKey: whose)
            }
        }
        return out
    }
}
