import Foundation

/// Per-app notes (public issue #143): instructions the model follows in one
/// app only. xdive-service keeps them; Settings > "What AIs see and know" lists, adds and removes
/// them through `/api/app-notes`.
public enum AppNotes {
    /// What `/api/app-notes` answers: the outcome, the app name the notes are
    /// stored under, every app's notes, and whether notes are sent at all.
    public struct Answer: Decodable, Equatable, Sendable {
        public var ok: Bool
        public var error: String?
        public var app: String?
        public var apps: [String: [String]]
        public var enabled: Bool

        public init(ok: Bool, error: String?, app: String?, apps: [String: [String]], enabled: Bool) {
            self.ok = ok
            self.error = error
            self.app = app
            self.apps = apps
            self.enabled = enabled
        }

        /// App names in the order Settings shows them.
        public var appNames: [String] {
            apps.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    /// The apps Settings offers: the names of the running apps exactly as
    /// macOS reports them, which is also the name the client reports as the
    /// front app, so a note matches. They are localized ("Courrier" for Mail
    /// on a French Mac); nothing here is a hard-coded English name. xdive
    /// itself is left out, each name comes once, sorted.
    public static func choices(running: [String?], own: String?) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for app in running {
            guard let name = app?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  name != own, seen.insert(name.lowercased()).inserted else { continue }
            out.append(name)
        }
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
