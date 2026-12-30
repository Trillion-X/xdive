import CoreGraphics
import Foundation

/// The shared screen or window, in screen points (the top-left corner and its size).
public struct SharedSurface: Equatable {
    public var surfaceID: String
    public var origin: CGPoint
    public var size: CGSize

    public init(surfaceID: String, origin: CGPoint, size: CGSize) {
        self.surfaceID = surfaceID
        self.origin = origin
        self.size = size
    }
}

/// Who made an item the overlay shows. The overlay says so when it shows the item; nothing is guessed from the id.
public enum ItemMadeBy: Equatable {
    case owner
    case friend
}

/// The last thing a cursor did (a word of `cursor.json`'s `moves`), and a new number for each.
public struct CursorDid: Equatable, Sendable {
    public let what: String
    public let run: Int

    /// nil unless `what` is 1 to 24 of a to z and "-", and `run` a whole number from 0 to 1,000,000,000.
    public init?(_ data: Any?) {
        guard let data = data as? [String: Any],
              let what = data["what"] as? String, (1...24).contains(what.unicodeScalars.count),
              what.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || $0 == "-" }),
              // JSON's `true` would pass for a 1.
              let number = data["run"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let run = number as? Int, (0...1_000_000_000).contains(run)
        else { return nil }
        self.what = what
        self.run = run
    }

    public var wire: [String: Any] { ["what": what, "run": run] }
}

/// What the overlay shows, in screen points. A cursor carries its name, colour and, for an AI, its state and
/// what it does (`say`): never a click's target label, a window's title or typed text.
public enum ShownItem: Equatable {
    case cursor(actorID: String, actorKind: String, at: CGPoint, name: String, colour: String, state: String?, say: String?, did: CursorDid? = nil)
    case cursorGone(actorID: String, actorKind: String)
    case stroke(itemID: String, actorID: String, actorKind: String, points: [CGPoint], colour: String?)
    case circle(itemID: String, actorID: String, actorKind: String, centre: CGPoint, radius: CGFloat, colour: String?)
    case box(itemID: String, actorID: String, actorKind: String, origin: CGPoint, size: CGSize, colour: String?)
    /// A sticker or a text drawing: its words go out, because the friends are meant to see them.
    case label(itemID: String, actorID: String, actorKind: String, at: CGPoint, text: String, colour: String?)
    case erase(itemID: String, actorID: String, actorKind: String, at: CGPoint)
    case clear(actorID: String, actorKind: String)
}

/// A friend's cursor as the service sends it to the app (`room.cursor.show`). `whose` is the friend the service
/// checked the connection of, never a value read from the message.
public struct RoomCursorFrame: Equatable {
    public var roomID: String
    public var whose: String
    public var id: String
    /// An AI's name from the message. nil for a person: the app takes the person's name from the room's peer list.
    public var name: String?
    public var isPerson: Bool
    public var colour: String
    public var tip: CGPoint
    public var state: String
    public var say: String
    /// nil as well when it is wrong: the cursor is shown without it.
    public var did: CursorDid?
    public var gone: Bool

    /// nil when a field is missing, has the wrong type, or is out of range.
    public init?(_ data: [String: Any]) {
        guard let roomID = data["room_id"] as? String, !roomID.isEmpty,
              let whose = data["whose"] as? String, !whose.isEmpty,
              let id = data["id"] as? String, !id.isEmpty,
              let isPerson = data["is_person"] as? Bool,
              let colour = data["colour"] as? String,
              colour.count == 7, colour.hasPrefix("#"),
              let tip = data["tip"] as? [String: Any],
              let x = tip["x"] as? Double, let y = tip["y"] as? Double, x.isFinite, y.isFinite,
              let state = data["state"] as? String,
              let say = data["say"] as? String
        else { return nil }
        self.roomID = roomID
        self.whose = whose
        self.id = id
        self.name = data["name"] as? String
        self.isPerson = isPerson
        self.colour = colour
        self.tip = CGPoint(x: x, y: y)
        self.state = state
        self.say = say
        self.did = CursorDid(data["did"])
        self.gone = (data["gone"] as? Bool) ?? false
    }
}

/// Turns what the owner's overlay shows on the shared screen into `room.item.local` data: the event the service
/// seals and sends to the friends. Plain inputs, so it runs with no UI.
///
/// Rules (room-messages.md):
/// - only what lies on the shared surface goes: an item whose anchor or any point is outside is not sent;
/// - a friend's own item is never sent, whatever its id;
/// - a cursor is sent as the caller hands it over: the experience chat's share already sends once a frame,
///   with the last place, so this does not throttle again;
/// - a cursor that leaves the shared surface is taken away once, so it never stays frozen at the edge;
/// - when the surface moves or changes size, cursors that stand still are sent again, because their place on it changed;
/// - with no share on, nothing is built or sent.
public final class RoomItemReporter {
    public typealias Send = ([String: Any]) -> Void

    private let roomID: String
    private let send: Send
    private var surface: SharedSurface?
    /// Each cursor as it was last reported, on the surface or not, and which of them the friends see now.
    private var cursors: [String: ShownItem] = [:]
    private var seen: Set<String> = []

    public init(roomID: String, send: @escaping Send) {
        self.roomID = roomID
        self.send = send
    }

    /// True while a share is on.
    public var isSharing: Bool { surface != nil }

    public func startSharing(_ shared: SharedSurface) {
        surface = shared
    }

    /// The shared window or display moved or changed size.
    public func surfaceMoved(to origin: CGPoint, size: CGSize) {
        guard var shared = surface, shared.origin != origin || shared.size != size else { return }
        shared.origin = origin
        shared.size = size
        surface = shared
        for cursor in cursors.values { report(cursor, madeBy: .owner) }
    }

    /// Stops the share: nothing is sent afterwards.
    public func stopSharing() {
        surface = nil
        cursors = [:]
        seen = []
    }

    /// Reports one item the overlay shows. Sends it at once when it lies on the shared surface.
    public func report(_ item: ShownItem, madeBy: ItemMadeBy) {
        guard let shared = surface, madeBy == .owner else { return }
        switch item {
        case let .cursor(actorID, actorKind, at, name, colour, state, say, did):
            cursors[actorID] = item
            guard let uv = normalized(at, shared) else {
                takeAway(actorID, actorKind, shared)
                return
            }
            seen.insert(actorID)
            var event = base(kind: "cursor", actorID: actorID, actorKind: actorKind, shared: shared)
            event["u"] = Double(uv.x)
            event["v"] = Double(uv.y)
            event["name"] = name
            event["color"] = colour
            if actorKind == "ai" {
                event["state"] = state ?? "idle"
                event["say"] = say ?? ""
            }
            if let did { event["did"] = did.wire }
            emit(event)

        case let .cursorGone(actorID, actorKind):
            cursors[actorID] = nil
            takeAway(actorID, actorKind, shared)

        case let .stroke(itemID, actorID, actorKind, points, colour):
            let uvs = points.compactMap { normalized($0, shared) }
            guard !points.isEmpty, uvs.count == points.count else { return }
            var event = base(kind: "stroke", actorID: actorID, actorKind: actorKind, shared: shared, itemID: itemID)
            event["points"] = uvs.map { ["u": Double($0.x), "v": Double($0.y)] }
            addColour(&event, colour)
            emit(event)

        case let .circle(itemID, actorID, actorKind, centre, radius, colour):
            guard let uv = normalized(centre, shared) else { return }
            var event = base(kind: "circle", actorID: actorID, actorKind: actorKind, shared: shared, itemID: itemID)
            event["u"] = Double(uv.x)
            event["v"] = Double(uv.y)
            event["radius_norm"] = Double(radius) / Double(max(1, min(shared.size.width, shared.size.height)))
            addColour(&event, colour)
            emit(event)

        case let .box(itemID, actorID, actorKind, origin, size, colour):
            guard let uv = normalized(origin, shared), let far = normalized(CGPoint(x: origin.x + size.width, y: origin.y + size.height), shared) else { return }
            var event = base(kind: "box", actorID: actorID, actorKind: actorKind, shared: shared, itemID: itemID)
            event["u"] = Double(uv.x)
            event["v"] = Double(uv.y)
            event["w_norm"] = Double(far.x - uv.x)
            event["h_norm"] = Double(far.y - uv.y)
            addColour(&event, colour)
            emit(event)

        case let .label(itemID, actorID, actorKind, at, text, colour):
            guard let uv = normalized(at, shared) else { return }
            var event = base(kind: "label", actorID: actorID, actorKind: actorKind, shared: shared, itemID: itemID)
            event["u"] = Double(uv.x)
            event["v"] = Double(uv.y)
            event["text"] = text
            addColour(&event, colour)
            emit(event)

        case let .erase(itemID, actorID, actorKind, at):
            // An erase always goes, wherever it was made, or the friends keep an item the owner no longer has.
            let uv = normalized(at, shared) ?? .zero
            var event = base(kind: "erase", actorID: actorID, actorKind: actorKind, shared: shared, itemID: itemID)
            event["u"] = Double(uv.x)
            event["v"] = Double(uv.y)
            emit(event)

        case let .clear(actorID, actorKind):
            emit(base(kind: "clear", actorID: actorID, actorKind: actorKind, shared: shared))
        }
    }

    /// Says once that a cursor the friends see is gone.
    private func takeAway(_ actorID: String, _ actorKind: String, _ shared: SharedSurface) {
        guard seen.remove(actorID) != nil else { return }
        var event = base(kind: "cursor", actorID: actorID, actorKind: actorKind, shared: shared)
        event["gone"] = true
        emit(event)
    }

    private func emit(_ event: [String: Any]) {
        send(["room_id": roomID, "origin": "owner", "event": event])
    }

    private func base(kind: String, actorID: String, actorKind: String, shared: SharedSurface, itemID: String? = nil) -> [String: Any] {
        var event: [String: Any] = [
            "kind": kind,
            "surface_id": shared.surfaceID,
            "actor_id": actorID,
            "actor_kind": actorKind,
        ]
        if let itemID { event["item_id"] = itemID }
        return event
    }

    private func addColour(_ event: inout [String: Any], _ colour: String?) {
        if let colour, !colour.isEmpty { event["color"] = colour }
    }

    /// Screen points to the shared surface's 0 to 1 coordinates; nil when the point lies outside it.
    private func normalized(_ p: CGPoint, _ shared: SharedSurface) -> CGPoint? {
        guard shared.size.width > 0, shared.size.height > 0 else { return nil }
        let u = (p.x - shared.origin.x) / shared.size.width
        let v = (p.y - shared.origin.y) / shared.size.height
        guard (0...1).contains(u), (0...1).contains(v) else { return nil }
        return CGPoint(x: u, y: v)
    }
}
