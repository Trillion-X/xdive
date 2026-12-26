import Combine
import CoreGraphics
import Foundation
import XdiveCore

/// What you chose for the cursors on your screen: for everybody, for a group, for one program's AIs, or for one of them. The
/// most exact choice wins, one thing at a time, so "everybody big" and "Juno only a face" go together. Something that ends
/// again (a moment, a schedule, a menu you move over) lays its choices on top and lifts them off.
public final class CursorSettings: ObservableObject {
    public static let shared = CursorSettings()

    public enum Show: String, Codable, Sendable, CaseIterable { case all, needsMe = "needs-me", none }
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
        /// Whether what they put on the screen shows: marks, lines, stickers, notes.
        public var things: Bool?

        public init(show: Show? = nil, parts: Set<Part>? = nil, size: Double? = nil, place: CGPoint? = nil, moves: [String: String]? = nil,
                    things: Bool? = nil) {
            self.show = show
            self.parts = parts
            self.size = size
            self.place = place
            self.moves = moves
            self.things = things
        }

        /// Everything `next` says, on top of this.
        mutating func take(_ next: Choice) {
            (show, parts, size, place) = (next.show ?? show, next.parts ?? parts, next.size ?? size, next.place ?? place)
            things = next.things ?? things
            moves = (moves ?? [:]).merging(next.moves ?? [:]) { $1 }.nonEmpty
        }

        /// What this says of the things `other` says something about, and the rest.
        func split(by other: Choice) -> (same: Choice, rest: Choice) {
            var same = Choice(), rest = self
            if other.show != nil { (same.show, rest.show) = (show, nil) }
            if other.parts != nil { (same.parts, rest.parts) = (parts, nil) }
            if other.size != nil { (same.size, rest.size) = (size, nil) }
            if other.place != nil { (same.place, rest.place) = (place, nil) }
            if other.things != nil { (same.things, rest.things) = (things, nil) }
            same.moves = moves?.filter { other.moves?[$0.key] != nil }.nonEmpty
            rest.moves = moves?.filter { other.moves?[$0.key] == nil }.nonEmpty
            return (same, rest)
        }
    }

    public static let everybody = "all"
    public static func app(_ name: String) -> String { key("app:" + name) }
    public static func group(_ id: String) -> String { key("group:" + id) }
    /// Whether a key means everybody, a program or a group, not one of them.
    static func isMany(_ key: String) -> Bool { key == everybody || key.hasPrefix("app:") || key.hasPrefix("group:") }
    public static func key(_ who: String) -> String { who.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Yours, by who they are for. Kept.
    @Published public private(set) var choices: [String: Choice]
    /// On top of yours, the newest last. Never kept.
    @Published private var laid: [(by: String, choices: [String: Choice])] = []
    /// The colour everybody's cursor had last, by their name. Kept.
    var colours: [String: String] { didSet { defaults.set(colours, forKey: Self.worn) } }
    private let defaults: UserDefaults
    private static let kept = "xdive.cursors.v1", worn = "xdive.cursors.colours"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        colours = defaults.dictionary(forKey: Self.worn) as? [String: String] ?? [:]
        choices = defaults.data(forKey: Self.kept).flatMap { try? JSONDecoder().decode([String: Choice].self, from: $0) } ?? Self.fromBefore(defaults)
    }

    // MARK: Asking

    /// Everything that counts for somebody now. `who` is all they go by, the most exact first.
    public func now(for who: [String], usual: Choice = Choice()) -> Choice {
        ([choices] + laid.map(\.choices)).reduce(into: usual) { now, layer in
            for one in who.reversed() { if let choice = layer[one] { now.take(choice) } }
        }
    }

    public func value<Value>(_ what: KeyPath<Choice, Value?>, for who: some Sequence<String>) -> Value? { now(for: Array(who))[keyPath: what] }
    public func motion(for what: String, who: [String]) -> String? { now(for: who).moves?[what] }

    // MARK: Changing

    public func change(_ who: String, _ edit: (inout Choice) -> Void) {
        var next = choices, choice = next[Self.key(who)] ?? Choice()
        edit(&choice)
        next[Self.key(who)] = choice == Choice() ? nil : choice
        keep(next)
    }

    /// Chooses all of this for these, and nothing any more for what `forget` says something about. Said about everybody, it counts
    /// for those too who had their own. `others` stay as they are now.
    public func choose(_ choice: Choice, forget: Choice = Choice(), for who: [String], but others: [String: Choice] = [:]) {
        var next = choices, about = forget
        about.take(choice)
        for key in who.map(Self.key) {
            for one in key == Self.everybody ? Array(next.keys) : [key] { next[one] = next[one]?.split(by: about).rest }
            next[key, default: Choice()].take(choice)
        }
        for (key, now) in others { next[key, default: Choice()].take(now.split(by: about).same) }
        keep(next.filter { $0.value != Choice() })
    }

    /// All of yours at once, as they were before.
    public func keep(_ next: [String: Choice]) {
        guard next != choices else { return }
        choices = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.kept)
    }

    /// What was chosen under the id of a connection goes to the AI that has it, and is kept for good there. When a connection's
    /// program has ended nobody goes by its id again, so what is under it goes too.
    func follow(_ actors: [ActorSeen]) {
        guard choices.keys.contains(where: ActiveActors.isInternalTransportID) else { return }
        var next = choices
        for actor in actors where Self.key(actor.id) != Self.key(actor.lastingKey) {
            guard var choice = next.removeValue(forKey: Self.key(actor.id)) else { continue }
            choice.take(next[Self.key(actor.lastingKey)] ?? Choice())
            next[Self.key(actor.lastingKey)] = choice
        }
        keep(next.filter { !Self.isOver($0.key) })
    }

    private static func isOver(_ key: String) -> Bool {
        guard ActiveActors.isInternalTransportID(key), let pid = key.split(separator: "_").last.flatMap({ Int32($0) }), pid > 0 else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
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
        let next = Dictionary(choices.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: { _, last in last })
        guard let at = laid.firstIndex(where: { $0.by == by }) else { return laid.append((by, next)) }
        if laid[at].choices != next { laid[at].choices = next }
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

extension Collection {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
