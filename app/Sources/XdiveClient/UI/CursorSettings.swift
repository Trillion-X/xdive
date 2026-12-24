import Combine
import CoreGraphics
import Foundation

/// What you chose for the cursors on your screen: for everybody, for a group, for one program's AIs, or for one of them. The
/// most exact choice wins, one thing at a time, so "everybody big" and "Juno only a face" go together. Something that ends
/// again (a moment, a schedule, a menu you move over) lays its choices on top and lifts them off.
public final class CursorSettings: ObservableObject {
    public static let shared = CursorSettings()

    public enum Show: String, Codable, Sendable { case all, needsMe = "needs-me", none }
    /// What of a cursor is there. `news`: its card opens when it does something new. `words`: its card is always open.
    /// `past`: the last things it did are there as well.
    public enum Part: String, Codable, Sendable, CaseIterable { case arrow, face, name, news, words, past }

    /// Nil: not chosen here.
    public struct Choice: Codable, Equatable, Sendable {
        public var show: Show?
        public var parts: Set<Part>?
        /// How many times as big as usual.
        public var size: Double?
        /// Where you put it, in the points all screens share.
        public var place: CGPoint?
        /// The motion it makes when something happens, by the word for that (`moves` in `cursor.json`). `none`: it holds still.
        public var moves: [String: String]?

        public init(show: Show? = nil, parts: Set<Part>? = nil, size: Double? = nil, place: CGPoint? = nil, moves: [String: String]? = nil) {
            self.show = show
            self.parts = parts
            self.size = size
            self.place = place
            self.moves = moves
        }
    }

    public static let everybody = "all"
    public static func app(_ name: String) -> String { key("app:" + name) }
    public static func group(_ id: String) -> String { key("group:" + id) }
    public static func key(_ who: String) -> String { who.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Yours, by who they are for. Kept.
    @Published public private(set) var choices: [String: Choice]
    /// On top of yours, the newest last. Never kept.
    @Published private var laid: [(by: String, choices: [String: Choice])] = []
    private let defaults: UserDefaults
    private static let kept = "xdive.cursors.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        choices = defaults.data(forKey: Self.kept).flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? Self.fromBefore(defaults)
    }

    // MARK: Asking

    /// `who` is everything they go by, the most exact first.
    public func value<Value>(_ what: KeyPath<Choice, Value?>, for who: [String]) -> Value? {
        for choices in laid.reversed().map(\.choices) + [choices] {
            for one in who { if let value = choices[one]?[keyPath: what] { return value } }
        }
        return nil
    }

    public func motion(for what: String, who: [String]) -> String? {
        value(\.moves?[what], for: who)
    }

    // MARK: Changing

    public func change(_ who: String, _ edit: (inout Choice) -> Void) {
        var next = choices, choice = next[Self.key(who)] ?? Choice()
        edit(&choice)
        next[Self.key(who)] = choice == Choice() ? nil : choice
        keep(next)
    }

    /// All of yours at once: what they were before, or what somebody asked for.
    public func keep(_ next: [String: Choice]) {
        guard next != choices else { return }
        choices = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.kept)
    }

    /// Nobody but these is hidden or shown any more. Everything else you chose stays.
    public func show(_ next: [String: Show]) {
        var all = choices
        for who in Set(all.keys).union(next.keys.map(Self.key)) {
            var choice = all[who] ?? Choice()
            choice.show = next.first { Self.key($0.key) == who }?.value
            all[who] = choice == Choice() ? nil : choice
        }
        keep(all)
    }

    public func lay(_ choices: [String: Choice], by: String) {
        let next = (by, Dictionary(choices.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: { _, last in last }))
        if let at = laid.firstIndex(where: { $0.by == by }) { laid[at] = next } else { laid.append(next) }
    }

    public func lift(_ by: String) {
        if laid.contains(where: { $0.by == by }) { laid.removeAll { $0.by == by } }
    }

    // MARK: Everybody, or one, as a switch

    public var showsEverybody: Bool { value(\.show, for: [Self.everybody]) ?? .all != .none }
    public func toggleEverybody() { show(showsEverybody ? [Self.everybody: .none] : [:]) }

    public func isShown(_ id: String) -> Bool { value(\.show, for: [Self.key(id), Self.everybody]) ?? .all != .none }
    public func toggle(_ id: String) {
        let hide = isShown(id)
        change(id) { $0.show = hide ? Show.none : showsEverybody ? nil : .all }
    }

    /// What was chosen before there was more to choose than who is hidden.
    private static func fromBefore(_ defaults: UserDefaults) -> [String: Choice] {
        let (all, some) = ("xdive.agentCursors.showAll.v1", "xdive.agentCursors.hiddenActorIDs.v1")
        var choices = Dictionary((defaults.stringArray(forKey: some) ?? []).map { (key($0), Choice(show: Show.none)) }, uniquingKeysWith: { first, _ in first })
        if defaults.object(forKey: all) != nil, !defaults.bool(forKey: all) { choices[everybody] = Choice(show: Show.none) }
        return choices
    }
}
