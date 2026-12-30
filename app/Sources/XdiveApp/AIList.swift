import Foundation
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// One row of the person's list of AIs: an AI, or a group they made.
struct ListRow: Identifiable, Equatable {
    /// An AI's first tile goes by its key. Each extra tile has its own id.
    var id: String
    let isGroup: Bool
    var parent: String?
    var name: String?
    var says: String?
    var colour: String?
    var icon: String?
    var isPinned = false
    /// No new AI goes in by itself.
    var isClosed = false
    /// An AI with the helpers it started: they stand together by themselves, until the person puts one somewhere else.
    var starter: String?
    /// Only extra tiles need a separate AI key. A promoted tile keeps its service id.
    var also: String?
    var serviceID: String?
    var key: String { also ?? id }
}

/// The person's order: rows as they read, what is in a group right after it, pinned ones first. The service keeps the truth
/// (`lists.rs`). This does the same at once, so nobody waits for an answer.
struct AIArrangement: Equatable {
    private(set) var rows: [ListRow] = []

    /// Should two rows say they are the same one, the first counts.
    init(_ rows: [ListRow] = []) {
        var seen = Set<String>()
        self.rows = rows.filter { seen.insert($0.id).inserted }
    }

    func row(_ id: String) -> ListRow? { rows.first { $0.id == id } }

    /// Whoever is there and has no place yet comes last, in the order the screen has them.
    func seating(_ ais: [String]) -> AIArrangement {
        let known = Set(rows.map(\.id))
        return AIArrangement(rows + ais.filter { !known.contains($0) }.map { ListRow(id: $0, isGroup: false) })
    }

    func siblings(of parent: String?) -> [String] { rows.filter { $0.parent == parent }.map(\.id) }

    /// The groups this one is in, the nearest first.
    func above(_ id: String) -> [String] {
        var out: [String] = []
        var at = row(id)?.parent
        while let parent = at, !out.contains(parent) {
            out.append(parent)
            at = row(parent)?.parent
        }
        return out
    }

    /// Everything in it, however deep.
    func inside(_ id: String) -> [ListRow] {
        guard let start = rows.firstIndex(where: { $0.id == id }) else { return [] }
        var groups: Set<String> = [id]
        return Array(rows[(start + 1)...].prefix { row in
            guard let parent = row.parent, groups.contains(parent) else { return false }
            groups.insert(row.id)
            return true
        })
    }

    mutating func change(_ ids: [String], _ how: (inout ListRow) -> Void) {
        for index in rows.indices where ids.contains(rows[index].id) { how(&rows[index]) }
        read(under: under)
    }

    /// Puts them there, in this order. Next to a pinned one they are pinned, anywhere else they aren't.
    mutating func move(_ ids: [String], to spot: ReorderSpot<String>) {
        let moved = topmost(ids)
        let place: (parent: String?, isPinned: Bool, before: String?)
        switch spot {
        case .before(let id), .after(let id), .onto(let id):
            guard let anchor = row(id), !moved.contains(id) else { return }
            let others = siblings(of: anchor.parent).filter { !moved.contains($0) }
            let next = others.firstIndex(of: id).map { $0 + 1 }.flatMap { others.indices.contains($0) ? others[$0] : nil }
            place = (anchor.parent, anchor.isPinned, spot == .before(id) ? id : next)
        case .into(let group):
            place = (group, false, nil)
        }
        if let parent = place.parent, moved.contains(parent) || above(parent).contains(where: moved.contains) { return }
        for index in rows.indices where moved.contains(rows[index].id) {
            rows[index].parent = place.parent
            rows[index].isPinned = place.isPinned
        }
        var next = under
        var level = (next[place.parent] ?? []).filter { !moved.contains($0) }
        level.insert(contentsOf: moved, at: place.before.flatMap(level.firstIndex) ?? level.count)
        next[place.parent] = level
        read(under: next)
    }

    mutating func also(_ key: String, in group: String, as id: String) {
        guard row(group)?.isGroup == true, !rows.contains(where: { $0.key == key && $0.parent == group }) else { return }
        rows.append(ListRow(id: id, isGroup: false, parent: group, also: key))
        read(under: under)
    }

    mutating func removePlaces(_ ids: [String]) {
        rows.removeAll { ids.contains($0.id) }
        for key in ids {
            if let first = rows.firstIndex(where: { $0.also == key }) {
                rows[first].serviceID = rows[first].id
                rows[first].id = key
                rows[first].also = nil
            }
        }
    }

    /// A new group where the first of them was, with all of them in it.
    mutating func group(_ ids: [String], as group: ListRow) {
        guard let first = topmost(ids).first, let row = row(first) else { return }
        var group = group
        group.parent = row.parent
        group.isPinned = row.isPinned
        rows.append(group)
        move([group.id], to: .before(first))
        move(ids, to: .into(group.id))
    }

    /// What is inside takes its place.
    mutating func takeApart(_ id: String) {
        guard let group = row(id) else { return }
        let inside = siblings(of: id)
        move(inside, to: .before(id))
        for index in rows.indices where inside.contains(rows[index].id) { rows[index].isPinned = group.isPinned }
        rows.removeAll { $0.id == id }
        read(under: under)
    }

    /// What is inside something else of these goes along with it.
    func topmost(_ ids: [String]) -> [String] {
        ids.filter { id in row(id) != nil && !above(id).contains(where: ids.contains) }
    }

    /// The same with every AI's helpers under it. `starters` says who started whom among those who are here. A helper with a
    /// place of its own, pinned, in another group or in `apart`, stays there.
    func nesting(_ starters: [String: String], apart: Set<String>) -> AIArrangement {
        var helpers: [String: [String]] = [:]
        for row in rows {
            guard !row.isPinned, !apart.contains(row.id), let starter = starters[row.id], let above = self.row(starter) else { continue }
            guard row.parent == nil || row.parent == above.parent else { continue }
            var seen: Set<String> = [row.id], at: String? = starter
            while let next = at, seen.insert(next).inserted { at = starters[next] }
            if at == nil { helpers[starter, default: []].append(row.id) }
        }
        guard !helpers.isEmpty else { return self }
        let nested = Set(helpers.values.joined())
        var known = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [String?: [String]] = [:]
        func add(_ id: String, to parent: String?) {
            guard let own = helpers[id], let row = known[id] else {
                known[id]?.parent = parent
                next[parent, default: []].append(id)
                return
            }
            let nest = Self.nest + id
            known[nest] = ListRow(id: nest, isGroup: true, parent: parent, isPinned: row.isPinned, starter: id)
            next[parent, default: []].append(nest)
            known[id]?.parent = nest
            known[id]?.isPinned = false
            next[nest] = [id]
            for helper in own { add(helper, to: nest) }
        }
        for row in rows where !nested.contains(row.id) { add(row.id, to: row.parent) }
        var out = AIArrangement(Array(known.values))
        out.read(under: next)
        return out
    }

    static let nest = "with-helpers:"

    private var under: [String?: [String]] { Dictionary(grouping: rows, by: \.parent).mapValues { $0.map(\.id) } }

    private mutating func read(under: [String?: [String]]) {
        let known = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [ListRow] = []
        func add(_ parent: String?) {
            let level = (under[parent] ?? []).compactMap { known[$0] }
            for row in level.filter(\.isPinned) + level.filter({ !$0.isPinned }) {
                out.append(row)
                add(row.id)
            }
        }
        add(nil)
        // An extra place can only remain in a group, and the own row wins a clash.
        var seen: [String: Set<String>] = [:]
        rows = out.filter { row in
            guard let key = row.also else { return true }
            guard let group = row.parent, known[key]?.parent != group else { return false }
            return seen[group, default: []].insert(key).inserted
        }
    }
}

/// A group that comes with xDive and isn't there until something is dropped into it. All of them are rows of
/// `ready-made-groups-for-ais.json`, in the format of every ready-made folder.
struct ReadyMadeGroup: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: String?
    let colour: String?
    let says: String?

    static let all: [ReadyMadeGroup] = XdiveDataRegistry
        .discoverJSON(relativePath: "tools/keep-lists-of-rows/read-data/ready-made-groups-for-ais.json").map(read) ?? []

    static func read(_ file: Data) -> [ReadyMadeGroup] {
        struct File: Decodable {
            struct Folder: Decodable {
                struct Held: Decodable { let folder: String? }
                let name: String
                let icon, colour, says: String?
                let holds: [Held]
            }
            let folders: [String: Folder]
        }
        guard let folders = try? JSONDecoder().decode(File.self, from: file).folders else { return [] }
        return (folders["root"]?.holds ?? []).compactMap { held in
            guard let id = held.folder, let one = folders[id] else { return nil }
            return ReadyMadeGroup(id: id, name: one.name, icon: one.icon, colour: one.colour, says: one.says)
        }
    }
}

/// Who hears the next message, as the person chose it: AIs by their keys, in the order they were picked.
enum WhoHears: Equatable {
    case everybody
    case group(String)
    case ais([String])
}

/// The person's lists of AIs, one for each room and one for all rooms: what is shown, who was chosen in it, and every way to
/// change it. A change shows at once and goes back when the service refuses it.
@MainActor final class AIList: ObservableObject {
    enum Place: Hashable {
        case room(String)
        case allRooms

        fileprivate var asked: [String: Any] {
            switch self {
            case .room(let id): return ["room": id]
            case .allRooms: return ["all": true]
            }
        }
    }

    /// Something that was done to the list, by its number in the service.
    struct Step: Equatable {
        let number: Int
        let says: String
        let place: Place
        /// Which helpers stood away from the AI that started them before it, and after.
        fileprivate var apart: (before: Set<String>, after: Set<String>)?

        static func == (one: Step, other: Step) -> Bool { one.number == other.number }
    }

    /// What is open in place of the list to dress something.
    enum Fitting: Equatable {
        case character([String])
        case look(String)
    }

    typealias Send = ([String: Any]) async throws -> [String: Any]

    @Published private(set) var place: Place = .room("main")
    /// As it reads: the person's own order, and every AI's helpers under it.
    @Published private(set) var arrangement = AIArrangement()
    /// The person's own order alone, as the service has it.
    private var own = AIArrangement()
    /// Who started whom, of those who are here.
    private var starters: [String: String] = [:]
    /// What happened last, while it stands under the list.
    @Published private var last: Step?
    /// What the person did, and what of it they took back, the newest last. Closing the menu leaves both.
    private var done: [Step] = []
    private var undone: [Step] = []
    /// The group whose name is being typed.
    @Published var naming: String?
    @Published var fitting: Fitting?
    /// The group somebody went into. Its people have a line each.
    @Published private(set) var inside: String? { didSet { sayWhoHears() } }
    /// Who was picked by hand, by their keys. While it's nobody, everybody in the open group hears you, or everybody there is.
    @Published private(set) var picked: [String] = [] { didSet { sayWhoHears() } }
    /// Who was called out loud in the sentence that is still going on, by their keys.
    @Published private(set) var listening: [String] = []
    /// What somebody is looking for. Nil while they aren't.
    @Published var search: String?
    /// Open unmatched domain gaps reported by `arrive.rs` for the active list (canonical `1f:<hex>` BLAKE3 identities on disk).
    @Published private(set) var openGapCount: Int = 0
    /// Service row id of the “Not sorted yet” group in the active list, if present.
    @Published private(set) var unsortedGroupID: String?
    /// Whether sorting new chats into folders is switched on, as reported by the service.
    @Published private(set) var sortingOn: Bool = false
    @Published private var shelf: Shelf

    /// The names on the left, and the lines of the open group beside them.
    let names = ReorderDrag<String>()
    let lines = ReorderDrag<String>()
    /// Says why something the person did was not kept.
    var onRefused: (String) -> Void = { _ in }
    /// The person changed the list: what they typed before that is no longer the newest thing to take back.
    var onChange: () -> Void = {}
    var onWhoHears: (WhoHears) -> Void = { _ in }
    /// Return, while somebody is looking for one: the first that is shown hears you.
    var takeFirst: () -> Void = {}

    private let send: Send
    private let store: UserDefaults
    /// The service's last word on each list, and what was done here since that it hasn't answered.
    private var kept: [Place: Kept] = [:]
    private var waiting: [Change] = []
    /// What each AI is called, also those that have gone.
    private var called: [String: String] = [:]
    /// Until the person gives them places, a returning AI keeps its original place.
    private var firstSeen: [String] = []
    @Published private var present: [String] = []
    /// Those of them whose program is closed.
    @Published private var resting: Set<String> = []
    /// The first `go(to:)` only says where they are.
    private var hasPlace = false
    /// The service's ids of groups made here, by the id they had until it answered.
    private var realIDs: [String: String] = [:]
    private var line: Task<Void, Never>?
    private var isAsking = false
    private(set) var isOpen = false
    private var made = 0
    private var firstPicked: String?

    private struct Kept {
        var id: String?
        var arrangement = AIArrangement()
    }

    private struct Change {
        let number: Int
        let place: Place
        let does: (inout AIArrangement) -> Void
    }

    private struct Shelf: Codable, Equatable {
        /// Which group each ready-made one became, in each list.
        var used: [String: String] = [:]
        /// Helpers the person took away from the AI that started them, in each list.
        var apart: Set<String> = []
    }

    private static let shelfKey = "xdive.readyMadeGroups"
    private nonisolated static let offer = "ready-made:"

    init(store: UserDefaults = .standard, send: @escaping Send = { _ in throw URLError(.cannotConnectToHost) }) {
        self.send = send
        self.store = store
        shelf = store.data(forKey: Self.shelfKey).flatMap { try? JSONDecoder().decode(Shelf.self, from: $0) } ?? Shelf()
        lines.beside = names
        for drag in [names, lines] {
            drag.takes = { [weak self] ids, row in MainActor.assumeIsolated { self?.takes(ids, onto: row) ?? false } }
            drag.alongWith = { [weak self] id in MainActor.assumeIsolated { self?.goingAlong(with: id) ?? [id] } }
        }
        names.drop = { [weak self] ids, spot in MainActor.assumeIsolated { self?.dropped(ids, at: spot) } }
        // The end of the lines is the end of the group they are in.
        lines.drop = { [weak self] ids, spot in MainActor.assumeIsolated { self?.dropped(ids, at: spot == .into(nil) ? .into(self?.inside) : spot) } }
    }

    // MARK: Who is there

    /// The name a list knows an AI by: its chat's lasting key.
    static func key(of actor: ActorSeen) -> String {
        "ai:" + (actor.canonicalKey.flatMap { $0.isEmpty ? nil : $0 } ?? actor.id)
    }

    /// The AIs by their keys, in this order. Should two say they are the same chat, the second still gets a tile.
    static func keyed(_ actors: [ActorSeen]) -> [(key: String, actor: ActorSeen)] {
        var seen = Set<String>()
        return actors.map { actor in
            let key = key(of: actor)
            return (seen.insert(key).inserted ? key : "ai:" + actor.id, actor)
        }
    }

    /// The screen says who it shows, in its order.
    func know(_ actors: [ActorSeen]) {
        let ais = Self.keyed(actors)
        for one in ais {
            if called[one.key] == nil { firstSeen.append(one.key) }
            called[one.key] = ActiveActors.shortName(for: one.actor.name)
        }
        let here = Set(ais.map(\.key))
        let next = firstSeen.filter(here.contains)
        let started = Dictionary(ais.compactMap { one in
            one.actor.parent.map { (one.key, "ai:" + $0) }
        }.filter { $0.0 != $0.1 && here.contains($0.1) }, uniquingKeysWith: { first, _ in first })
        let asleep = Self.resting(ais)
        if resting != asleep { resting = asleep }
        let isOtherwise = started != starters
        starters = started
        guard next != present else {
            if isOtherwise { draw() }
            return
        }
        let isNew = !here.isSubset(of: present)
        present = next
        if isOtherwise { draw() }
        if isNew { ask() }
    }

    func go(to next: Place) {
        let isFirst = !hasPlace
        hasPlace = true
        guard place != next else { return }
        place = next
        endAll()
        if !isFirst { letGo() }
        draw()
        ask()
    }

    // A Wall can outlive the menu. Its projection must never replace the room's
    // full set of present keys with just those that happen to have no screen.
    private var projections = Set<UUID>()
    func watch(_ id: UUID, in place: Place, actors: [ActorSeen]) {
        projections.insert(id)
        if !isOpen {
            go(to: place)
            know(actors)
        }
        ask()
    }

    func unwatch(_ id: UUID) { projections.remove(id) }

    func open() {
        isOpen = true
        ask()
    }

    /// Who hears you stays chosen: you talk to them with the menu closed too.
    func close() {
        isOpen = false
        last = nil
        endAll()
    }

    private func endAll() {
        for drag in [names, lines] { drag.cancel() }
        naming = nil
        fitting = nil
        search = nil
    }

    /// Escape: what is going on in the list ends first, then who is chosen, then one step out of the group. False when there
    /// was nothing.
    func stepBack() -> Bool {
        if let drag = [names, lines].first(where: \.isDragging) { drag.cancel() } else if naming != nil { naming = nil } else if fitting != nil { fitting = nil } else if search != nil { search = nil } else {
            guard whoHears != .everybody else { return false }
            if picked.isEmpty { goOut() } else { picked = [] }
        }
        return true
    }

    // MARK: The service

    /// One after the other, so that the last answer is the last truth.
    private func inLine(_ work: @escaping @MainActor () async -> Void) {
        let before = line
        line = Task { @MainActor in
            await before?.value
            await work()
        }
    }

    private func ask() {
        guard isOpen || !projections.isEmpty, !isAsking else { return }
        isAsking = true
        inLine { [weak self] in
            guard let self else { return }
            isAsking = false
            let place = place
            guard case .yes(let reply) = await answer(to: request("show", in: place)), let said = reply["rows"] as? [[String: Any]] else { return }
            kept[place] = Kept(id: (reply["list"] as? [String: Any])?["id"] as? String, arrangement: read(said))
            if let openGaps = reply["open_gap_count"] as? Int { openGapCount = openGaps }
            if let on = reply["sorting_on"] as? Bool { sortingOn = on }
            if let uid = reply["unsorted_group_id"] as? String {
                unsortedGroupID = uid
            } else if reply.keys.contains("unsorted_group_id") {
                unsortedGroupID = nil
            }
            draw()
        }
    }

    private enum Answer {
        case yes([String: Any])
        case no(String)
    }

    private func answer(to request: [String: Any]) async -> Answer {
        do {
            return .yes(try await send(request))
        } catch BrainControlSocketError.serverError(let words) {
            return .no(words)
        } catch {
            return .no(AppState.noService)
        }
    }

    private func request(_ verb: String, in place: Place, _ more: [String: Any] = [:]) -> [String: Any] {
        var request: [String: Any] = ["op": "lists_\(verb)", "present": present]
        request.merge(place.asked) { _, new in new }
        return request.merging(more) { _, new in new }
    }

    private func read(_ said: [[String: Any]]) -> AIArrangement {
        let ownIDs = Dictionary(realIDs.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var shown: [String: String] = [:]
        var parents: [String: String] = [:]
        var groups = Set<String>()
        let rows = said.compactMap { row -> ListRow? in
            guard let id = row["id"] as? String else { return nil }
            let key = row["key"] as? String
            let also = row["also"] as? Bool == true ? key : nil
            let tile = also == nil ? key ?? ownIDs[id] ?? id : ownIDs[id] ?? id
            shown[id] = tile
            parents[id] = row["parent"] as? String
            if key == nil { groups.insert(id) }
            // Another program can put things inside an AI. Here only groups hold something, so they stand beside it.
            var parent = parents[id]
            while let at = parent, !groups.contains(at) { parent = parents[at] }
            return ListRow(
                id: tile, isGroup: key == nil, parent: parent.flatMap { shown[$0] }, name: row["name"] as? String,
                says: row["says"] as? String, colour: row["colour"] as? String, icon: row["icon"] as? String,
                isPinned: row["pinned"] as? Bool ?? false, isClosed: row["closed"] as? Bool ?? false, also: also, serviceID: key != nil && also == nil && key != id ? id : nil
            )
        }
        return AIArrangement(rows)
    }

    private func draw() {
        var next = (kept[place]?.arrangement ?? AIArrangement()).seating(present)
        for change in waiting where change.place == place { change.does(&next) }
        own = next
        next = next.nesting(starters, apart: here(shelf.apart))
        if next != arrangement { moving { arrangement = next } }
    }

    private func moving(_ change: () -> Void) {
        guard !Theme.Motion.reduce else { return change() }
        withAnimation(Theme.Motion.snappy, change)
    }

    /// Shows `does` at once and asks the service for the same. `asks` is written when its turn comes: by then a group made
    /// just before has its real id.
    private func change(_ verb: String, _ asks: @escaping () -> [String: Any], makes group: String? = nil, apart before: Set<String>? = nil, does: @escaping (inout AIArrangement) -> Void) {
        last = nil
        onChange()
        let apart = before.map { (before: $0, after: shelf.apart) }
        made += 1
        let (number, place, present) = (made, place, present)
        waiting.append(Change(number: number, place: place, does: does))
        draw()
        inLine { [weak self] in
            guard let self else { return }
            let answer = await answer(to: request(verb, in: place, asks()))
            waiting.removeAll { $0.number == number }
            switch answer {
            case .yes(let reply):
                if let group, let real = (reply["made"] as? [String])?.first {
                    realIDs = realIDs.filter { $0.value != real }
                    realIDs[group] = real
                    for (offer, used) in shelf.used where used == group { shelf.used[offer] = real }
                    keepShelf()
                }
                var kept = kept[place] ?? Kept()
                kept.arrangement = kept.arrangement.seating(present)
                does(&kept.arrangement)
                self.kept[place] = kept
                if let number = reply["step"] as? Int {
                    let step = Step(number: number, says: reply["says"] as? String ?? "", place: place, apart: apart)
                    done = done.suffix(Self.stepsKept - 1) + [step]
                    undone.removeAll { $0.place == place }
                    // A name, a colour or a pin shows where it is. Where somebody went may be out of sight.
                    if Self.movesSomebody.contains(verb), isOpen { last = step }
                }
            case .no(let words):
                if let group {
                    if naming == group { naming = nil }
                    shelf.used = shelf.used.filter { $0.value != group }
                }
                if let before { back(to: before) }
                onRefused(words)
            }
            draw()
            if waiting.isEmpty { ask() }
        }
    }

    private func real(_ ids: [String]) -> [String] { ids.map { realIDs[$0] ?? $0 } }

    /// `lists:changed`, from the service.
    func heard(_ message: [String: Any]) {
        let lists = ["rows", "gone"].flatMap { (message[$0] as? [[String: Any]] ?? []).compactMap { $0["list"] as? String } }
            + (message["lists"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        if let number = message["step"] as? Int, let by = message["by"] as? String, by != "You", let says = message["says"] as? String,
           kept[place]?.id.map(lists.contains) ?? true {
            last = Step(number: number, says: says, place: place)
        }
        ask()
    }

    /// `lists:gap_detected`, from the service (privacy-safe count & kept “Not sorted yet” group id; zero plaintext titles).
    func heardGap(_ message: [String: Any]) {
        if let listID = message["list"] as? String, let current = kept[place]?.id, listID != current { return }
        if let on = message["sorting_on"] as? Bool { sortingOn = on }
        if let count = message["open_count"] as? Int { openGapCount = max(0, count) }
        if let uid = message["unsorted_group_id"] as? String {
            unsortedGroupID = uid.isEmpty ? nil : uid
        } else if message.keys.contains("unsorted_group_id") {
            unsortedGroupID = nil
        }
        ask()
    }

    /// Kept row id of the “Not sorted yet” group in the active arrangement, given only by the service.
    var unsortedID: String? {
        guard let id = unsortedGroupID, arrangement.row(id)?.isGroup == true else { return nil }
        return id
    }

    /// Visible count of chats waiting in “Not sorted yet” / open domain gaps for the active list.
    var unsortedCount: Int {
        let inGroup = unsortedID.map { here(in: $0).count } ?? 0
        return max(openGapCount, inGroup)
    }

    /// Plain words for the line under the list when sorting is on and chats are waiting in “Not sorted yet”.
    var unsortedLine: String? {
        guard sortingOn, unsortedCount > 0 else { return nil }
        return unsortedCount == 1 ? "1 chat isn't sorted yet" : "\(unsortedCount) chats aren't sorted yet"
    }

    // MARK: Back, and again

    private static let stepsKept = 50
    private static let movesSomebody: Set<String> = ["move", "group", "ungroup", "also", "remove"]

    /// What was done last in this list, by the person or by somebody else.
    var lastStep: Step? { last?.place == place ? last : nil }

    /// The button beside `lastStep`.
    func undoLastStep() {
        guard let step = lastStep else { return }
        turn(again: false) { $0.done.removeAll { $0 == step }; return step }
    }

    /// ⌘Z takes back what stands under the list, by whomever it was, as the button beside it does. Without such a line it takes
    /// back what the person did last in this list. ⇧⌘Z does it again. False when there is nothing.
    @discardableResult func takeBack(again: Bool = false) -> Bool {
        let place = place
        let isHere = { (step: Step) in step.place == place }
        if !again, let step = lastStep, !done.contains(step) {
            undoLastStep()
            return true
        }
        guard (again ? undone : done).contains(where: isHere) || (!again && waiting.contains { $0.place == place }) else { return false }
        turn(again: again) { list in
            if again { return list.undone.lastIndex(where: isHere).map { list.undone.remove(at: $0) } }
            return list.done.lastIndex(where: isHere).map { list.done.remove(at: $0) }
        }
        return true
    }

    /// `which` is asked when its turn comes: by then what was done just before has its number.
    private func turn(again: Bool, _ which: @escaping (AIList) -> Step?) {
        last = nil
        // The group whose name is being typed may be the one that goes.
        naming = nil
        inLine { [weak self] in
            guard let self, let step = which(self) else { return }
            switch await answer(to: ["op": again ? "lists_redo" : "lists_undo", "step": step.number]) {
            case .yes:
                if let apart = step.apart { back(to: again ? apart.after : apart.before) }
                if again { done.append(step) } else { undone.append(step) }
                last = again && isOpen ? step : nil
            case .no(let words): onRefused(words)
            }
            ask()
        }
    }

    // MARK: What a person does

    /// All groups, by their names as they read.
    var groups: [GroupChoice] { own.rows.filter(\.isGroup).map { GroupChoice(id: $0.id, name: name(of: $0)) } }

    /// The ones this group can go into: not itself, what is in it, or where it is already.
    func choices(for group: ListRow, of groups: [GroupChoice]) -> [GroupChoice] {
        let own = Set([group.id] + arrangement.inside(group.id).map(\.id))
        return groups.filter { !own.contains($0.id) && $0.id != group.parent }
    }

    func name(of group: ListRow) -> String { group.name ?? "Group" }

    /// The groups each AI has a place in.
    var groupsOfEach: [String: Set<String>] {
        own.rows.reduce(into: [:]) { all, row in if !row.isGroup, let group = row.parent { all[row.key, default: []].insert(group) } }
    }

    /// All of them have a place in it.
    func are(_ ids: [String], in group: String) -> Bool {
        let places = groupsOfEach
        return ids.allSatisfy { places[own.row(plain($0))?.key ?? plain($0)]?.contains(group) == true }
    }

    /// One press puts them into a group or takes them out of it.
    func put(_ ids: [String], in group: String, _ yes: Bool) {
        if yes { return dropped(ids, at: .into(group)) }
        let keys = ids.map { own.row(plain($0))?.key ?? plain($0) }
        takeOut(own.rows.filter { !$0.isGroup && $0.parent == group && keys.contains($0.key) }.map(\.id))
    }

    /// A tile of an AI with its helpers stands for that AI.
    private func plain(_ id: String) -> String { id.hasPrefix(AIArrangement.nest) ? String(id.dropFirst(AIArrangement.nest.count)) : id }

    private func here(_ kept: Set<String>) -> Set<String> {
        let start = shelfPlace("")
        return Set(kept.lazy.filter { $0.hasPrefix(start) }.map { String($0.dropFirst(start.count)) })
    }

    /// Puts helpers back under the AI that started them, or notes that they have a place of their own now.
    private func apart(_ ids: [String], _ yes: Bool) {
        let marks = ids.map(plain).filter { starters[$0] != nil }.map(shelfPlace)
        let next = yes ? shelf.apart.union(marks) : shelf.apart.subtracting(marks)
        guard next != shelf.apart else { return }
        shelf.apart = next
        keepShelf()
    }

    /// The helpers stand where they stood then.
    private func back(to then: Set<String>) {
        shelf.apart = then
        keepShelf()
    }

    /// The AI that started this one, when the person took it away from there.
    func wayBack(_ id: String) -> GroupChoice? {
        let id = plain(id)
        guard let starter = starters[id], parent(of: id) != AIArrangement.nest + starter else { return nil }
        return GroupChoice(id: starter, name: called[starter] ?? "Somebody")
    }

    func goBack(_ ids: [String], to starter: String) {
        let ids = ids.map(plain)
        let before = shelf.apart
        apart(ids, false)
        send(ids, to: .after(starter), apart: before)
    }

    /// Pinned after the ones that are, or first of those that aren't. The service would put it by the place it once had, which
    /// nobody sees, so it is asked to put it next to one: there it is pinned, or not, as that one is.
    func pin(_ ids: [String], _ yes: Bool) {
        let wanted = ids.map(plain)
        let ids = own.rows.filter { wanted.contains($0.id) && $0.isPinned != yes }.map(\.id)
        let parents = Set(ids.map { own.row($0)?.parent })
        if parents.count == 1, let parent = parents.first {
            let level = own.siblings(of: parent).filter { !ids.contains($0) && own.row($0)?.isPinned == yes }
            if let next = yes ? level.last : level.first { return send(ids, to: yes ? .after(next) : .before(next)) }
        }
        guard !ids.isEmpty else { return }
        change("pin", { [weak self] in ["rows": self?.real(ids) ?? ids, "pinned": yes] }) { $0.change(ids) { $0.isPinned = yes } }
    }

    /// Closed, new AIs stay out of it. A helper still comes with the AI that started it.
    func close(_ id: String, _ yes: Bool) {
        change("close", { [weak self] in ["rows": self?.real([id]) ?? [id], "closed": yes] }) { $0.change([id]) { $0.isClosed = yes } }
    }

    func rename(_ id: String, _ text: String) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if naming == id { naming = nil }
        guard !name.isEmpty, name != arrangement.row(id)?.name else { return }
        change("name", { [weak self] in ["rows": self?.real([id]) ?? [id], "name": name] }) { $0.change([id]) { $0.name = name } }
    }

    /// Updates what a group says belongs in it (`lists_says`), used by auto-sorting.
    func describe(_ id: String, _ text: String) {
        let says = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard says != (arrangement.row(id)?.says ?? "") else { return }
        change("says", { [weak self] in ["rows": self?.real([id]) ?? [id], "says": says] }) { $0.change([id]) { $0.says = says.isEmpty ? nil : says } }
    }

    func colour(_ id: String, _ colour: String) {
        change("colour", { [weak self] in ["rows": self?.real([id]) ?? [id], "colour": colour] }) { $0.change([id]) { $0.colour = colour } }
    }

    /// Without one, it has none.
    func icon(_ id: String, _ icon: String?) {
        change("icon", { [weak self] in ["rows": self?.real([id]) ?? [id], "icon": icon ?? ""] }) { $0.change([id]) { $0.icon = icon } }
    }

    func move(_ ids: [String], to spot: ReorderSpot<String>) {
        var spot = spot
        var stay: [String] = []
        switch spot {
        case .before(let id), .after(let id), .onto(let id):
            // Among the helpers of an AI is a place for its own helpers. For everybody else that is right after them all.
            if let starter = arrangement.row(id)?.parent.flatMap(arrangement.row)?.starter {
                stay = ids.filter { plain($0) == starter || starters[plain($0)] == starter }
                if stay.count < ids.count || id == starter { spot = .after(starter) }
            }
        case .into: break
        }
        // Taken from there it keeps the place it is given now.
        let before = shelf.apart
        apart(ids.filter { !stay.contains($0) }, true)
        switch spot {
        case .before(let id): spot = .before(plain(id))
        case .after(let id), .onto(let id): spot = .after(plain(id))
        case .into: break
        }
        send(own.topmost(ids.map(plain)), to: spot, apart: before)
    }

    private func send(_ ids: [String], to spot: ReorderSpot<String>, apart before: Set<String>? = nil) {
        guard !ids.isEmpty else { return }
        // To the end is after the last one: ones without a place of their own would come after it otherwise.
        if spot == .into(nil), let last = own.siblings(of: nil).last(where: { !ids.contains($0) }), own.row(last)?.isPinned == false {
            return send(ids, to: .after(last), apart: before)
        }
        change("move", { [weak self] in
            guard let self else { return [:] }
            var request: [String: Any] = ["rows": real(ids)]
            switch spot {
            case .before(let id): request["before"] = real([id])[0]
            case .after(let id), .onto(let id): request["after"] = real([id])[0]
            case .into(let id): request["into"] = id.map { self.real([$0])[0] } ?? ""
            }
            return request
        }, apart: before) { $0.move(ids, to: spot) }
    }

    /// Makes a group of them, with its name ready to be typed over.
    func group(_ ids: [String]) {
        let before = shelf.apart
        apart(ids, true)
        let ids = own.topmost(ids.map(plain))
        let those = ids.compactMap { called[own.row($0)?.key ?? $0] ?? own.row($0)?.name }
        let name = those.count > 1 ? those.prefix(2).joined(separator: " & ") : "New group"
        naming = makeGroup(ids, name: name, colour: nextColour, icon: nil, apart: before)
    }

    @discardableResult
    private func makeGroup(_ ids: [String], name: String, colour: String?, icon: String?, apart before: Set<String>) -> String? {
        guard !ids.isEmpty else { return nil }
        let id = "new-group-\(UUID().uuidString)"
        change("group", { [weak self] in
            ["rows": self?.real(ids) ?? ids, "name": name].merging(["colour": colour, "icon": icon].compactMapValues { $0 }) { $1 }
        }, makes: id, apart: before) { $0.group(ids, as: ListRow(id: id, isGroup: true, name: name, colour: colour, icon: icon)) }
        return id
    }

    /// The colour the next new group gets: the first of the fresh ones that the fewest groups have.
    var nextColour: String? {
        let fresh = MacLook.current.rows(GroupTileLook.self).fresh
        let used = Dictionary(grouping: arrangement.rows.compactMap(\.colour), by: { $0 }).mapValues(\.count)
        return fresh.min { used[$0, default: 0] < used[$1, default: 0] }
    }

    func takeApart(_ id: String) {
        if arrangement.row(id)?.starter != nil {
            apart(arrangement.siblings(of: id).map(plain), true)
            return draw()
        }
        // The person takes the open one apart, so they step out of it. One that somebody else took away stays chosen: a message
        // for a few never goes to everybody by itself.
        if inside == id { goOut() }
        change("ungroup", { [weak self] in ["rows": self?.real([id]) ?? [id]] }) { $0.takeApart(id) }
    }

    /// Add a place without moving the AI or its helpers.
    func also(_ id: String, in group: String) {
        guard let row = own.row(plain(id)), !row.isGroup, own.row(group)?.isGroup == true,
              !own.rows.contains(where: { $0.key == row.key && $0.parent == group }) else { return }
        let key = row.key
        let tile = "new-place-\(UUID().uuidString)"
        change("also", { [weak self] in ["rows": [key], "into": self?.real([group])[0] ?? group] }, makes: tile) {
            $0.also(key, in: group, as: tile)
        }
    }

    /// Address the tile itself, even after another place became the AI's own.
    func removePlace(_ id: String) {
        guard own.row(plain(id))?.isGroup == false else { return }
        removePlaces([plain(id)])
    }

    private func removePlaces(_ ids: [String]) {
        let handles = ids.map { own.row($0)?.serviceID ?? $0 }
        change("remove", { [weak self] in ["rows": self?.real(handles) ?? handles] }) { [present] list in
            list.removePlaces(ids)
            list = list.seating(present)
        }
    }

    /// Out of the group they are in, to right after it.
    func takeOut(_ ids: [String]) {
        let selected = arrangement.topmost(ids).filter { arrangement.row($0)?.parent != nil }
        let remove = selected.map(plain).filter { id in
            guard let row = own.row(id), row.parent != nil else { return false }
            return row.also != nil || own.rows.contains { $0.also == row.key && !selected.contains($0.id) }
        }
        if !remove.isEmpty { removePlaces(remove) }
        let ids = selected.filter { !remove.contains(plain($0)) }
        guard let first = ids.first, let group = (own.row(plain(first))?.parent ?? arrangement.row(first)?.parent).flatMap(arrangement.row) else { return }
        guard group.starter == nil else { return move(ids.filter { $0 != group.starter }, to: .after(group.id)) }
        guard group.isPinned else { return move(ids, to: .after(group.id)) }
        let next = arrangement.siblings(of: group.parent).first { arrangement.row($0)?.isPinned == false }
        move(ids, to: next.map { .before($0) } ?? .into(group.parent))
    }

    /// One place up or down among those that are shown beside it.
    func step(_ id: String, by places: Int) {
        guard let spot = spot(of: id, movedBy: places) else { return }
        move([id], to: spot)
    }

    func spot(of id: String, movedBy places: Int) -> ReorderSpot<String>? {
        let level = shownSiblings(of: id)
        guard let at = level.firstIndex(of: id), level.indices.contains(at + places) else { return nil }
        return places < 0 ? .before(level[at + places]) : .after(level[at + places])
    }

    func groupAbove(_ id: String) -> String? {
        let level = shownSiblings(of: id)
        return level.firstIndex(of: id).flatMap { at in level[..<at].last { self.arrangement.row($0)?.isGroup == true } }
    }

    private func shownSiblings(of id: String) -> [String] {
        let here = Set(present)
        return arrangement.siblings(of: arrangement.row(id)?.parent).filter { here.contains(arrangement.row($0)?.key ?? $0) || arrangement.row($0)?.isGroup == true }
    }

    // MARK: Who hears you

    var whoHears: WhoHears { picked.isEmpty ? inside.map(WhoHears.group) ?? .everybody : .ais(picked) }

    private func sayWhoHears() { onWhoHears(whoHears) }

    /// The same in words, for the field: "Message …".
    var hearersByName: String {
        switch whoHears {
        case .everybody: return "everyone"
        case .group(let id): return arrangement.row(id).map(name) ?? "the group"
        case .ais(let keys): return keys.count > 3 ? "\(keys.count) AIs" : ListFormatter.localizedString(byJoining: keys.map { called[$0] ?? "somebody" })
        }
    }

    /// Why nobody would hear a message now. To the service, nobody means everybody, so it may not go there.
    var nobodyHears: String? {
        guard whoHears != .everybody, hearers.isEmpty else { return nil }
        guard case .ais(let keys) = whoHears else { return inside.flatMap(arrangement.row) == nil ? "That group isn't there any more." : "Nobody's in \(hearersByName) right now." }
        return keys.count == 1 ? "\(hearersByName) isn't here right now." : "None of them is here right now."
    }

    /// By their keys. Nobody, when everybody hears you, and when nobody who was chosen is here.
    var hearers: [String] { hearers(among: Set(present)) }

    /// A group is whoever is awake in it. One that sleeps hears only when it was picked itself.
    func hearers(among here: Set<String>, resting: Set<String>? = nil) -> [String] {
        guard picked.isEmpty else { return picked.filter(here.contains) }
        return inside.map { self.here(in: $0, among: here.subtracting(resting ?? self.resting)) } ?? []
    }

    private static func resting(_ ais: [(key: String, actor: ActorSeen)]) -> Set<String> { Set(ais.filter { $0.actor.rests == true }.map(\.key)) }

    /// What the service is told. `ids` are those who are here. Whoever was picked and isn't goes by the key that stays, so that it hears them
    /// as soon as it's back.
    func told(_ ids: [String]) -> [String: Any] {
        let away = picked.filter { !present.contains($0) }.map(Self.lastingKey)
        let all = ids + away.filter { !ids.contains($0) }
        var isGroup = false
        if case .group = whoHears { isGroup = true }
        return PopoverView.syncTargetedActorsPayload(all, nobody: all.isEmpty && whoHears != .everybody, group: isGroup)
    }

    /// The same without a list on the screen that knows their ids.
    var told: [String: Any] { told(hearers.map(Self.lastingKey)) }

    private static func lastingKey(_ key: String) -> String { String(key.dropFirst("ai:".count)) }

    /// The same by the ids of those who are here at this very moment. Nil when it is for somebody and none of them is.
    func ids(among actors: [ActorSeen]) -> [String]? {
        guard whoHears != .everybody else { return [] }
        let ais = Self.keyed(actors)
        let hear = Set(hearers(among: Set(ais.map(\.key)), resting: Self.resting(ais)))
        let ids = ais.filter { hear.contains($0.key) }.map(\.actor.id)
        return ids.isEmpty ? nil : ids
    }

    /// As many as one sees awake.
    func howManyHere(_ visible: [ActorSeen]) -> Int { max(0, ActiveActors.awake(visible).count - helpersHere) }

    /// Helpers that stand with the AI that started them, so nobody sees them as one more.
    var helpersHere: Int {
        let alone = Set(arrangement.rows.filter(standsAlone).map(\.key))
        return present.filter { starters[$0] != nil && !alone.contains($0) && !resting.contains($0) }.count
    }

    /// An AI, and not a helper beside the one that started it, however far down.
    private func standsAlone(_ row: ListRow) -> Bool {
        guard !row.isGroup, let around = row.parent.flatMap(arrangement.row), let starter = around.starter else { return !row.isGroup }
        return starter == row.id && around.parent.flatMap(arrangement.row)?.starter == nil
    }

    /// Everybody in a group who is here, however deep, each once. A helper hears it from the AI that started it.
    func here(in group: String) -> [String] { here(in: group, among: Set(present)) }

    private func here(in group: String, among here: Set<String>) -> [String] {
        var seen = Set<String>()
        return arrangement.inside(group).filter { standsAlone($0) && here.contains($0.key) && seen.insert($0.key).inserted }.map(\.key)
    }

    /// When somebody last pressed one of them. That counts more than a name they said before it.
    private var pressedAt = -Double.infinity
    func wasPressed(within seconds: Double) -> Bool { ProcessInfo.processInfo.systemUptime - pressedAt < seconds }

    /// One press goes into a group, and everybody in it hears you. The same press goes out again.
    func press(group: String) {
        pressedAt = ProcessInfo.processInfo.systemUptime
        letGoOfTheLast = false
        if inside == group, picked.isEmpty { return goOut() }
        search = nil
        inside = group
        picked = []
    }

    private func goOut() {
        inside = inside.flatMap(arrangement.row)?.parent
    }

    /// A press picks one, or lets the only one go. Whoever was looked for is picked, never let go. With Command it adds or takes away, with Shift it takes everybody between
    /// the first one and this. `shown` is who stands there, as it reads. `opens`: this press opens the microphone, so whoever is picked stays picked.
    func press(ai key: String, adding: Bool = false, through: Bool = false, of shown: [String] = [], opens: Bool = false) {
        (pressedAt, letGoOfTheLast) = (ProcessInfo.processInfo.systemUptime, false)
        if through, let from = firstPicked.flatMap(shown.firstIndex), let to = shown.firstIndex(of: key) {
            picked = Array(shown[min(from, to)...max(from, to)])
            return
        }
        firstPicked = key
        if adding { picked = picked.contains(key) ? picked.filter { $0 != key } : picked + [key] } else {
            // Somebody who isn't in the open group stands outside of it.
            if let group = inside, !arrangement.inside(group).contains(where: { $0.key == key }) { inside = nil }
            picked = picked == [key] && search == nil && !opens ? [] : [key]
        }
        letGoOfTheLast = picked.isEmpty
    }
    /// The last press let the only one go. In a group everybody in it is chosen again then, but nobody was pressed to talk with.
    private(set) var letGoOfTheLast = false
    /// Whom that press was meant to talk with. Nobody closes the microphone.
    func toTalkWith(_ hearers: [String]) -> [String] { letGoOfTheLast ? [] : hearers }

    /// Everybody hears you again.
    func letGo() {
        inside = nil
        picked = []
    }

    /// The person sent this one away.
    func letGo(of key: String) {
        if picked.contains(key) { picked.removeAll { $0 == key } }
    }

    /// Somebody else chose who hears you: the field, or the voice.
    func hears(_ keys: [String]) {
        guard Set(keys) != Set(hearers) || (keys.isEmpty && whoHears != .everybody) else { return }
        if keys.isEmpty { return letGo() }
        // Somebody who isn't in the open group stands outside of it.
        if let group = inside, !Set(keys).isSubset(of: arrangement.inside(group).map(\.key)) { inside = nil }
        picked = inside.map { Set(here(in: $0, among: Set(present).subtracting(resting))) == Set(keys) } == true ? [] : keys
    }

    /// While you still talk: whoever you called out loud listens already, and you see it before the sentence is over.
    func listens(_ keys: [String]) {
        let others = Set(keys) == Set(hearers) ? [] : keys
        if listening != others { listening = others }
    }

    /// Whose face is lit: whoever listens right now, or else whoever was picked.
    func isLit(_ key: String) -> Bool { (listening.isEmpty ? picked : listening).contains(key) }

    // MARK: Dragging

    /// Whoever was picked goes along with one of them.
    func goingAlong(with id: String) -> [String] {
        let key = arrangement.row(plain(id))?.key ?? plain(id)
        guard picked.contains(key) else { return [id] }
        return [id] + picked.filter { $0 != key }.compactMap { arrangement.row(AIArrangement.nest + $0)?.id ?? arrangement.row($0)?.id }
    }

    private func takes(_ ids: [String], onto row: ReorderRow<String>) -> Bool {
        switch row.kind {
        case .group, .offer: return !ids.allSatisfy { parent(of: $0) == row.id }
        case .thing: return !ids.contains { id in arrangement.row(id).map { $0.isGroup && $0.starter == nil } ?? false }
        case .end: return false
        }
    }

    /// The group a row is in. An AI and its helpers stand together in one that nobody made.
    func parent(of id: String) -> String? {
        let parent = arrangement.row(id)?.parent
        return parent == AIArrangement.nest + id ? parent.flatMap(arrangement.row)?.parent : parent
    }

    /// What letting go would do now, in words. Nil when nothing is dragged, and where it would only go back.
    var landing: String? {
        guard let drag = [names, lines].first(where: \.isDragging), let ids = drag.now?.ids, let spot = drag.landing else { return nil }
        let isGroup = ids.contains { arrangement.row($0).map { $0.isGroup && $0.starter == nil } ?? false }
        switch drag === lines && spot == .into(nil) ? .into(inside) : spot {
        case .onto(let id) where ids.allSatisfy { starters[plain($0)] == plain(id) }: return "Back to \(spoken(id))"
        case .onto(let id): return "A new group with \(spoken(id))"
        case .into(let id?) where arrangement.row(id)?.starter != nil: return "A new group with \(spoken(id))"
        case .into(let id?) where id.hasPrefix(Self.offer): return "Into “\(ReadyMadeGroup.all.first { Self.offerID($0) == id }?.name ?? "")”"
        case .into(let id?): return "Into “\(spoken(id))”" + (isGroup && !ids.contains { parent(of: $0) == id } ? ", still a group of its own" : "")
        case .into(nil): return "Last in the list"
        case .before(let id): return "Above \(spoken(id))"
        case .after(let id): return "Below \(spoken(id))"
        }
    }

    /// What a row of any kind is called.
    private func spoken(_ id: String) -> String {
        let row = arrangement.row(id)
        if let row, row.isGroup, row.starter == nil { return name(of: row) }
        return called[row?.key ?? id] ?? called[plain(id)] ?? "somebody"
    }

    /// What letting go does, and a menu that says the same in words.
    func dropped(_ ids: [String], at spot: ReorderSpot<String>) {
        switch spot {
        case .onto(let id) where ids.allSatisfy { starters[plain($0)] == plain(id) }: goBack(ids, to: plain(id))
        case .onto(let id): group([id] + ids)
        case .into(let id?) where arrangement.row(id)?.starter != nil: dropped(ids, at: .onto(plain(id)))
        case .into(let id?) where id.hasPrefix(Self.offer): use(String(id.dropFirst(Self.offer.count)), for: ids)
        default: move(ids, to: spot)
        }
    }

    // MARK: Ready-made groups

    nonisolated static func offerID(_ group: ReadyMadeGroup) -> String { offer + group.id }

    private func shelfPlace(_ id: String) -> String {
        switch place {
        case .room(let room): return "\(room)/\(id)"
        case .allRooms: return "/\(id)"
        }
    }

    /// The ones that aren't there yet.
    var offers: [ReadyMadeGroup] {
        let there = Set(arrangement.rows.flatMap { [$0.id, realIDs[$0.id] ?? $0.id] })
        return ReadyMadeGroup.all.filter { !(shelf.used[shelfPlace($0.id)].map(there.contains) ?? false) }
    }

    func use(_ id: String, for ids: [String]) {
        guard let ready = ReadyMadeGroup.all.first(where: { $0.id == id }) else { return }
        let before = shelf.apart
        apart(ids, true)
        let ids = own.topmost(ids.map(plain))
        shelf.used[shelfPlace(id)] = makeGroup(ids, name: ready.name, colour: ready.colour, icon: ready.icon, apart: before)
    }

    private func keepShelf() {
        if let data = try? JSONEncoder().encode(shelf) { store.set(data, forKey: Self.shelfKey) }
    }

    /// For tests: everything asked so far has its answer.
    func settled() async {
        while let last = line {
            await last.value
            if last == line { return }
        }
    }
}

/// A group by its name, for a menu.
struct GroupChoice: Identifiable, Equatable {
    let id: String
    let name: String
}
