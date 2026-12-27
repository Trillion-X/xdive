import Foundation
import Testing
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// A message never goes to more AIs than the field says. To the service an empty list is everybody, so somebody who was
/// chosen and isn't there may never become one.
@Suite(.serialized) @MainActor struct WhoHearsTests {
    private let service = ListService()

    private func list(_ ais: [ActorSeen]) async throws -> AIList {
        let list = AIList(store: try #require(UserDefaults(suiteName: "ai.xdive.who-hears-tests.\(UUID().uuidString)"))) { [service] in try await service.send($0) }
        service.hears.append(list)
        list.go(to: .room("main"))
        list.open()
        list.know(ais)
        await list.settled()
        return list
    }

    @Test func aGroupSomebodyElseTookAwayIsNotEverybody() async throws {
        let ais = people("Ada", "Boris", "Cleo"), list = try await list(ais)
        list.group(["ai:Ada", "ai:Boris"])
        let group = try #require(list.naming)
        list.naming = nil
        await list.settled()
        list.press(group: group)
        #expect(list.ids(among: ais) == ["Ada", "Boris"])
        let kept = try #require(service.lists["ais-main"]?.rows.first(where: \.isGroup)?.id)
        service.lists["ais-main"]?.takeApart(kept)
        service.change("move", ["room": "main", "rows": ["ai:Cleo"], "before": "ai:Ada"], by: "Boris", says: "Boris moved Cleo.")
        await list.settled()
        #expect(list.arrangement.row(group) == nil)
        #expect(list.whoHears != .everybody && list.ids(among: ais) == nil && list.nobodyHears == "That group isn't there any more.")
        #expect(list.stepBack() && list.whoHears == .everybody && list.ids(among: ais) == [])
    }

    @Test func somebodyOutsideTheOpenGroupIsCalledOutOfIt() async throws {
        let ais = people("Ada", "Boris", "Cleo"), list = try await list(ais)
        list.group(["ai:Ada", "ai:Boris"])
        let group = try #require(list.naming)
        list.naming = nil
        await list.settled()
        list.press(group: group)
        list.hears(["ai:Boris"])
        #expect(list.inside == group && list.ids(among: ais) == ["Boris"])
        list.hears(["ai:Cleo"])
        #expect(list.inside == nil && list.ids(among: ais) == ["Cleo"])
    }

    @Test func whoeverTakesTheOpenGroupApartStepsOutOfIt() async throws {
        let ais = people("Ada", "Boris"), list = try await list(ais)
        list.group(["ai:Ada"])
        let group = try #require(list.naming)
        list.press(group: group)
        list.takeApart(group)
        #expect(list.whoHears == .everybody && list.nobodyHears == nil)
    }

    @Test func whoIsHereIsReadAtTheMomentOfSending() async throws {
        let ais = people("Ada", "Boris"), list = try await list(ais)
        list.press(ai: "ai:Ada")
        #expect(list.ids(among: ais) == ["Ada"])
        #expect(list.ids(among: [ais[1]]) == nil, "the chosen one left a moment ago")
    }

    @Test func aHelpersHelperHearsItFromTheOneThatStartedIt() async throws {
        var ais = people("Ada", "Boris", "Cleo")
        (ais[1].parent, ais[2].parent) = ("Ada", "Boris")
        let list = try await list(ais)
        list.group(["ai:Ada"])
        let group = try #require(list.naming)
        list.press(group: group)
        #expect(list.ids(among: ais) == ["Ada"] && list.helpersHere == 2)
        list.press(ai: "ai:Cleo")
        #expect(list.ids(among: ais) == ["Cleo"], "with a press of its own it hears you")
    }

    @Test func lookingForSomebodyNeverLetsThemGo() async throws {
        let list = try await list(people("Ada", "Boris"))
        list.press(ai: "ai:Ada")
        list.search = "ad"
        list.press(ai: "ai:Ada")
        #expect(list.whoHears == .ais(["ai:Ada"]))
    }

    @Test func aGroupTheServiceRefusesLeavesTheHelperWhereItStood() async throws {
        var ais = people("Ada", "Boris")
        ais[1].parent = "Ada"
        let list = try await list(ais)
        service.refuses = true
        list.group(["ai:Boris"])
        #expect(list.helpersHere == 0)
        await list.settled()
        #expect(list.helpersHere == 1)
    }

    @Test func whoeverWasPickedAndIsNotHereIsToldByTheKeyThatStays() async throws {
        var ais = people("Ada", "Boris")
        ais[0].canonicalKey = "cursor:ada"
        let list = try await list(ais)
        func told(_ ids: [String]) -> [String] { list.told(ids)["targeted_actor_ids"] as? [String] ?? [] }
        list.press(ai: "ai:cursor:ada")
        #expect(told(["Ada"]) == ["Ada"])
        list.know([ais[1]])
        #expect(told([]) == ["cursor:ada"] && list.told([])["nobody"] as? Bool == false, "when it comes back it hears them")
        list.press(ai: "ai:Boris", adding: true)
        #expect(told(["Boris"]) == ["Boris", "cursor:ada"])
        list.letGo()
        #expect(told([]) == [] && list.told([])["nobody"] as? Bool == false)
    }

    @Test func aGroupIsWhoeverIsAwakeInIt() async throws {
        var ais = people("Ada", "Boris", "Cleo")
        let list = try await list(ais)
        list.group(["ai:Ada", "ai:Boris"])
        await list.settled()
        list.press(group: try #require(firstGroup(list)).id)
        #expect(list.told(["Ada", "Boris"])["group"] as? Bool == true)
        ais[0].rests = true
        #expect(list.ids(among: ais) == ["Boris"], "also before the list was drawn again")
        list.know(ais)
        #expect(list.hearers == ["ai:Boris"])
        ais[1].rests = true
        list.know(ais)
        #expect(list.hearers.isEmpty && list.told([])["nobody"] as? Bool == true)
        list.press(ai: "ai:Ada")
        #expect(list.hearers == ["ai:Ada"] && list.told(["Ada"])["group"] as? Bool == false, "picked herself she hears them")
    }

    @Test func onlyWhoIsAwakeIsCountedAndWrittenTo() async throws {
        var ais = people("Ada", "Boris", "Cleo")
        (ais[1].rests, ais[2].rests, ais[2].parent) = (true, true, "Ada")
        let list = try await list(ais)
        #expect(list.howManyHere(ais) == 1, "a helper that sleeps isn't taken off twice")
        #expect(StatusIcon.whoIsConnected(ais) == "1 peer connected" && StatusIcon.whoIsConnected([ais[1]]) == nil)
        #expect(PopoverView.idsToWrite(to: [], inAllRooms: true, visible: ais) == ["Ada"])
        #expect(PopoverView.idsToWrite(to: ["Boris"], inAllRooms: true, visible: ais) == ["Boris"], "who is named is woken")
    }

    @Test func theFirstLookInAnotherRoomLetsNobodyGo() throws {
        let list = AIList(store: try #require(UserDefaults(suiteName: "ai.xdive.who-hears-tests.\(UUID().uuidString)"))) { [service] in try await service.send($0) }
        list.hears(["ai:t3:drew"])
        list.go(to: .room("design"))
        #expect(list.picked == ["ai:t3:drew"] && list.place == .room("design"))
        list.go(to: .room("main"))
        #expect(list.whoHears == .everybody)
    }

    @Test func whoeverSleepsHasTheSameWayOut() {
        var ada = people("Ada")[0]
        ada.on_call = false
        #expect(!AIInList(key: "ai:Ada", actor: ada, face: "Ada").canBeTakenOut)
        ada.rests = true
        #expect(AIInList(key: "ai:Ada", actor: ada, face: "Ada").canBeTakenOut)
    }

    @Test func twoWithTheSameShortNameAreToldApart() {
        let ais = people("Ada · one", "Ada · two", "Boris")
        #expect(TeammatesSelection.resolveMentionedActorIDs(in: "@Ada · two please", actors: ais) == ["Ada · two"])
        #expect(TeammatesSelection.resolveMentionedActorIDs(in: "@Ada please", actors: ais).count < 2)
        #expect(TeammatesSelection.resolveMentionedActorIDs(in: "@Boris please", actors: ais) == ["Boris"])
    }

    @Test func theServiceIsToldThatNobodyIsMeant() {
        #expect(PopoverView.syncTargetedActorsPayload([], nobody: true)["nobody"] as? Bool == true)
        #expect(PopoverView.syncTargetedActorsPayload([])["nobody"] as? Bool == false)
    }
}

/// The panel is opened and resized by one height, so a list of many isn't cut off when it opens again.
@Suite(.serialized) @MainActor struct PanelHeightTests {
    @Test func aListOfManyMayBeTallFromTheFirstMoment() throws {
        let state = AppState(store: try #require(UserDefaults(suiteName: "ai.xdive.panel-height-tests.\(UUID().uuidString)")))
        #expect(PopoverView.ceiling(for: state, screenMaxHeight: 1000) == PopoverView.maxCompactHeight)
        state.actors = (0..<12).map {
            ActorSeen(id: "seat:\($0)", name: "Ai\($0)", voice: nil, working_on: nil, speaking: false, provider: "anthropic", on_call: true, lifecycle: "idle_ready", sessionId: "chat-\($0)", harnessId: "claude-code")
        }
        #expect(PopoverView.ceiling(for: state, screenMaxHeight: 1000) == PopoverView.maxListHeight)
    }
}
