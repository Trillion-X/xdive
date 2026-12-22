import Foundation

/// Per-destination delivery state for `[All]` / multi-target broadcast sends
/// (used by both `xdive` multi-actor steering and `stream-operator-cockpit` multi-platform chat).
public enum TargetDeliveryStatus: String, Codable, Equatable, Sendable {
    case delivered
    case needsAuth = "needs_auth"
    case offline
    case failed
    case recordedLocally = "recorded_locally"
}

public struct TargetDeliveryEntry: Codable, Equatable, Sendable {
    public let targetId: String
    public let label: String
    public let status: TargetDeliveryStatus
    public let reason: String?

    public init(targetId: String, label: String, status: TargetDeliveryStatus, reason: String? = nil) {
        self.targetId = targetId
        self.label = label
        self.status = status
        self.reason = reason
    }
}

/// Honest multi-target broadcast delivery receipt contract:
/// - Never falsely claims "Sent to All" when any selected target failed or lacked auth.
/// - Never stamps `targets[0]` (e.g. `"youtube"`) onto an `"all"` broadcast echo.
public struct MultiTargetDeliveryReceipt: Codable, Equatable, Sendable {
    public let requestedTarget: String
    public let deliveries: [TargetDeliveryEntry]

    public init(requestedTarget: String, deliveries: [TargetDeliveryEntry]) {
        let trimmed = requestedTarget.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.requestedTarget = trimmed.isEmpty ? "all" : trimmed
        self.deliveries = deliveries
    }

    public var deliveredLabels: [String] {
        deliveries.filter { $0.status == .delivered }.map(\.label)
    }

    public var undeliveredEntries: [TargetDeliveryEntry] {
        deliveries.filter { $0.status != .delivered }
    }

    public var anyDelivered: Bool { !deliveredLabels.isEmpty }
    public var allSucceeded: Bool { !deliveries.isEmpty && undeliveredEntries.isEmpty }

    /// Canonical echo target ID for chat/message logs: `"all"` when broadcast to all, never `targets[0]`.
    public var echoTargetId: String {
        requestedTarget == "all" ? "all" : requestedTarget
    }

    public func honestSummary(missingActionHint: String = "unavailable") -> String {
        let sent = deliveredLabels
        let missing = undeliveredEntries.map(\.label)
        if sent.isEmpty {
            if missing.isEmpty { return "Saved locally" }
            return "Saved locally · \(missing.joined(separator: ", ")) \(missingActionHint)"
        }
        if missing.isEmpty {
            return "Sent to \(sent.joined(separator: ", "))"
        }
        return "Sent to \(sent.joined(separator: ", ")) · \(missing.joined(separator: ", ")) \(missingActionHint)"
    }
}
