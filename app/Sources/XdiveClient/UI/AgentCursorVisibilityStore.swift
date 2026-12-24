import Combine
import Foundation
import XdiveCore

/// Data-persisted global (`Show All / Hide All`) and per-agent (`eye` / `eye.slash`)
/// multiplayer cursor visibility store backed by `UserDefaults`.
/// Shared cleanly across `BuddyModel` / `OverlayRootView`, `ActorHoverGlanceCard`, and `PopoverView`.
public final class AgentCursorVisibilityStore: ObservableObject {
    public static let shared = AgentCursorVisibilityStore()
    public static let showAllKey = "xdive.agentCursors.showAll.v1"
    public static let hiddenActorIDsKey = "xdive.agentCursors.hiddenActorIDs.v1"

    private let defaults: UserDefaults
    @Published public var showAllCursors: Bool
    @Published public private(set) var hiddenActorIDs: Set<String>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.showAllKey) != nil {
            self.showAllCursors = defaults.bool(forKey: Self.showAllKey)
        } else {
            self.showAllCursors = true
        }
        let savedHidden = defaults.stringArray(forKey: Self.hiddenActorIDsKey) ?? []
        self.hiddenActorIDs = Set(savedHidden.map { Self.normalizedKey(for: $0) }.filter { !$0.isEmpty })
    }

    public static func normalizedKey(for actorID: String) -> String {
        actorID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// True when this individual actor's cursor has been explicitly hidden via its per-agent toggle.
    public func isActorHidden(_ actorID: String) -> Bool {
        hiddenActorIDs.contains(Self.normalizedKey(for: actorID))
    }

    /// True when this actor's on-screen cursor should be rendered (both global toggle ON and actor not individually hidden).
    public func isCursorVisible(for actorID: String) -> Bool {
        showAllCursors && !isActorHidden(actorID)
    }

    public func setShowAllCursors(_ show: Bool) {
        if showAllCursors != show {
            showAllCursors = show
        }
        defaults.set(show, forKey: Self.showAllKey)
    }

    public func toggleShowAllCursors() {
        setShowAllCursors(!showAllCursors)
    }

    public func setCursorVisible(_ visible: Bool, for actorID: String) {
        let key = Self.normalizedKey(for: actorID)
        guard !key.isEmpty else { return }
        var next = hiddenActorIDs
        if visible {
            next.remove(key)
        } else {
            next.insert(key)
        }
        if next != hiddenActorIDs {
            hiddenActorIDs = next
        }
        defaults.set(Array(next).sorted(), forKey: Self.hiddenActorIDsKey)
    }

    public func toggleCursorVisibility(for actorID: String) {
        let currentlyHidden = isActorHidden(actorID)
        setCursorVisible(currentlyHidden, for: actorID)
    }

    public func visibleActors(from actors: [ActorSeen]) -> [ActorSeen] {
        guard showAllCursors else { return [] }
        return actors.filter { !isActorHidden($0.id) }
    }
}
