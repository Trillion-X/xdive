import Foundation

struct Selection: Sendable {
    let explicit: Bool
    let uid: String?
    let pinned: Bool
    let privateOutput: Bool

    init(_ body: [String: Any]) throws {
        explicit = body["target_uid"] != nil
        uid = body["target_uid"] as? String
        if let flag = body["user_pinned"] {
            guard CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID() else {
                throw Refusal(status: 400, why: "user_pinned must be a boolean")
            }
        }
        if let flag = body["private_output"], CFGetTypeID(flag as CFTypeRef) != CFBooleanGetTypeID() {
            throw Refusal(status: 400, why: "private_output must be a boolean")
        }
        privateOutput = body["private_output"] as? Bool ?? false
        pinned = body["user_pinned"] as? Bool ?? false
        guard (!explicit || body["target_uid"] is NSNull || uid?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false),
              !pinned || uid != nil else {
            throw Refusal(status: 400, why: "A pin requires an explicit nonempty target_uid")
        }
    }

    func conflicts(with sticky: String?) -> Bool {
        explicit && !pinned && sticky != nil && uid != sticky
    }
}

/// Count only completed audio slices. Timers used by the muted backend never certify rendering.
struct PlaybackReceipt {
    var expected = 0
    var rendered = 0
    /// Rendered while the device itself was muted or all the way down.
    var silenced = 0
    var route: [String: Any]?
    /// The device in somebody's ear, as far as macOS can tell, that this line has played on.
    var privateUID: String?
    var changed = false
    var interrupted: String?
    var error: String?
    let volume: Float
    var minVolume: Float

    init(volume: Float = 1) {
        self.volume = volume
        minVolume = volume
    }

    mutating func see(_ now: [String: Any]) {
        let uid = now["device_uid"] as? String
        if let route, route["device_uid"] as? String != uid { changed = true }
        if now["may_be_private"] as? Bool == true { privateUID = uid }
        route = now
    }

    mutating func hear(_ frames: Int) {
        rendered += frames
        if route?["system_muted"] as? Bool == true || (route?["system_volume"] as? NSNumber)?.floatValue == 0 { silenced += frames }
    }

    func data(voice: String, muted: Bool, target: String?) throws -> Data {
        let ratio = expected > 0 ? Double(rendered) / Double(expected) : 0
        let effective = (route?["system_volume"] as? NSNumber).map { $0.floatValue * minVolume }
        let reason: String
        if muted { reason = "backend_mute" }
        else if let error { reason = error }
        else if let interrupted { reason = interrupted }
        else if route?["alive"] as? Bool != true { reason = "output_unavailable" }
        else if route?["system_muted"] as? Bool == true { reason = "system_muted" }
        else if route?["system_muted"] as? Bool == nil { reason = "mute_state_unknown" }
        else if minVolume <= 0 { reason = "zero_volume" }
        else if effective == nil { reason = "volume_state_unknown" }
        else if (effective ?? 0) <= 0 { reason = "zero_volume" }
        else if ratio < 0.9 { reason = "partial_render" }
        else if Double(silenced) > 0.1 * Double(expected) { reason = "system_muted" }
        else { reason = "rendered" }
        let body: [String: Any] = [
            "voice": voice, "stopped": interrupted == "user_stop", "interrupted_by": interrupted as Any? ?? NSNull(),
            "error": error as Any? ?? NSNull(), "error_code": error as Any? ?? NSNull(),
            "expected_frames": expected, "rendered_frames": rendered, "silenced_frames": silenced, "rendered_ratio": ratio,
            "rendered_seconds": Double(rendered) / 24_000, "partial": rendered > 0 && (rendered < expected || error != nil),
            "route_changed_mid_utterance": changed, "request_volume": volume, "effective_volume": effective as Any? ?? NSNull(),
            "audible": reason == "rendered", "audible_reason": reason, "backend": muted ? "mute" : "coreaudio",
            "output_latency_ms": route?["output_latency_ms"] ?? NSNull(), "output_route": route as Any? ?? NSNull(),
            "target_uid": target as Any? ?? NSNull()
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }
}
