import Foundation

/// The cursor lane's newest position per person. The lane may drop messages, so the newest position is sent when it
/// changes, and once more 250 ms after the last change: a cursor that stopped is left where it stopped on every screen.
struct RoomCursorLane {
    struct Slot: Equatable {
        var payload: String
        var changedAt: TimeInterval
        var needsSend: Bool
        var repeatDue: Bool
    }

    static let quiet: TimeInterval = 0.25
    private(set) var slots: [String: Slot] = [:]

    /// A new position for one person. Only the newest is kept.
    mutating func record(actor: String, payload: String, now: TimeInterval) {
        slots[actor] = Slot(payload: payload, changedAt: now, needsSend: true, repeatDue: true)
    }

    /// The payloads to send now: a changed position at once, and the last one again once the person has been quiet.
    mutating func due(now: TimeInterval) -> [String] {
        var out: [String] = []
        for (actor, var slot) in slots {
            if slot.needsSend {
                out.append(slot.payload)
                slot.needsSend = false
            } else if slot.repeatDue, now - slot.changedAt >= Self.quiet {
                out.append(slot.payload)
                slot.repeatDue = false
            }
            slots[actor] = slot
        }
        return out
    }
}
