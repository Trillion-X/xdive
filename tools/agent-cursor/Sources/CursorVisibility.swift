// Open-DATA N x N cursor visibility filter (zero closed enums!):
// Show/hide one actor, a group, a cursor kind (e.g. "gaze"), all, none, or time-windowed (`until`).
// Hidden actors (including hidden eye-gaze cursors) continue updating their live positions & state
// silently so turning visibility back ON immediately reveals them at their live coordinates (0 ms warm-up).
import Foundation

/// Open string-backed visibility mode (zero closed enum; accepts any DATA mode string).
struct VisibilityMode: RawRepresentable, Codable, Equatable, Hashable {
    let rawValue: String
    init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        self.init(rawValue: try single.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(rawValue)
    }

    static let all = VisibilityMode(rawValue: "all")
    static let none = VisibilityMode(rawValue: "none")
    static let only = VisibilityMode(rawValue: "only")
    static let hide = VisibilityMode(rawValue: "hide")
    static let show = VisibilityMode(rawValue: "show")
}

struct VisibilityPolicy: Equatable {
    var defaultVisible: Bool = true
    var onlyMode: Bool = false
    var allowedActors: Set<String> = []
    var allowedGroups: Set<String> = []
    var allowedKinds: Set<String> = []
    var hiddenActors: Set<String> = []
    var hiddenGroups: Set<String> = []
    var hiddenKinds: Set<String> = []

    static let showAll = VisibilityPolicy()

    mutating func apply(
        mode: VisibilityMode,
        actors: Set<String>,
        groups: Set<String>,
        cursorKinds: Set<String> = []
    ) {
        switch mode.rawValue {
        case "all":
            defaultVisible = true
            onlyMode = false
            allowedActors.removeAll()
            allowedGroups.removeAll()
            allowedKinds.removeAll()
            hiddenActors.removeAll()
            hiddenGroups.removeAll()
            hiddenKinds.removeAll()
        case "none":
            defaultVisible = false
            onlyMode = false
            allowedActors.removeAll()
            allowedGroups.removeAll()
            allowedKinds.removeAll()
            hiddenActors.removeAll()
            hiddenGroups.removeAll()
            hiddenKinds.removeAll()
        case "only":
            defaultVisible = false
            onlyMode = true
            allowedActors = actors
            allowedGroups = groups
            allowedKinds = cursorKinds
            hiddenActors.removeAll()
            hiddenGroups.removeAll()
            hiddenKinds.removeAll()
        case "hide":
            if actors.isEmpty && groups.isEmpty && cursorKinds.isEmpty {
                apply(mode: .none, actors: [], groups: [], cursorKinds: [])
            } else {
                hiddenActors.formUnion(actors)
                hiddenGroups.formUnion(groups)
                hiddenKinds.formUnion(cursorKinds)
                allowedActors.subtract(actors)
                allowedGroups.subtract(groups)
                allowedKinds.subtract(cursorKinds)
            }
        case "show":
            if actors.isEmpty && groups.isEmpty && cursorKinds.isEmpty {
                apply(mode: .all, actors: [], groups: [], cursorKinds: [])
            } else {
                hiddenActors.subtract(actors)
                hiddenGroups.subtract(groups)
                hiddenKinds.subtract(cursorKinds)
                if onlyMode || !defaultVisible {
                    allowedActors.formUnion(actors)
                    allowedGroups.formUnion(groups)
                    allowedKinds.formUnion(cursorKinds)
                }
            }
        default:
            // Unknown future mode strings leave policy intact safely (fail-soft, open DATA)
            break
        }
    }

    func isVisible(actor: String, groups: Set<String>, cursorKind: String? = nil) -> Bool {
        let kindHidden = cursorKind.map { hiddenKinds.contains($0) } ?? false
        let explicitlyHidden = hiddenActors.contains(actor) || !groups.isDisjoint(with: hiddenGroups) || kindHidden
        if explicitlyHidden {
            return false
        }
        if onlyMode || !defaultVisible {
            let kindAllowed = cursorKind.map { allowedKinds.contains($0) } ?? false
            return allowedActors.contains(actor) || !groups.isDisjoint(with: allowedGroups) || kindAllowed
        }
        return true
    }
}

final class VisibilityFilter {
    private struct TimedRule {
        let id: UUID
        let policy: VisibilityPolicy
        let until: TimeInterval
    }

    private var basePolicy: VisibilityPolicy = .showAll
    private var timedRules: [TimedRule] = []

    @discardableResult
    func update(
        mode: VisibilityMode,
        actors: [String]?,
        groups: [String]?,
        cursorKinds: [String]? = nil,
        until: TimeInterval?,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> TimeInterval? {
        pruneExpired(at: now)
        let actorSet = Set((actors ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let groupSet = Set((groups ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let kindSet = Set((cursorKinds ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })

        if let until {
            guard until > now else {
                return nextExpiration(at: now)
            }
            var snapshot: VisibilityPolicy
            switch mode.rawValue {
            case "all", "none", "only":
                snapshot = .showAll
            default:
                snapshot = effectivePolicy(at: now)
            }
            snapshot.apply(mode: mode, actors: actorSet, groups: groupSet, cursorKinds: kindSet)
            timedRules.append(TimedRule(id: UUID(), policy: snapshot, until: until))
            return nextExpiration(at: now)
        } else {
            timedRules.removeAll()
            basePolicy.apply(mode: mode, actors: actorSet, groups: groupSet, cursorKinds: kindSet)
            return nil
        }
    }

    @discardableResult
    func pruneExpired(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let before = timedRules.count
        timedRules.removeAll { $0.until <= now }
        return timedRules.count != before
    }

    func nextExpiration(at now: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval? {
        timedRules.map(\.until).filter { $0 > now }.min()
    }

    func effectivePolicy(at now: TimeInterval = Date().timeIntervalSince1970) -> VisibilityPolicy {
        if let active = timedRules.last(where: { $0.until > now }) {
            return active.policy
        }
        return basePolicy
    }

    func isVisible(
        actor: String,
        groups: Set<String>,
        cursorKind: String? = nil,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        effectivePolicy(at: now).isVisible(actor: actor, groups: groups, cursorKind: cursorKind)
    }
}
