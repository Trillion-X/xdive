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
    private var steps: [Int: (list: String, before: AIArrangement, after: AIArrangement)] = [:]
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
        case "redo":
            guard let step = request["step"] as? Int, let was = steps[step] else { return ["error": "That step can't be done again."] }
            lists[was.list] = was.after
            return ["ok": true, "step": step]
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
        case "close": list.change(rows) { $0.isClosed = request["closed"] as? Bool ?? true }
        case "name": list.change(rows) { $0.name = request["name"] as? String }
        case "says": list.change(rows) { $0.says = (request["says"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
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
        steps[steps.count + 1] = (id, before, list)
        lists[id] = list
        return ["ok": true, "made": groups, "step": steps.count, "says": "\(by) \(verb)"]
    }

    private static func said(_ row: ListRow) -> [String: Any] {
        var out: [String: Any] = ["id": row.serviceID ?? row.id, "closed": row.isClosed, "pinned": row.isPinned]
        if !row.isGroup { out["key"] = row.key }
        if row.also != nil { out["also"] = true }
        out["parent"] = row.parent
        out["name"] = row.name
        out["says"] = row.says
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
        let visible = shown(list, people("ann", "cy", "new")).map(\.id)
        #expect(visible == ["ai:cy", "ai:ann", "ai:new"])
        list.know(people("bo", "ann", "cy", "new"))
        await list.settled()
        #expect(reads(list) == ["cy", "ann", "bo", "new"])
    }

    /// A program that starts anew is told last. Pinning somebody else once sent it to the end of the list.
    @Test func whoGoesAndComesBackStandsWhereTheyStood() async throws {
        let list = try await list(people("ann", "bo", "cy"))
        list.know(people("bo", "cy"))
        list.know(people("bo", "cy", "ann"))
        list.pin(["ai:cy"], true)
        await list.settled()
        #expect(reads(list) == ["*cy", "ann", "bo"])
        #expect(service.asked.last?["present"] as? [String] == ["ai:ann", "ai:bo", "ai:cy"], "the service hears the order on the screen")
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
        #expect(list.lastStep?.says == "Axel put 2 AIs into “One”")
        list.undoLastStep()
        await list.settled()
        #expect(reads(list) == ["dee", "ann", "bo", "cy"] && list.lastStep == nil)

        // Something else done, the menu closed, or a step in another list: no line.
        service.change("pin", ["room": "main", "rows": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        await list.settled()
        #expect(list.lastStep != nil)
        list.pin(["ai:bo"], false)
        #expect(list.lastStep == nil)
        await list.settled()
        service.change("pin", ["all": true, "rows": ["ai:bo"], "present": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        await list.settled()
        #expect(list.lastStep?.says.hasPrefix("Axel") != true, "that was the list of all rooms")
        service.change("pin", ["room": "main", "rows": ["ai:bo"]], by: "Axel", says: "Axel pinned 1 AI")
        list.close()
        #expect(list.lastStep == nil)
    }

    @Test func whatThePersonDidIsTakenBackAndDoneAgain() async throws {
        let list = try await list(people("ann", "bo", "cy", "dee", "eve"))
        list.group(["ai:ann", "ai:bo"])
        await list.settled()
        list.naming = nil
        list.group(["ai:cy"])
        await list.settled()
        list.naming = nil
        let groups = list.arrangement.rows.filter(\.isGroup).map(\.id)
        let before = reads(list)

        // A whole group into another one, then one AI.
        list.dropped([groups[0]], at: .into(groups[1]))
        list.dropped(["ai:dee"], at: .into(groups[1]))
        await list.settled()
        let after = reads(list)
        #expect(after.contains("    ann") && after.contains("  dee"), "\(after)")
        #expect(list.lastStep?.says == "You move")

        #expect(list.takeBack() && list.takeBack())
        await list.settled()
        #expect(reads(list) == before && list.lastStep == nil)
        // Closed and opened in between.
        list.close()
        list.open()
        await list.settled()
        #expect(list.takeBack(again: true) && list.takeBack(again: true))
        await list.settled()
        #expect(reads(list) == after && list.lastStep?.says == "You move")
        #expect(!list.takeBack(again: true), "nothing is left to do again")

        // The button does the same as the keys, and something new ends what could be done again.
        list.undoLastStep()
        await list.settled()
        #expect(list.arrangement.row("ai:dee")?.parent == nil)
        list.move(["ai:eve"], to: .before("ai:dee"))
        #expect(list.takeBack(), "right away, before the service has answered")
        await list.settled()
        #expect(list.arrangement.siblings(of: nil).suffix(2) == ["ai:dee", "ai:eve"])
        #expect(list.takeBack(again: true))
        await list.settled()
        #expect(!list.takeBack(again: true))
    }

    @Test func takingBackStaysInItsListAndANameSaysNothing() async throws {
        let list = try await list(people("ann", "bo"))
        #expect(!list.takeBack() && !list.takeBack(again: true))
        list.move(["ai:bo"], to: .before("ai:ann"))
        await list.settled()
        list.go(to: .allRooms)
        await list.settled()
        #expect(!list.takeBack() && list.lastStep == nil, "that was in another list")
        list.pin(["ai:bo"], true)
        await list.settled()
        #expect(list.lastStep == nil && list.takeBack(), "a pin shows where it is, and goes back too")
    }

    @Test func aHelperGoesBackToTheOneThatStartedIt() async throws {
        var ais = people("ann", "helper", "cy")
        ais[1].parent = "ann"
        let list = try await list(ais)
        let before = reads(list)
        list.move(["ai:helper"], to: .after("ai:cy"))
        await list.settled()
        let after = reads(list)
        #expect(after != before)
        list.takeBack()
        await list.settled()
        #expect(reads(list) == before)
        list.takeBack(again: true)
        await list.settled()
        #expect(reads(list) == after)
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
        #expect(list.lastStep?.says == "Axel pinned 1 AI", "what happened while it was closed is said when it opens")
    }

    @Test func aReadyMadeGroupIsRealOnceSomebodyIsInIt() async throws {
        let all = ReadyMadeGroup.all
        #expect(all.map(\.name) == ["Favorites", "Working on it", "Resting"])
        #expect(all.allSatisfy { $0.icon != nil && $0.colour != nil && $0.says?.isEmpty == false })
        let list = try await list(people("ann", "bo"))
        #expect(list.offers == all)
        #expect(list.groups.isEmpty)
        list.names.drop(["ai:bo"], .into(AIList.offerID(all[0])))
        #expect(list.offers == Array(all.dropFirst()))
        await list.settled()
        #expect(reads(list) == ["ann", "Favorites", "  bo"] && list.offers == Array(all.dropFirst()))
        let row = try #require(firstGroup(list))
        #expect(row.colour == all[0].colour && row.icon == all[0].icon)
        #expect(list.groups.map(\.name) == ["Favorites"])
        // Taken apart, it is offered again.
        list.takeApart(row.id)
        await list.settled()
        #expect(list.offers == all)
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
        try await then { list.names.drop(["ai:f"], .into(group("One"))) }
        try await then { list.names.drop(["ai:h"], .onto("ai:b")) }
        try await then { list.names.drop([group("b & h")], .into(group("One"))) }
        try await then { list.also("ai:a", in: group("b & h")) }
        let extra = try #require(list.arrangement.rows.first { $0.also == "ai:a" })
        try await then { list.names.drop([extra.id], .before("ai:b")) }
        #expect(service.asked.last { $0["op"] as? String == "lists_move" }?["rows"] as? [String] == ["also:ai:a"])
        try await then { list.removePlace(extra.id) }
        #expect(service.asked.last { $0["op"] as? String == "lists_remove" }?["rows"] as? [String] == ["also:ai:a"])
        try await then { list.also("ai:d", in: group("b & h")) }
        try await then { list.takeOut(["ai:d"]) }
        #expect(list.arrangement.row("ai:d")?.parent == group("b & h"))
        try await then { list.move(["ai:d"], to: .after("ai:g")) }
        try await then { list.takeOut(["ai:h"]) }
        try await then { list.move(["ai:e"], to: .before("ai:f")) }
        try await then { list.names.drop(["ai:h"], .into(AIList.offerID(ReadyMadeGroup.all[2]))) }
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
        list.also("ai:ann", in: two)
        let extra = try #require(list.arrangement.rows.first { $0.also == "ai:ann" })
        #expect(list.arrangement.rows.filter { $0.key == extra.key }.compactMap(\.parent) == [one, two])
        await list.settled()
        #expect(list.arrangement.row(extra.id)?.parent == two)
        let items = shown(list, ais, needing: ["ann"])
        let outer = try #require(AIThing.group(one, in: items))
        let inner = try #require(AIThing.group(two, in: items))
        let tiles = outer.things + inner.things
        let ids = tiles.map(\.id)
        #expect(Set(ids).count == tiles.count && ids.contains(extra.id) && ids.contains("ai:ann"))
        let measure = AIRoomsMeasure(width: 424)
        #expect(tiles.map { AIRoomsRow(thing: $0, side: .line, measure: measure).forDragging.id } == ids)
        #expect(outer.everybody.map(\.actor.id) == ["ann", "bo"] && outer.everybody.contains(where: \.needs))
        list.press(group: one)
        #expect(list.hearers == ["ai:ann", "ai:bo"])
        let other = try #require(inner.everybody.first { $0.id == extra.id })
        list.press(ai: other.key)
        #expect(list.hearers == ["ai:ann"])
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

    @Test func aGroupCountsEachAIOnceAcrossItsGroups() async throws {
        let ais = people("Ada", "Boris")
        let list = try await list(ais)
        list.group(["ai:Ada"])
        let art = try #require(list.naming)
        list.group(["ai:Boris"])
        let words = try #require(list.naming)
        list.also("ai:Ada", in: words)
        list.group([art, words])
        let both = try #require(list.naming)
        await list.settled()
        list.press(group: both)
        #expect(list.hearers == ["ai:Ada", "ai:Boris"])
        let group = try #require(AIThing.group(both, in: shown(list, ais)))
        #expect(group.everybody.map(\.key) == list.hearers)
        #expect(group.things.map(\.id) == [art, words])
    }

    @Test func aClosedGroupStaysClosedToNewAIs() async throws {
        let ais = people("Ada", "Boris")
        let list = try await list(ais)
        list.group(["ai:Ada"])
        let group = try #require(list.naming)
        list.close(group, true)
        await list.settled()
        #expect(list.arrangement.row(group)?.isClosed == true)
        let again = try await self.list(ais)
        #expect(firstGroup(again)?.isClosed == true)
    }

    @Test func aSecondPressLetsGoAndCommandAddsOrTakesAway() async throws {
        let list = try await list(people("Ada", "Boris"))
        list.press(ai: "ai:Ada")
        #expect(list.whoHears == .ais(["ai:Ada"]))
        list.press(ai: "ai:Ada")
        #expect(list.whoHears == .everybody)
        list.press(ai: "ai:Ada")
        list.press(ai: "ai:Boris", adding: true)
        #expect(list.goingAlong(with: "ai:Boris") == ["ai:Boris", "ai:Ada"])
        list.press(ai: "ai:Ada", adding: true)
        #expect(list.hearers == ["ai:Boris"])
    }

    @Test func shiftPicksEverybodyBetweenAndEscapeEndsOneThingAtATime() async throws {
        let list = try await list(people("ann", "bo", "cy", "dee"))
        let shown = list.arrangement.rows.map(\.id)
        list.press(ai: "ai:bo")
        list.press(ai: "ai:dee", through: true, of: shown)
        #expect(list.picked == ["ai:bo", "ai:cy", "ai:dee"])
        list.press(ai: "ai:cy", adding: true)
        #expect(list.picked == ["ai:bo", "ai:dee"])
        list.group(["ai:bo", "ai:dee"])
        await list.settled()
        #expect(reads(list) == ["ann", "bo & dee", "  bo", "  dee", "cy"])
        list.takeOut(["ai:bo", "ai:dee"])
        #expect(reads(list) == ["ann", "bo & dee", "bo", "dee", "cy"])
        #expect(list.stepBack() && list.naming == nil && !list.picked.isEmpty, "Escape ends one thing at a time")
        #expect(list.stepBack() && list.picked.isEmpty)
        #expect(!list.stepBack(), "then the menu may close")
    }

    @Test func oneWhoseProgramIsClosedSleepsUntilItHearsThem() {
        var ann = people("ann")[0]
        func sleeps(picked: Bool = false, hears: Bool = false) -> Bool {
            var ai = AIInList(key: "ai:ann", actor: ann, face: ann.id)
            (ai.isPicked, ai.hears) = (picked, hears)
            return ai.rests
        }
        ann.atWork = false
        #expect(sleeps() && !sleeps(picked: true), "it is here, so whoever picks it has its ear")
        ann.rests = true
        #expect(sleeps() && sleeps(picked: true) && !sleeps(picked: true, hears: true))
        (ann.rests, ann.atWork) = (false, true)
        #expect(!sleeps() && !sleeps(picked: true), "woken, it is at work before its program is here")
    }

    /// Nova, six helpers it started, and two others.
    private var withHelpers: [ActorSeen] {
        var ais = people("ann", "Nova", "bo", "h1", "h2", "h3", "h4", "h5", "h6")
        for index in ais.indices { ais[index].canonicalKey = "t3:\(ais[index].name)" }
        for index in 3..<9 { ais[index].parent = "t3:Nova" }
        return ais
    }

    private func shown(_ list: AIList, _ ais: [ActorSeen]? = nil, needing: Set<String> = [], hidesEmpty: Bool = false) -> [AIThing] {
        let here = AIList.keyed(ais ?? withHelpers).map { key, actor in
            var ai = AIInList(key: key, actor: actor, face: actor.id)
            ai.needs = needing.contains(actor.id)
            return ai
        }
        return AIThing.read(list.arrangement, ais: here, name: list.name(of:), hidesEmpty: hidesEmpty)
    }

    @Test func helpersStandUnderTheirAIWithoutFacesOfTheirOwnInTheGroup() async throws {
        let list = try await list(withHelpers)
        let nest = AIArrangement.nest + "ai:t3:Nova"
        #expect(shown(list).map(\.id) == ["ai:t3:ann", nest, "ai:t3:bo"])
        #expect(list.groups.isEmpty)
        list.group([nest, "ai:t3:bo"])
        let group = try #require(list.naming)
        await list.settled()
        let outer = try #require(AIThing.group(group, in: shown(list, needing: ["h4"])))
        #expect(outer.everybody.map(\.actor.id) == ["Nova", "bo"])
        let nova = try #require(outer.everybody.first)
        #expect(nova.helpers.map(\.actor.id) == (1...6).map { "h\($0)" })
        #expect(nova.helpers.filter(\.needs).map(\.actor.id) == ["h4"])
        #expect(list.here(in: group) == ["ai:t3:Nova", "ai:t3:bo"])
        let again = try await self.list(withHelpers.reversed())
        #expect(shown(again).flatMap(\.everybody).first { $0.id == nest }?.helpers.count == 6)
    }

    @Test func aHelperTakenOutStaysWhereItWasPut() async throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.ai-list-tests.\(UUID().uuidString)"))
        let nest = AIArrangement.nest + "ai:t3:Nova"
        var list = try await list(withHelpers, kept: store)
        list.names.drop(["ai:t3:h3"], .before("ai:t3:ann"))
        await list.settled()
        #expect(shown(list).map(\.id) == ["ai:t3:h3", "ai:t3:ann", nest, "ai:t3:bo"])
        #expect(shown(list).flatMap(\.everybody).first { $0.id == nest }?.helpers.count == 5)
        list = try await self.list(withHelpers, kept: store)
        #expect(shown(list).map(\.id) == ["ai:t3:h3", "ai:t3:ann", nest, "ai:t3:bo"], "after a restart, too")
        // Everybody else moves around them, and among them only they do.
        list.names.drop(["ai:t3:bo"], .before("ai:t3:h2"))
        list.names.drop([nest], .before("ai:t3:h3"))
        await list.settled()
        #expect(shown(list).map(\.id) == [nest, "ai:t3:h3", "ai:t3:ann", "ai:t3:bo"])
        #expect(list.wayBack("ai:t3:h3")?.name == "Nova" && list.wayBack("ai:t3:h2") == nil)
        list.names.drop(["ai:t3:h3"], .into(nest))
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
        #expect(all.nesting(["b": "a"], apart: []).rows.map(\.id) == ["c", AIArrangement.nest + "a", "a", "b"])
    }

    @Test func aGroupSaysWhoIsInItAndWhoWaits() async throws {
        let ais = people("ann", "bo", "cy")
        let list = try await list(ais)
        list.group(["ai:bo"])
        let inner = try #require(list.naming)
        list.group(["ai:ann", inner])
        let outer = try #require(list.naming)
        list.naming = nil
        await list.settled()
        let things = shown(list, ais, needing: ["bo"])
        #expect(things.map(\.id) == [outer, "ai:cy"])
        let group = try #require(AIThing.group(outer, in: things))
        #expect(group.everybody.map(\.actor.id) == ["ann", "bo"])
        #expect(group.everybody.filter(\.needs).map(\.actor.id) == ["bo"])
        #expect(group.things.map(\.id) == ["ai:ann", inner])
        #expect(shown(list, people("cy"), hidesEmpty: true).map(\.id) == ["ai:cy"])
        list.press(group: outer)
        list.press(group: inner)
        #expect(list.hearers == ["ai:bo"])
        #expect(list.stepBack() && list.inside == outer)
        #expect(list.stepBack() && list.whoHears == .everybody)
    }

    @Test func theSearchKnowsTheNameChatProgramRoomAndGroup() {
        var ann = people("ann")[0]
        ann.sessionTitle = "Fix the login page"
        ann.harnessId = "t3-code"
        var ai = AIInList(key: AIList.key(of: ann), actor: ann, face: ann.id)
        ai.room = RoomSummary(id: "studio", name: "Studio")
        let words = AIRooms.words(of: ai, groups: ["Writers"])
        for wanted in ["ann", "login", "t3 code", "studio", "writers"] { #expect(words.contains(wanted)) }
        #expect(!words.contains("bo"))
    }

    @Test(arguments: [0, 1, 6, 9, 17, 30, 50], [CGFloat(288), 400])
    func everyFaceFitsAndAnswersAtItsMiddle(_ count: Int, _ width: CGFloat) {
        let crowd = AICrowd(count, width: width)
        #expect(crowd.count == count)
        var places: [CGPoint] = []
        for i in 0..<count {
            let place = crowd.place(i)
            #expect(!places.contains(place))
            places.append(place)
            let face = AIRoomsMeasure.face
            #expect(place.x >= 0 && place.x + face <= width + 0.001)
            #expect(place.y >= 0 && place.y + AICrowd.line <= crowd.height)
            #expect(crowd.face(at: CGPoint(x: place.x + face / 2, y: place.y + AICrowd.line / 2)) == i)
        }
        #expect(crowd.face(at: CGPoint(x: 0, y: crowd.height)) == nil)
        if count == 0 { #expect(crowd.face(at: .zero) == nil) }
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

@Suite(.serialized) @MainActor struct AutoSortAndUnsortedTests {
    /// Not every AI can sort. Whoever lets each chat's own AI do it is told whose chats stay where they are.
    @Test func settingsSaysWhichAIsCanSort() {
        let catalog = HarnessCatalog.load()
        #expect(Set(catalog.filter(\.canSortChats).map(\.id)) == ["claude-code", "codex"])
        #expect(SettingsGeneralPane.sortNote(.eachOwnProvider).hasSuffix("Only Claude and Codex can sort, so chats with other AIs stay where they are."))
        #expect(!SettingsGeneralPane.sortNote(.off).contains("Codex") && !SettingsGeneralPane.sortNote(.onlyProgram("claude-code")).contains("Codex"))
    }

    @Test func sortTogglePersistsAndRevertsOnRefusal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-sort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("capabilities-settings.json")

        var sent: [[String: Any]] = []
        let store = CapabilitiesSettingsStore(fileURL: file) { payload in
            sent.append(payload)
            return ["ok": true]
        }
        #expect(store.newAISortMode == .off)

        /// A busy Mac needs longer than a moment to save it.
        func until(_ isSo: () -> Bool) async throws { for _ in 0..<200 where !isSo() { try await Task.sleep(for: .milliseconds(20)) } }
        store.setNewAISortMode(.eachOwnProvider)
        try await until { sent.count == 1 && CapabilitiesSettingsStore(fileURL: file).newAISortMode == .eachOwnProvider }
        #expect(store.newAISortMode == .eachOwnProvider)
        #expect(CapabilitiesSettingsStore(fileURL: file).newAISortMode == .eachOwnProvider)
        #expect(sent.last?["op"] as? String == "capabilities_set_preferences")
        #expect(sent.last?["new_ais_are_sorted_by"] as? Bool == true)

        store.setNewAISortMode(.onlyProgram("claude-code"))
        try await until { sent.count == 2 && CapabilitiesSettingsStore(fileURL: file).newAISortMode == .onlyProgram("claude-code") }
        #expect(CapabilitiesSettingsStore(fileURL: file).newAISortMode == .onlyProgram("claude-code"))
        #expect(sent.last?["new_ais_are_sorted_by"] as? String == "claude-code")

        // When the service refuses the change, the store rolls back cleanly.
        let refused = CapabilitiesSettingsStore(fileURL: file) { _ in ["ok": false] }
        refused.setNewAISortMode(.off)
        try await until { refused.problem != nil }
        #expect(refused.newAISortMode == .onlyProgram("claude-code"))
        #expect(refused.problem == AppState.notSaved)
    }

    @Test func unsortedFolderUsesKeptServiceIDNeverNameAndRoundTripsDescription() async {
        let service = ListService()
        let list = AIList(store: UserDefaults(suiteName: "ai.xdive.test.unsorted.\(UUID().uuidString)")!, send: service.send)
        list.open()
        list.know(people("ann", "bo"))
        await list.settled()

        #expect(list.unsortedCount == 0)
        #expect(list.unsortedID == nil)

        // A person's own folder named “Not sorted yet” is never taken without the service giving its id.
        list.group(["ai:ann"])
        await list.settled()
        let ownGroupID = try! #require(firstGroup(list)?.id)
        list.rename(ownGroupID, "Not sorted yet")
        list.describe(ownGroupID, "My own folder")
        await list.settled()
        #expect(list.unsortedID == nil)
        #expect(list.arrangement.row(ownGroupID)?.says == "My own folder")

        // Once the service gives a kept id, renaming that folder keeps it as the unsorted folder.
        list.heardGap(["type": "lists:gap_detected", "list": "ais-main", "open_count": 2, "unsorted_group_id": ownGroupID])
        await list.settled()
        #expect(list.openGapCount == 2)
        #expect(list.unsortedCount == 2)
        #expect(list.unsortedID == ownGroupID)

        list.rename(ownGroupID, "Waiting Room")
        await list.settled()
        #expect(list.unsortedID == ownGroupID)

        // Display names never leak raw ids.
        #expect(SettingsGeneralPane.sortProgramDisplayName("claude-code") == "Claude")
        #expect(SettingsGeneralPane.sortProgramDisplayName("codex") == "Codex")
        #expect(SettingsGeneralPane.sortProgramDisplayName("gemini-cli") == "Gemini CLI")
        #expect(SettingsGeneralPane.sortProgramDisplayName("custom-local-tool") == "Custom Local Tool")

        // Settings search matches the new words and not the old internal name.
        #expect(SettingsView.Pane.matching("sort new chats").contains(.general))
        #expect(SettingsView.Pane.matching("not sorted yet").contains(.general))
        #expect(!SettingsView.Pane.matching("incubator").contains(.general))
    }

    @Test func sortingOffHidesUnsortedLineWhileKeepingFolderAndChats() async {
        let service = ListService()
        let list = AIList(store: UserDefaults(suiteName: "ai.xdive.test.sorting-off.\(UUID().uuidString)")!, send: service.send)
        list.open()
        list.know(people("ann", "bo"))
        await list.settled()

        list.group(["ai:ann"])
        await list.settled()
        let unsortedID = try! #require(firstGroup(list)?.id)

        // Off by default: the unsorted line stays hidden even when the folder holds a chat and gaps exist.
        list.heardGap(["type": "lists:gap_detected", "list": "ais-main", "open_count": 3, "unsorted_group_id": unsortedID])
        await list.settled()
        #expect(!list.sortingOn)
        #expect(list.unsortedLine == nil)
        #expect(list.unsortedID == unsortedID)

        // Switched on: the line appears with the waiting count.
        list.heardGap(["type": "lists:gap_detected", "event": "ORG_SORTING_CHANGED", "sorting_on": true])
        await list.settled()
        #expect(list.sortingOn)
        #expect(list.unsortedLine == "3 chats aren't sorted yet")

        // Singular wording when 1 chat is waiting.
        list.heardGap(["type": "lists:gap_detected", "list": "ais-main", "open_count": 1, "unsorted_group_id": unsortedID])
        await list.settled()
        #expect(list.unsortedLine == "1 chat isn't sorted yet")

        // Switched off: the line goes away while the folder and chats remain.
        list.heardGap(["type": "lists:gap_detected", "event": "ORG_SORTING_CHANGED", "sorting_on": false])
        await list.settled()
        #expect(!list.sortingOn)
        #expect(list.unsortedLine == nil)
        #expect(list.unsortedID == unsortedID)
        #expect(list.arrangement.row("ai:ann")?.parent == unsortedID)
    }

    @Test func xDiveSortStepShowsUndoAndSupportsRedo() async {
        let service = ListService()
        let list = AIList(store: UserDefaults(suiteName: "ai.xdive.test.sort-undo.\(UUID().uuidString)")!, send: service.send)
        service.hears.append(list)
        list.open()
        list.know(people("ann", "bo", "cy"))
        await list.settled()

        list.pin(["ai:cy"], true)
        await list.settled()

        // A round sorted by xDive arrives as one step with plain words and an Undo button.
        service.change("group", ["room": "main", "rows": ["ai:ann", "ai:bo"], "name": "Films"], by: "xDive", says: "xDive sorted 2 chats")
        await list.settled()
        #expect(list.lastStep?.says == "xDive sorted 2 chats")

        list.undoLastStep()
        await list.settled()
        #expect(list.lastStep == nil)
        #expect(list.arrangement.row("ai:cy")?.isPinned == true)

        // Redo brings the undone sort step back.
        #expect(list.takeBack(again: true))
        await list.settled()
        #expect(list.lastStep?.says == "xDive sorted 2 chats")
    }

    @Test func anOlderWindowChangesOnlyTheSettingThatWasPressed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-sort-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("capabilities-settings.json")
        CapabilitiesSettingsStore(fileURL: file).setNewAISortMode(.eachOwnProvider)
        let older = CapabilitiesSettingsStore(fileURL: file)
        CapabilitiesSettingsStore(fileURL: file).setNewAISortMode(.off)

        older.setLivestreamQuietMode(false)
        let now = CapabilitiesSettingsStore(fileURL: file)
        #expect(now.newAISortMode == .off, "the camera's switch in an older window doesn't switch sorting on again")
        #expect(now.livestreamCameraQuietMode == false)
    }

    @Test func theKeysTakeBackWhatStandsUnderTheList() async {
        let service = ListService()
        let list = AIList(store: UserDefaults(suiteName: "ai.xdive.test.sort-keys.\(UUID().uuidString)")!, send: service.send)
        service.hears.append(list)
        list.open()
        list.know(people("ann", "bo", "cy"))
        await list.settled()
        list.pin(["ai:cy"], true)
        await list.settled()
        service.change("group", ["room": "main", "rows": ["ai:ann", "ai:bo"], "name": "Films"], by: "xDive", says: "xDive sorted 2 chats")
        await list.settled()

        #expect(list.takeBack())
        await list.settled()
        #expect(list.lastStep == nil && list.arrangement.row("ai:cy")?.isPinned == true, "the sorting went back, the pin stays")
        #expect(list.takeBack(again: true))
        await list.settled()
        #expect(list.lastStep?.says == "xDive sorted 2 chats")
        #expect(list.takeBack())
        await list.settled()
        #expect(list.takeBack(), "then the person's own last step")
        await list.settled()
        #expect(list.arrangement.row("ai:cy")?.isPinned != true)
    }
}
