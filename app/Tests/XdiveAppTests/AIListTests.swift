import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// The service's lists, as far as the app asks for them. It keeps them when an `AIList` goes, as the real one does over a
/// restart. Everything asked is written down, so `proof/menu-lists.py` can ask the real service the same.
@MainActor final class ListService {
    struct Refusal: Error {}
    /// A list by its id.
    var lists: [String: AIArrangement] = [:]
    var refuses = false
    /// Which screens can hear `lists:changed`.
    var hears: [AIList] = []
    private(set) var asked: [[String: Any]] = []
    private var steps: [Int: (list: String, before: AIArrangement)] = [:]
    private var made = 0

    static func id(of request: [String: Any]) -> String {
        request["all"] as? Bool == true ? "ais" : "ais-\(request["room"] as? String ?? "main")"
    }

    func send(_ request: [String: Any]) async throws -> [String: Any] {
        await Task.yield()
        let verb = (request["op"] as? String ?? "").replacingOccurrences(of: "lists_", with: "")
        asked.append(request)
        if refuses, verb != "show" { throw BrainControlSocketError.serverError("There is no row like that in this list.") }
        let reply = answer(verb, request, by: "You")
        if let words = reply["error"] as? String { throw BrainControlSocketError.serverError(words) }
        return reply
    }

    /// Somebody else, over MCP.
    func change(_ verb: String, _ request: [String: Any], by: String, says: String) {
        let step = steps.count + 1
        _ = answer(verb, request, by: by)
        let message: [String: Any] = ["type": "lists:changed", "step": step, "by": by, "says": says, "rows": [["list": Self.id(of: request)]]]
        hears.forEach { $0.heard(message) }
    }

    private func answer(_ verb: String, _ request: [String: Any], by: String) -> [String: Any] {
        let id = Self.id(of: request)
        var list = (lists[id] ?? AIArrangement()).seating(request["present"] as? [String] ?? [])
        let rows = (request["rows"] as? [String] ?? []).map { id in list.rows.first { $0.serviceID == id }?.id ?? id }
        let before = list
        var groups: [String] = []
        switch verb {
        case "show": return ["ok": true, "list": ["id": id], "rows": list.rows.map(Self.said)]
        case "undo":
            guard let step = request["step"] as? Int, let was = steps[step] else { return ["error": "That step is no longer kept."] }
            lists[was.list] = was.before
            return ["ok": true]
        case "also":
            guard let group = request["into"] as? String, let key = rows.first else { return ["error": "Choose a group."] }
            let base = "also:" + key
            var place = base
            var n = 1
            while list.rows.contains(where: { $0.id == place || $0.serviceID == place }) {
                n += 1
                place = "\(base)~\(n)"
            }
            groups = [place]
            list.also(key, in: group, as: place)
        case "remove": list.removePlaces(rows)
        case "move":
            if let to = request["before"] as? String { list.move(rows, to: .before(to)) }
            if let to = request["after"] as? String { list.move(rows, to: .after(to)) }
            if let to = request["into"] as? String { list.move(rows, to: .into(to.isEmpty ? nil : to)) }
        case "pin": list.change(rows) { $0.isPinned = request["pinned"] as? Bool ?? true }
        case "fold": list.change(rows) { $0.isFolded = request["folded"] as? Bool ?? true }
        case "name": list.change(rows) { $0.name = request["name"] as? String }
        case "colour": list.change(rows) { $0.colour = request["colour"] as? String }
        case "icon": list.change(rows) { $0.icon = (request["icon"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        case "ungroup": rows.forEach { list.takeApart($0) }
        case "group":
            made += 1
            groups = ["g\(made)"]
            let look = ListRow(id: groups[0], isGroup: true, name: request["name"] as? String, colour: request["colour"] as? String, icon: request["icon"] as? String)
            list.group(rows, as: look)
        default: return ["error": "There is no “\(verb)” for lists."]
        }
        steps[steps.count + 1] = (id, before)
        lists[id] = list
        return ["ok": true, "made": groups]
    }

    private static func said(_ row: ListRow) -> [String: Any] {
        var out: [String: Any] = ["id": row.serviceID ?? row.id, "folded": row.isFolded, "pinned": row.isPinned]
        if !row.isGroup { out["key"] = row.key }
        if row.also != nil { out["also"] = true }
        out["parent"] = row.parent
        out["name"] = row.name
        out["colour"] = row.colour
        out["icon"] = row.icon
        return out
    }
}

@MainActor func reads(_ list: AIList) -> [String] {
    list.arrangement.rows.map { row in
        let name = row.isGroup ? list.name(of: row) : String(row.key.dropFirst(3))
        return String(repeating: "  ", count: list.arrangement.above(row.id).count) + (row.isPinned ? "*" : "") + name
    }
}

@MainActor func firstGroup(_ list: AIList) -> ListRow? { list.arrangement.rows.first { $0.isGroup } }

@MainActor func people(_ names: String..., room: String = "main") -> [ActorSeen] {
    names.map { var one = ActorSeen(id: $0, name: $0, voice: nil, working_on: nil, speaking: false, on_call: true); one.roomID = room; return one }
}

@Suite(.serialized) @MainActor struct AIListTests {
    private let service = ListService()

    private func list(_ ais: [ActorSeen], in place: AIList.Place = .room("main"), kept: UserDefaults? = nil) async throws -> AIList {
        let store = try kept ?? #require(UserDefaults(suiteName: "ai.xdive.ai-list-tests.\(UUID().uuidString)"))
        let list = AIList(store: store) { [service] in try await service.send($0) }
        service.hears.append(list)
        list.go(to: place)
        list.open()
        list.know(ais)
        await list.settled()
        return list
    }

    @Test func thePersonsOrderIsThereAfterARestart() async throws {
        let ais = people("ann", "bo", "cy", "dee")
        let first = try await list(ais)
        #expect(reads(first) == ["ann", "bo", "cy", "dee"])
        first.move(["ai:dee"], to: .before("ai:bo"))
        first.pin(["ai:cy"], true)
        first.group(["ai:ann", "ai:bo"])
        let group = try #require(first.naming)
        first.rename(group, "Writers")
        #expect(reads(first) == ["*cy", "Writers", "  ann", "  bo", "dee"], "it shows before the service answered")
        await first.settled()
        #expect(first.arrangement.row(group)?.name == "Writers", "the group keeps the id the screen knows when the service gives it its own")
        #expect(service.asked.last { $0["op"] as? String == "lists_name" }?["rows"] as? [String] == ["g1"], "and is asked for by its own")

        // Another start of the app, and the AIs come in another order.
        let second = try await list(ais.reversed())
        #expect(reads(second) == ["*cy", "Writers", "  ann", "  bo", "dee"])
    }

    @Test func aNewOneJoinsAtTheEndAndOneWhoLeftKeepsThePlace() async throws {
        let list = try await list(people("ann", "bo", "cy"))
        list.move(["ai:cy"], to: .before("ai:ann"))
        await list.settled()
        list.know(people("ann", "cy", "new"))
        await list.settled()
        let shown = AIListItem.all(list.arrangement, ais: AIList.keyed(people("ann", "cy", "new"))).map(\.id)
        #expect(shown == ["ai:cy", "ai:ann", "ai:new"])
        list.know(people("bo", "ann", "cy", "new"))
        await list.settled()
        #expect(reads(list) == ["cy", "ann", "bo", "new"])
    }

    @Test func aRefusedChangeGoesBack() async throws {
        let list = try await list(people("ann", "bo", "cy"))
        var said: [String] = []
        list.onRefused = { said.append($0) }
        service.refuses = true
        list.move(["ai:cy"], to: .before("ai:ann"))
        #expect(reads(list) == ["cy", "ann", "bo"])
        await list.settled()
        #expect(reads(list) == ["ann", "bo", "cy"] && said == ["There is no row like that in this list."])
        list.group(["ai:ann", "ai:bo"])
        #expect(list.naming != nil)
        await list.settled()
        #expect(reads(list) == ["ann", "bo", "cy"] && list.naming == nil, "a group that was refused isn't there, nor is its name field")
        service.refuses = false
        list.move(["ai:bo"], to: .before("ai:ann"))
        await list.settled()
        #expect(reads(list) == ["bo", "ann", "cy"])
    }

    @Test func whatAnAIDidIsTakenBackWithOnePress() async throws {
        let list = try await list(people("ann", "bo", "cy", "dee"))
        list.move(["ai:dee"], to: .before("ai:ann"))
        await list.settled()
        service.change("group", ["room": "main", "rows": ["ai:ann", "ai:cy"], "name": "One"], by: "Axel", says: "Axel put 2 AIs into “One”")
        await list.settled()
        #expect(reads(list) == ["dee", "One", "  ann", "  cy", "bo"])
        #expect(list.theirStep?.says == "Axel put 2 AIs into “One”")
        list.undoTheirStep()
        await list.settled()
        #expect(reads(list) == ["dee", "ann", "bo", "cy"] && list.theirStep == nil)

        // Something else done, the menu closed, or a step in another list: no line.
        service.change("pin", ["room": "main", "rows": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        await list.settled()
        #expect(list.theirStep != nil)
        list.pin(["ai:bo"], false)
        #expect(list.theirStep == nil)
        await list.settled()
        service.change("pin", ["all": true, "rows": ["ai:bo"], "present": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        await list.settled()
        #expect(list.theirStep == nil, "that was the list of all rooms")
        service.change("pin", ["room": "main", "rows": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        list.close()
        #expect(list.theirStep == nil)
    }

    @Test func allRoomsHaveAnOrderOfTheirOwn() async throws {
        let main = people("ann", "bo"), studio = people("cy", room: "studio")
        let list = try await list(main)
        list.move(["ai:bo"], to: .before("ai:ann"))
        await list.settled()
        list.go(to: .allRooms)
        list.know(main + studio)
        await list.settled()
        #expect(reads(list) == ["ann", "bo", "cy"])
        list.group(["ai:cy", "ai:ann"])
        await list.settled()
        #expect(reads(list) == ["bo", "cy & ann", "  cy", "  ann"])
        list.go(to: .room("main"))
        list.know(main)
        await list.settled()
        #expect(reads(list) == ["bo", "ann"])
    }

    @Test func itAsksOnlyWhileTheMenuIsOpen() async throws {
        let list = try await list(people("ann", "bo"))
        list.close()
        let before = service.asked.count
        service.change("pin", ["room": "main", "rows": ["ai:bo"], "present": ["ai:ann", "ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        list.know(people("ann", "bo", "cy"))
        await list.settled()
        #expect(service.asked.count == before)
        list.open()
        await list.settled()
        #expect(reads(list) == ["*bo", "ann", "cy"])
        #expect(list.theirStep?.says == "Axel pinned 1 AI", "what happened while it was closed is said when it opens")
    }

    @Test func aReadyMadeGroupIsRealOnceSomebodyIsInIt() async throws {
        let all = ReadyMadeGroup.all
        #expect(all.map(\.name) == ["Favorites", "Working on it", "Resting"])
        #expect(all.allSatisfy { $0.icon != nil && $0.colour != nil && $0.says?.isEmpty == false })
        let list = try await list(people("ann", "bo"))
        #expect(list.offers == all)
        #expect(list.groups.map(\.name) == all.map(\.name), "a menu has them, too")
        list.drag.drop(["ai:bo"], .into(AIList.offerID(all[0])))
        #expect(list.offers == Array(all.dropFirst()))
        await list.settled()
        #expect(reads(list) == ["ann", "Favorites", "  bo"] && list.offers == Array(all.dropFirst()))
        let row = try #require(firstGroup(list))
        #expect(row.colour == all[0].colour && row.icon == all[0].icon)
        // Taken apart, it is offered again. Put away, it never is.
        list.takeApart(row.id)
        await list.settled()
        #expect(list.offers == all)
        list.putAway(all[1].id)
        #expect(list.offers.map(\.id) == [all[0].id, all[2].id])
    }

    /// A long tidying up. What was asked, and how the list read here after each thing, is written down, and
    /// `proof/menu-lists.py` asks the real service the same: it must end up with the same list each time.
    @Test func whatIsShownIsWhatTheServiceMakesOfIt() async throws {
        let ais = people("a", "b", "c", "d", "e", "f", "g", "h")
        let list = try await list(ais)
        var written: [String] = []
        func then(_ change: () -> Void) async throws {
            let before = service.asked.count
            change()
            let shown = reads(list)
            await list.settled()
            #expect(reads(list) == shown, "the answer moved something")
            #expect(service.asked.count > before)
            let asked = service.asked.dropFirst(before).filter { $0["op"] as? String != "lists_show" }
            written.append(String(decoding: try JSONSerialization.data(withJSONObject: ["asked": Array(asked), "reads": reads(list)], options: .sortedKeys), as: UTF8.self))
        }
        func group(_ name: String) -> String { list.arrangement.rows.first { $0.name == name }?.id ?? name }
        try await then { list.move(["ai:e"], to: .before("ai:b")) }
        try await then { list.pin(["ai:g", "ai:c"], true) }
        try await then { list.group(["ai:a", "ai:d"]) }
        try await then { list.rename(group("a & d"), "One") }
        try await then { list.drag.drop(["ai:f"], .into(group("One"))) }
        try await then { list.drag.drop(["ai:h"], .onto("ai:b")) }
        try await then { list.drag.drop([group("b & h")], .into(group("One"))) }
        try await then { list.fold(group("One"), false) }
        try await then { list.also("ai:a", in: group("b & h")) }
        let extra = try #require(list.arrangement.rows.first { $0.also == "ai:a" })
        try await then { list.drag.drop([extra.id], .before("ai:b")) }
        #expect(service.asked.last { $0["op"] as? String == "lists_move" }?["rows"] as? [String] == ["also:ai:a"])
        try await then { list.removePlace(extra.id) }
        #expect(service.asked.last { $0["op"] as? String == "lists_remove" }?["rows"] as? [String] == ["also:ai:a"])
        try await then { list.also("ai:d", in: group("b & h")) }
        try await then { list.takeOut(["ai:d"]) }
        #expect(list.arrangement.row("ai:d")?.parent == group("b & h"))
        try await then { list.move(["ai:d"], to: .after("ai:g")) }
        try await then { list.takeOut(["ai:h"]) }
        try await then { list.move(["ai:e"], to: .before("ai:f")) }
        try await then { list.drag.drop(["ai:h"], .into(AIList.offerID(ReadyMadeGroup.all[2]))) }
        try await then { list.colour(group("One"), "#14A5A5") }
        try await then { list.icon(group("One"), "leaf.fill") }
        try await then { list.pin([group("One")], true) }
        try await then { list.takeOut(["ai:a"]) }
        try await then { list.step("ai:d", by: -1) }
        try await then { list.pin(["ai:c"], false) }
        try await then { list.takeApart(group("One")) }
        #expect(!list.arrangement.rows.contains { $0.name == "One" } && Set(list.arrangement.rows.filter { !$0.isGroup }.map(\.id)).count == 8)
        if let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] {
            try written.joined(separator: "\n").write(toFile: "\(folder)/asked.jsonl", atomically: true, encoding: .utf8)
        }
    }

    @Test func eachPlaceHasATileAndTheGroupCountsEachAIOnce() async throws {
        let ais = people("ann", "bo")
        let list = try await list(ais)
        list.group(["ai:ann"])
        let one = try #require(list.naming)
        list.group(["ai:bo"])
        let two = try #require(list.naming)
        list.move([two], to: .into(one))
        list.fold(one, false)
        list.fold(two, false)
        list.also("ai:ann", in: two)
        let extra = try #require(list.arrangement.rows.first { $0.also == "ai:ann" })
        #expect(list.arrangement.rows.filter { $0.key == extra.key }.compactMap(\.parent) == [one, two])
        await list.settled()
        #expect(list.arrangement.row(extra.id)?.parent == two)
        let items = AIListItem.all(list.arrangement, ais: AIList.keyed(ais), needing: ["ann"])
        let ids = items.map(\.id)
        #expect(Set(ids).count == items.count && ids.contains(extra.id) && ids.contains("ai:ann"))
        #expect(items.map { $0.forDragging(length: 100).id } == ids)
        guard case .group(let outer) = items[0] else { Issue.record("No outer group"); return }
        #expect(outer.members.map(\.id) == ["ann", "bo"] && outer.needs)
        list.choose(one, adding: false, through: false, of: ids)
        #expect(list.chosenAIs == ["ai:ann", "ai:bo"])
        list.choose(extra.id, adding: false, through: false, of: ids)
        #expect(list.chosenAIs == ["ai:ann"])
        service.refuses = true
        list.removePlace("ai:ann")
        #expect(list.arrangement.row("ai:ann")?.parent == two && list.arrangement.row(extra.id) == nil)
        await list.settled()
        #expect(list.arrangement.row("ai:ann")?.parent == one && list.arrangement.row(extra.id)?.parent == two)
        service.refuses = false
        list.takeApart(two)
        #expect(list.arrangement.rows.filter { $0.key == "ai:ann" }.count == 1)
        await list.settled()
        #expect(list.arrangement.row("ai:ann")?.parent == one)
        service.refuses = true
        list.removePlace("ai:bo")
        await list.settled()
        #expect(list.arrangement.row("ai:bo")?.parent == one)
    }

    @Test func aPlaceAtTheTopCanGiveWayToOneInAGroup() async throws {
        let list = try await list(people("a", "b"))
        list.group(["ai:b"])
        let group = try #require(list.naming)
        list.also("ai:a", in: group)
        list.also("ai:a", in: group)
        list.removePlace("ai:a")
        #expect(list.arrangement.row("ai:a")?.parent == group)
        await list.settled()
        #expect(service.asked.filter { $0["op"] as? String == "lists_also" }.count == 1)
        #expect(service.asked.last { $0["op"] as? String == "lists_remove" }?["rows"] as? [String] == ["ai:a"])
        #expect(list.arrangement.rows.filter { $0.key == "ai:a" }.map(\.parent) == [group])
    }

    @Test func removingAPromotedTileNamesItsActualRow() async throws {
        let list = try await list(people("a", "b", "c"))
        for key in ["ai:a", "ai:b", "ai:c"] { list.group([key]) }
        await list.settled()
        let groups = list.arrangement.rows.filter(\.isGroup).map(\.id)
        list.also("ai:a", in: groups[1])
        list.also("ai:a", in: groups[2])
        list.removePlace("ai:a")
        await list.settled()
        #expect(list.arrangement.row("ai:a")?.parent == groups[1])
        list.removePlace("ai:a")
        #expect(list.arrangement.row("ai:a")?.parent == groups[2])
        await list.settled()
        #expect(service.asked.last { $0["op"] as? String == "lists_remove" }?["rows"] as? [String] == ["also:ai:a"])
        #expect(list.arrangement.row("ai:a")?.parent == groups[2])
    }

    @Test func anExtraPlaceNeverTakesTheHelpers() async throws {
        let list = try await list(withHelpers)
        list.group(["ai:t3:bo"])
        let group = try #require(list.naming)
        list.fold(group, false)
        await list.settled()
        service.refuses = true
        list.also("ai:t3:Nova", in: group)
        #expect(list.arrangement.inside(group).count == 2)
        await list.settled()
        #expect(list.arrangement.inside(group).count == 1)
        service.refuses = false
        list.also("ai:t3:Nova", in: group)
        await list.settled()
        #expect(list.arrangement.inside(group).map(\.key) == ["ai:t3:bo","ai:t3:Nova"])
        #expect(list.arrangement.inside(AIArrangement.nest + "ai:t3:Nova").count == 7)
        list.takeApart(group)
        await list.settled()
        #expect(!list.arrangement.rows.contains { $0.also != nil })
    }

    @Test func choosingSeveral() async throws {
        let list = try await list(people("ann", "bo", "cy", "dee"))
        let shown = list.arrangement.rows.map(\.id)
        list.choose("ai:bo", adding: false, through: false, of: shown)
        list.choose("ai:dee", adding: false, through: true, of: shown)
        #expect(list.chosen == ["ai:bo", "ai:cy", "ai:dee"])
        list.choose("ai:cy", adding: true, through: false, of: shown)
        #expect(list.chosen == ["ai:bo", "ai:dee"])
        list.group(["ai:bo", "ai:dee"])
        await list.settled()
        #expect(reads(list) == ["ann", "bo & dee", "  bo", "  dee", "cy"])
        list.takeOut(["ai:bo", "ai:dee"])
        #expect(reads(list) == ["ann", "bo & dee", "bo", "dee", "cy"])
        #expect(list.stepBack() && list.naming == nil && !list.chosen.isEmpty, "Escape ends one thing at a time")
        #expect(list.stepBack() && list.chosen.isEmpty)
        #expect(!list.stepBack(), "then the menu may close")
    }

    /// Nova, six helpers it started, and two others.
    private var withHelpers: [ActorSeen] {
        var ais = people("ann", "Nova", "bo", "h1", "h2", "h3", "h4", "h5", "h6")
        for index in ais.indices { ais[index].canonicalKey = "t3:\(ais[index].name)" }
        for index in 3..<9 { ais[index].parent = "t3:Nova" }
        return ais
    }

    private func shown(_ list: AIList, needing: Set<String> = []) -> [AIListItem] {
        AIListItem.all(list.arrangement, ais: AIList.keyed(withHelpers), needing: needing).filter { if case .end = $0 { return false } else { return true } }
    }

    @Test func aChatWithSixHelpersIsOneRowThatOpensToSeven() async throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.ai-list-tests.\(UUID().uuidString)"))
        let nest = AIArrangement.nest + "ai:t3:Nova"
        var list = try await list(withHelpers, kept: store)
        #expect(shown(list, needing: ["h4"]).map(\.id) == ["ai:t3:ann", nest, "ai:t3:bo"], "one row for the seven, folded at first")
        guard case .group(let group) = shown(list, needing: ["h4"])[1] else { return #expect(Bool(false), "it is no group") }
        #expect(list.name(of: group.row) == "Nova and 6 helpers" && group.needs, "its dot doesn't hide who waits")
        #expect(list.groups.map(\.name) == ReadyMadeGroup.all.map(\.name), "it is no group of the person's")
        let asked = service.asked.count
        list.fold(nest, false)
        let open = ["ai:t3:ann", nest, "ai:t3:Nova"] + (1...6).map { "ai:t3:h\($0)" } + ["ai:t3:bo"]
        #expect(shown(list).map(\.id) == open)
        #expect(service.asked.count == asked, "nothing the service has to know")

        // Another start of the app, and the AIs come in another order.
        list = try await self.list(withHelpers.reversed(), kept: store)
        #expect(Set(shown(list).map(\.id)) == Set(open) && shown(list).count == open.count)
        list.fold(nest, true)
        list = try await self.list(withHelpers, kept: store)
        #expect(shown(list).map(\.id) == ["ai:t3:ann", nest, "ai:t3:bo"])
    }

    @Test func aHelperTakenOutStaysWhereItWasPut() async throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.ai-list-tests.\(UUID().uuidString)"))
        let nest = AIArrangement.nest + "ai:t3:Nova"
        var list = try await list(withHelpers, kept: store)
        list.fold(nest, false)
        list.drag.drop(["ai:t3:h3"], .before("ai:t3:ann"))
        await list.settled()
        list.fold(nest, true)
        #expect(shown(list).map(\.id) == ["ai:t3:h3", "ai:t3:ann", nest, "ai:t3:bo"])
        #expect(shown(list).compactMap { if case .group(let group) = $0 { return list.name(of: group.row) } else { return nil } } == ["Nova and 5 helpers"])
        list = try await self.list(withHelpers, kept: store)
        #expect(shown(list).map(\.id) == ["ai:t3:h3", "ai:t3:ann", nest, "ai:t3:bo"], "after a restart, too")
        // Everybody else moves around them, and among them only they do.
        list.drag.drop(["ai:t3:bo"], .before("ai:t3:h2"))
        list.drag.drop([nest], .before("ai:t3:h3"))
        await list.settled()
        #expect(shown(list).map(\.id) == [nest, "ai:t3:h3", "ai:t3:ann", "ai:t3:bo"])
        #expect(list.wayBack("ai:t3:h3")?.name == "Nova" && list.wayBack("ai:t3:h2") == nil)
        list.drag.drop(["ai:t3:h3"], .into(nest))
        await list.settled()
        #expect(shown(list).map(\.id) == [nest, "ai:t3:ann", "ai:t3:bo"], "dropped on it, it is back")
        // A refused one goes back by itself.
        service.refuses = true
        list.move(["ai:t3:h1"], to: .after("ai:t3:bo"))
        #expect(shown(list).count == 4)
        await list.settled()
        #expect(shown(list).map(\.id) == [nest, "ai:t3:ann", "ai:t3:bo"])
        service.refuses = false
        // It is pinned and grouped as the AI it stands for, and its helpers come along.
        list.pin([nest], true)
        list.group([nest, "ai:t3:bo"])
        await list.settled()
        let group = try #require(list.arrangement.rows.first { $0.isGroup && $0.starter == nil })
        #expect(list.name(of: group) == "Nova & bo" && list.arrangement.inside(group.id).filter { !$0.isGroup }.count == 8)
        list.takeApart(nest)
        #expect(!list.arrangement.rows.contains { $0.starter != nil }, "taken apart, they are all on their own")
    }

    @Test func aGroupNeverGoesIntoItself() {
        var all = AIArrangement(["a", "b", "c"].map { ListRow(id: $0, isGroup: false) })
        all.group(["a"], as: ListRow(id: "outer", isGroup: true))
        all.group(["b"], as: ListRow(id: "inner", isGroup: true))
        all.move(["inner"], to: .into("outer"))
        #expect(all.rows.map(\.id) == ["outer", "a", "inner", "b", "c"])
        let before = all
        all.move(["outer"], to: .into("inner"))
        #expect(all == before)
        #expect(all.above("b") == ["inner", "outer"] && all.inside("outer").map(\.id) == ["a", "inner", "b"])
        all.takeApart("outer")
        #expect(all.rows.map(\.id) == ["a", "inner", "b", "c"] && all.above("b") == ["inner"])
    }

    @Test func twoRowsWithTheSameKeyAreOne() {
        var all = AIArrangement(["a", "b", "a", "c"].map { ListRow(id: $0, isGroup: false) })
        all.move(["c"], to: .before("a"))
        #expect(all.nesting(["b": "a"], apart: [], opened: ["a"]).rows.map(\.id) == ["c", AIArrangement.nest + "a", "a", "b"])
    }

    @Test func aGroupSaysWhoIsInItAndWhoWaits() {
        var all = AIArrangement(["ai:ann", "ai:bo", "ai:cy"].map { ListRow(id: $0, isGroup: false) })
        all.group(["ai:bo"], as: ListRow(id: "inner", isGroup: true, isFolded: true))
        all.group(["ai:ann", "inner"], as: ListRow(id: "outer", isGroup: true, isFolded: true))
        let ais = AIList.keyed(people("ann", "bo", "cy"))
        func groups(_ items: [AIListItem]) -> [GroupInside] { items.compactMap { if case .group(let group) = $0 { return group } else { return nil } } }
        let folded = AIListItem.all(all, ais: ais, needing: ["bo"])
        #expect(folded.map(\.id) == ["outer", "ai:cy"])
        #expect(groups(folded)[0].members.map(\.id) == ["ann", "bo"] && groups(folded)[0].needs)
        all.change(["outer"]) { $0.isFolded = false }
        let open = AIListItem.all(all, ais: ais, needing: ["bo"])
        #expect(open.map(\.id) == ["outer", "ai:ann", "inner", "end:outer", "ai:cy"])
        #expect(AIListItem.all(all, ais: AIList.keyed(people("cy")), hidesEmpty: true).map(\.id) == ["ai:cy"])
    }

    @Test func theSearchFindsANameAChatAnAppAndARoom() {
        var ann = people("ann")[0]
        ann.sessionTitle = "Fix the login page"
        ann.harnessId = "t3-code"
        let words = AIWholeList.words(of: ann, room: "Studio")
        for wanted in ["ann", "login", "t3 code", "studio"] { #expect(words.contains(wanted)) }
        #expect(!words.contains("bo"))
    }
}

/// What a pointer means, counted without a window. Tiles are 100 long with 10 between them.
@Suite struct ReorderSpotsTests {
    private typealias Row = ReorderRow<String>
    private let look = 0.3

    private func spots(_ rows: [Row]) -> ReorderSpots<String> { ReorderSpots(rows: rows, held: 100, spacing: 10, beside: CGFloat(look)) }
    private func things(_ ids: String...) -> [Row] { ids.map { Row(id: $0, kind: .thing, length: 100) } }

    @Test func theOthersMakeRoomOnlyOncePassed() {
        let spots = spots(things("b", "c"))  // "a" is held, its place is first: b starts at 110
        func at(_ point: CGFloat, gap: Int = 0) -> [Int?] { let meaning = spots.meaning(of: point, gap: gap) { _ in true }; return [meaning.gap, meaning.over] }
        #expect(at(50) == [0, nil])
        #expect(at(120) == [0, nil], "the near end of b: a is already before it")
        #expect(at(160) == [0, 0], "its middle: b holds still, so that it can be held")
        #expect(at(190) == [1, nil], "past it")
        #expect(at(190, gap: 1) == [1, nil], "and it stays there")
        #expect(at(900) == [2, nil] && at(-50, gap: 2) == [0, nil])
        #expect(spots.start(ofGap: 1) == 110 && spots.starts(gap: 1) == [0, 220])
    }

    @Test func insideAndOutsideOfAnOpenGroup() {
        let rows = [Row(id: "g", kind: .group, length: 60), Row(id: "m", kind: .thing, parent: "g", length: 100), Row(id: "end", kind: .end, parent: "g", length: 0)] + things("z")
        let spots = spots(rows)
        #expect(spots.spot(gap: 0, isPinned: false) == .before("g"))
        #expect(spots.spot(gap: 1, isPinned: false) == .before("m"))
        #expect(spots.spot(gap: 2, isPinned: false) == .after("m"), "before the end is inside")
        #expect(spots.spot(gap: 3, isPinned: false) == .before("z"), "after it is outside")
        #expect(spots.spot(gap: 4, isPinned: false) == .after("z"))
        let empty = self.spots([Row(id: "g", kind: .group, length: 60), Row(id: "end", kind: .end, parent: "g", length: 0)])
        #expect(empty.spot(gap: 1, isPinned: false) == .into("g") && empty.spot(gap: 2, isPinned: false) == .after("g"))
    }

    @Test func besideAPinnedOne() {
        let rows = [Row(id: "p", kind: .thing, isPinned: true, length: 100)] + things("a")
        #expect(spots(rows).spot(gap: 0, isPinned: false) == .before("p"), "in front of a pinned one is among the pinned ones")
        #expect(spots(rows).spot(gap: 1, isPinned: false) == .before("a"))
        #expect(spots(rows).spot(gap: 1, isPinned: true) == .after("p"), "it stays pinned")
        #expect(spots([rows[0]]).spot(gap: 1, isPinned: false) == .into(nil), "it stays unpinned")
    }

    @Test func nothingGoesBesideWhatIsOnlyOffered() {
        let spots = spots(things("a") + [Row(id: "offer", kind: .offer, length: 100)])
        let meaning = spots.meaning(of: 250, gap: 0) { _ in true }
        #expect(meaning.gap == 0 && meaning.over == 1)
        let beyond = spots.meaning(of: 900, gap: 0) { _ in true }
        #expect(beyond.gap == 1 && beyond.over == nil)
        #expect(spots.spot(gap: 1, isPinned: false) == .after("a"))
    }
}
