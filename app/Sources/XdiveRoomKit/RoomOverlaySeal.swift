import Foundation
import XdiveCore

/// Turns this app's ink and pings into the overlay events `show/viewer.js` reads
/// (`applyStandardOverlayToBridge`), and seals them for a room with a key.
/// The page reads: `kind`, `actor_id`, `item_id`, `surface_id`, `color`, `points` as `{u, v}`, and for a
/// cursor `u` and `v`. Stroke width is not sent: the page uses its own default.
/// A ping has no kind of its own in the page, so it is sent as a cursor at its point.
public enum RoomOverlaySeal {
    public static func strokeEvent(_ stroke: SpatialStroke, actorID: String) -> [String: Any] {
        var event: [String: Any] = [
            "kind": "stroke",
            "actor_id": actorID,
            "item_id": stroke.id,
            "points": stroke.points.map { ["u": $0.x, "v": $0.y] },
        ]
        if let surfaceID = stroke.surfaceID { event["surface_id"] = surfaceID }
        if let color = stroke.colorCSS { event["color"] = color }
        return event
    }

    public static func pingEvent(_ ping: PointPing, actorID: String) -> [String: Any] {
        var event: [String: Any] = [
            "kind": "cursor",
            "actor_id": actorID,
            "u": ping.point.x,
            "v": ping.point.y,
        ]
        if let surfaceID = ping.surfaceID { event["surface_id"] = surfaceID }
        return event
    }

    /// The body for `POST /rooms/:id/draw`: the event sealed in an envelope, with the same outer fields the page sends.
    public static func sealedBody(event: [String: Any], surfaceID: String, actorID: String, keyData: Data, roomID: String, seq: Int) throws -> Data {
        let plaintext = try JSONSerialization.data(withJSONObject: ["type": "overlay.event", "event": event], options: [.sortedKeys])
        let envelope = try RoomDataSeal.seal(
            plaintext,
            keyData: keyData,
            roomID: roomID,
            surfaceID: surfaceID,
            actorID: actorID,
            seq: seq
        )
        let envelopeObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope))
        return try JSONSerialization.data(withJSONObject: [
            "surface_id": surfaceID,
            "kind": "sl_event",
            "e2ee_envelope": envelopeObject,
        ])
    }

    /// The actor id a bearer token names (the payload segment of the capability token, `actor_id`).
    public static func actorID(fromBearerToken token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var text = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder > 0 { text.append(String(repeating: "=", count: 4 - remainder)) }
        guard let data = Data(base64Encoded: text),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actor = claims["actor_id"] as? String, !actor.isEmpty else {
            return nil
        }
        return actor
    }
}
