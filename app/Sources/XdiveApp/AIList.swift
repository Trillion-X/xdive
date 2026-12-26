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
    var colour: String?
    var icon: String?
    var isFolded = false
    var isPinned = false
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

    /// A group can contain the same AI directly and inside another group.
    static func distinctMembers(_ members: [ActorSeen]) -> [ActorSeen] {
        var seen = Set<String>()
        return members.filter { seen.insert($0.id).inserted }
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
    func nesting(_ starters: [String: String], apart: Set<String>, opened: Set<String>) -> AIArrangement {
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
            known[nest] = ListRow(id: nest, isGroup: true, parent: parent, isFolded: !opened.contains(id), isPinned: row.isPinned, starter: id)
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

/// The person's lists of AIs, one for each room and one for all rooms: what the strip and the whole list show, and every way
/// to change it. A change shows at once and goes back when the service refuses it.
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

    /// What somebody else did to the list, while it can still be taken back with one press.
    struct TheirStep: Equatable {
        let step: Int
        let says: String
        fileprivate let lists: Set<String>
    }

    /// What is open in place of the strip or the list to dress something.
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
    @Published private var theirs: TheirStep?
    /// The group whose name is being typed.
    @Published var naming: String?
    /// The whole list stands in place of the strip.
    @Published var isWhole = false { didSet { sayHowTall() } }
    @Published var fitting: Fitting? { didSet { sayHowTall() } }
    /// The rows a person chose in the whole list.
    @Published private(set) var chosen: Set<String> = []
    @Published private var shelf: Shelf

    /// The strip and the whole list each have their own: while one goes and the other comes, both are there for a moment.
    let inStrip = ReorderDrag<String>()
    let inList = ReorderDrag<String>()
    var drag: ReorderDrag<String> { isWhole ? inList : inStrip }
    /// Says why something the person did was not kept.
    var onRefused: (String) -> Void = { _ in }

    /// Whether it needs more of the screen than the strip does.
    var onTall: (Bool) -> Void = { _ in }
    private var isTall = false

    private let send: Send
    private let store: UserDefaults
    /// The service's last word on each list, and what was done here since that it hasn't answered.
    private var kept: [Place: Kept] = [:]
    private var waiting: [Change] = []
    private var names: [String: String] = [:]
    private var present: [String] = []
    /// The service's ids of groups made here, by the id they had until it answered.
    private var realIDs: [String: String] = [:]
    private var line: Task<Void, Never>?
    private var isAsking = false
    private(set) var isOpen = false
    private var made = 0
    private var firstChosen: String?

    private struct Kept {
        var id: String?
        var arrangement = AIArrangement()
    }

    private struct Change {
        let number: Int
        let place: Place
        let does: (inout AIArrangement) -> Void
    }

    /// Which ready-made groups were put away for good, and which group each of the others became, in each list.
    private struct Shelf: Codable, Equatable {
        var away: Set<String> = []
        var used: [String: String] = [:]
        /// Helpers the person took away from the AI that started them, and AIs whose helpers are shown, in each list.
        var apart: Set<String> = []
        var opened: Set<String> = []
    }

    private static let shelfKey = "xdive.readyMadeGroups"
    private nonisolated static let offer = "ready-made:"

    init(store: UserDefaults = .standard, send: @escaping Send = { _ in throw URLError(.cannotConnectToHost) }) {
        self.send = send
        self.store = store
        shelf = store.data(forKey: Self.shelfKey).flatMap { try? JSONDecoder().decode(Shelf.self, from: $0) } ?? Shelf()
        for drag in [inStrip, inList] {
            drag.drop = { [weak self] ids, spot in MainActor.assumeIsolated { self?.dropped(ids, at: spot) } }
            drag.takes = { [weak self] ids, row in MainActor.assumeIsolated { self?.takes(ids, onto: row) ?? false } }
            drag.alongWith = { [weak self] id in MainActor.assumeIsolated { self?.goingAlong(with: id) ?? [id] } }
        }
    }

    private func sayHowTall() {
        guard isTall != (isWhole || fitting != nil) else { return }
        isTall.toggle()
        onTall(isTall)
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
        names = Dictionary(ais.map { ($0.key, ActiveActors.shortName(for: $0.actor.name)) }, uniquingKeysWith: { first, _ in first })
        let next = ais.map(\.key)
        let here = Set(next)
        let started = Dictionary(ais.compactMap { one in
            one.actor.parent.map { (one.key, "ai:" + $0) }
        }.filter { $0.0 != $0.1 && here.contains($0.1) }, uniquingKeysWith: { first, _ in first })
        let isOtherwise = started != starters
        starters = started
        guard next != present else {
            if isOtherwise { draw() }
            return
        }
        let isNew = !Set(next).isSubset(of: present)
        present = next
        if isOtherwise { draw() }
        if isNew { ask() }
    }

    func go(to next: Place) {
        guard place != next else { return }
        drag.cancel()
        place = next
        naming = nil
        fitting = nil
        chosen = []
        draw()
        ask()
    }

    func open() {
        isOpen = true
        ask()
    }

    func close() {
        isOpen = false
        drag.cancel()
        theirs = nil
        naming = nil
        fitting = nil
        chosen = []
        isWhole = false
    }

    /// Escape: what is going on in the list ends first. False when there was nothing.
    func stepBack() -> Bool {
        if drag.isDragging { drag.cancel() } else if naming != nil { naming = nil } else if fitting != nil { fitting = nil } else if !chosen.isEmpty { chosen = [] } else { return false }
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
        guard isOpen, !isAsking else { return }
        isAsking = true
        inLine { [weak self] in
            guard let self else { return }
            isAsking = false
            let place = place
            guard case .yes(let reply) = await answer(to: request("show", in: place)), let said = reply["rows"] as? [[String: Any]] else { return }
            kept[place] = Kept(id: (reply["list"] as? [String: Any])?["id"] as? String, arrangement: read(said))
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
            return .no("That wasn't kept. xdive's service doesn't answer.")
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
                colour: row["colour"] as? String, icon: row["icon"] as? String,
                isFolded: row["folded"] as? Bool ?? false, isPinned: row["pinned"] as? Bool ?? false, also: also, serviceID: key != nil && also == nil && key != id ? id : nil
            )
        }
        return AIArrangement(rows)
    }

    private func draw() {
        var next = (kept[place]?.arrangement ?? AIArrangement()).seating(present)
        for change in waiting where change.place == place { change.does(&next) }
        own = next
        next = next.nesting(starters, apart: here(shelf.apart), opened: here(shelf.opened))
        if next != arrangement { moving { arrangement = next } }
        chosen.formIntersection(next.rows.map(\.id))
    }

    private func moving(_ change: () -> Void) {
        guard !Theme.Motion.reduce else { return change() }
        withAnimation(Theme.Motion.snappy, change)
    }

    /// Shows `does` at once and asks the service for the same. `asks` is written when its turn comes: by then a group made
    /// just before has its real id.
    private func change(_ verb: String, _ asks: @escaping () -> [String: Any], makes group: String? = nil, ifNot: @escaping (AIList) -> Void = { _ in }, does: @escaping (inout AIArrangement) -> Void) {
        theirs = nil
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
            case .no(let words):
                if let group {
                    if naming == group { naming = nil }
                    shelf.used = shelf.used.filter { $0.value != group }
                }
                ifNot(self)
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
        if let step = message["step"] as? Int, let by = message["by"] as? String, by != "You", let says = message["says"] as? String {
            theirs = TheirStep(step: step, says: says, lists: Set(lists))
        }
        ask()
    }

    /// The step of somebody else that stands above the strip, when it was in this list.
    var theirStep: TheirStep? {
        theirs.flatMap { step in kept[place]?.id.map { step.lists.contains($0) } ?? true ? step : nil }
    }

    func undoTheirStep() {
        guard let step = theirStep else { return }
        theirs = nil
        inLine { [weak self] in
            guard let self else { return }
            if case .no(let words) = await answer(to: ["op": "lists_undo", "step": step.step]) { onRefused(words) }
            ask()
        }
    }

    // MARK: What a person does

    /// All groups, by their names as they read, and the ready-made ones that aren't there yet.
    var groups: [GroupChoice] {
        own.rows.filter(\.isGroup).map { GroupChoice(id: $0.id, name: name(of: $0)) } + offers.map { GroupChoice(id: Self.offerID($0), name: $0.name) }
    }

    /// The ones `row` can go into: not itself, what is in it, or where it is already.
    func choices(for row: ListRow, of groups: [GroupChoice]) -> [GroupChoice] {
        guard row.isGroup || row.parent != nil else { return groups }
        let own = Set(row.isGroup ? [row.id] + arrangement.inside(row.id).map(\.id) : [])
        return groups.filter { !own.contains($0.id) && $0.id != row.parent }
    }

    func name(of group: ListRow) -> String {
        guard let helpers = helpers(of: group) else { return group.name ?? "Group" }
        return "\(helpers.starter) \(helpers.says)"
    }

    /// For an AI with its helpers: its name, and how many there are.
    func helpers(of group: ListRow) -> (starter: String, says: String)? {
        guard let starter = group.starter else { return nil }
        let count = arrangement.inside(group.id).filter { !$0.isGroup }.count - 1
        return (names[starter] ?? "Somebody", "and \(count) \(count == 1 ? "helper" : "helpers")")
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

    /// The AI that started this one, when the person took it away from there.
    func wayBack(_ id: String) -> GroupChoice? {
        guard let starter = starters[id], arrangement.row(id)?.parent != AIArrangement.nest + starter else { return nil }
        return GroupChoice(id: starter, name: names[starter] ?? "Somebody")
    }

    func goBack(_ ids: [String], to starter: String) {
        let ids = ids.map(plain)
        let before = shelf.apart
        apart(ids, false)
        send(ids, to: .after(starter)) { $0.shelf.apart = before }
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

    func fold(_ id: String, _ yes: Bool) {
        if let starter = arrangement.row(id)?.starter {
            let mark = shelfPlace(starter)
            if yes { shelf.opened.remove(mark) } else { shelf.opened.insert(mark) }
            keepShelf()
            return draw()
        }
        change("fold", { [weak self] in ["rows": self?.real([id]) ?? [id], "folded": yes] }) { $0.change([id]) { $0.isFolded = yes } }
    }

    func rename(_ id: String, _ text: String) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if naming == id { naming = nil }
        guard !name.isEmpty, name != arrangement.row(id)?.name else { return }
        change("name", { [weak self] in ["rows": self?.real([id]) ?? [id], "name": name] }) { $0.change([id]) { $0.name = name } }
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
        send(own.topmost(ids.map(plain)), to: spot) { $0.shelf.apart = before }
    }

    private func send(_ ids: [String], to spot: ReorderSpot<String>, ifNot: @escaping (AIList) -> Void = { _ in }) {
        guard !ids.isEmpty else { return }
        // To the end is after the last one: ones without a place of their own would come after it otherwise.
        if spot == .into(nil), let last = own.siblings(of: nil).last(where: { !ids.contains($0) }), own.row(last)?.isPinned == false {
            return send(ids, to: .after(last), ifNot: ifNot)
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
        }, ifNot: ifNot) { $0.move(ids, to: spot) }
    }

    /// Makes a group of them, with its name ready to be typed over.
    func group(_ ids: [String]) {
        apart(ids, true)
        let ids = own.topmost(ids.map(plain))
        let called = ids.compactMap { names[own.row($0)?.key ?? $0] ?? own.row($0)?.name }
        let name = called.count > 1 ? called.prefix(2).joined(separator: " & ") : "New group"
        naming = makeGroup(ids, name: name, colour: nextColour, icon: nil)
    }

    @discardableResult
    private func makeGroup(_ ids: [String], name: String, colour: String?, icon: String?) -> String? {
        guard !ids.isEmpty else { return nil }
        let id = "new-group-\(UUID().uuidString)"
        // Folded, as it looks when two tiles have just become one.
        change("group", { [weak self] in
            ["rows": self?.real(ids) ?? ids, "name": name].merging(["colour": colour, "icon": icon].compactMapValues { $0 }) { $1 }
        }, makes: id) { $0.group(ids, as: ListRow(id: id, isGroup: true, name: name, colour: colour, icon: icon)) }
        fold(id, true)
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

    // MARK: Choosing

    /// A click chooses one, or lets the only one go. With Command it adds or takes away, with Shift it takes everything
    /// between the first one and this. `shown` is the list as it reads.
    func choose(_ id: String, adding: Bool, through: Bool, of shown: [String]) {
        if through, let from = firstChosen.flatMap(shown.firstIndex), let to = shown.firstIndex(of: id) {
            chosen = Set(shown[min(from, to)...max(from, to)])
            return
        }
        firstChosen = id
        if adding { chosen.formSymmetricDifference([id]) } else { chosen = chosen == [id] ? [] : [id] }
    }

    func chooseNone() { chosen = [] }

    /// The chosen ones as they read, and of a group everybody in it who is here.
    var chosenAIs: [String] {
        let here = Set(present)
        let groups = chosen.filter { arrangement.row($0)?.isGroup == true }
        let all = chosen.union(groups.flatMap { arrangement.inside($0).map(\.id) })
        var seen = Set<String>()
        return arrangement.rows.filter { all.contains($0.id) && here.contains($0.key) && seen.insert($0.key).inserted }.map(\.key)
    }

    // MARK: Dragging

    private func goingAlong(with id: String) -> [String] {
        guard isWhole, chosen.contains(id) else { return [id] }
        return arrangement.topmost(arrangement.rows.map(\.id).filter(chosen.contains))
    }

    private func takes(_ ids: [String], onto row: ReorderRow<String>) -> Bool {
        switch row.kind {
        case .group where arrangement.row(row.id)?.starter != nil: return !ids.contains { arrangement.row($0)?.isGroup == true }
        case .group, .offer: return true
        case .thing: return !ids.contains { id in arrangement.row(id).map { $0.isGroup && $0.starter == nil } ?? false }
        case .end: return false
        }
    }

    /// What letting go does, and a menu that says the same in words.
    func dropped(_ ids: [String], at spot: ReorderSpot<String>) {
        switch spot {
        case .onto(let id) where ids.allSatisfy { starters[plain($0)] == id }: goBack(ids, to: id)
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

    /// The ones that are neither used nor put away.
    var offers: [ReadyMadeGroup] {
        let there = Set(arrangement.rows.flatMap { [$0.id, realIDs[$0.id] ?? $0.id] })
        return ReadyMadeGroup.all.filter { !shelf.away.contains($0.id) && !(shelf.used[shelfPlace($0.id)].map(there.contains) ?? false) }
    }

    func use(_ id: String, for ids: [String]) {
        guard let ready = ReadyMadeGroup.all.first(where: { $0.id == id }) else { return }
        apart(ids, true)
        let ids = own.topmost(ids.map(plain))
        shelf.used[shelfPlace(id)] = makeGroup(ids, name: ready.name, colour: ready.colour, icon: ready.icon)
    }

    func putAway(_ id: String) {
        moving { _ = shelf.away.insert(id) }
        keepShelf()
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
