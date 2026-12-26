import SwiftUI
import XCTest
@testable import MomentMaker
@testable import ScreenLookMacChrome

@MainActor
final class MomentMakerTests: XCTestCase {
    private var made: MadeUpHost!
    private var look: MacLook!
    private var defaults: UserDefaults!
    private let suite = "moment-maker-tests-\(UUID().uuidString)"

    override func setUp() async throws {
        made = MadeUpHost()
        look = try MadeUp.look()
        // As an app does at its start: a menu or a tooltip is drawn outside of the view that was given a look.
        MacLook.current = look
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func panel() async -> MomentMakerModel {
        let model = MomentMakerModel(host: made.host, look: look, remember: defaults)
        model.look()
        await model.settled()
        return model
    }

    private func card(_ row: MomentValue = MadeUp.coins) async -> MomentCardModel {
        let card = MomentCardModel(row: row, host: made.host, look: look)
        card.clipboard = .empty
        await card.settled()
        return card
    }

    func testTheRowsAreComplete() throws {
        try look.check(MomentMakerLook.self, PictureTileLook.self, FoldingHeaderLook.self, SymbolColourLook.self)
    }

    // MARK: What comes by itself

    private func withReadyMade(_ rows: MomentValue...) {
        made.groups.append(MomentGroup(id: "shop", name: "Shop", items: rows.map { MomentItem(moment: $0) }, isReadyMade: true))
    }

    private func tile(_ model: MomentMakerModel, _ id: String) throws -> MomentMakerModel.Tile {
        try XCTUnwrap(model.sections.flatMap(\.tiles).first { $0.item?.id == id })
    }

    func testTheSwitchOnATileTurnsAtOnceAndNothingMoves() async throws {
        withReadyMade(MadeUp.sale)
        let model = await panel()
        XCTAssertNil(try tile(model, "gold-rain").item?.comes, "only a click starts it, so it has no switch")
        let sale = try tile(model, "cha-ching"), item = try XCTUnwrap(sale.item)
        XCTAssertEqual(item.comes, "When somebody buys something")
        XCTAssertFalse(model.isOn(item))
        let before = model.sections.map(\.id)
        model.turn(sale, true)
        XCTAssertTrue(model.isOn(item), "it doesn't wait for the answer")
        await model.settled()
        XCTAssertEqual(made.on, ["cha-ching"])
        XCTAssertTrue(model.isOn(try XCTUnwrap(tile(model, "cha-ching").item)))
        XCTAssertEqual(model.sections.map(\.id), before, "nothing moves under the pointer")
        // The next time the panel opens, what is on stands together at the top, and it still stands in its own group.
        model.opened()
        await model.settled()
        XCTAssertEqual(model.sections.first?.name, "Switched on")
        XCTAssertEqual(model.sections.first?.tiles.compactMap(\.item?.id), ["cha-ching"])
        XCTAssertEqual(model.sections.flatMap(\.tiles).filter { $0.item?.id == "cha-ching" }.count, 2)
        model.turn(model.sections[0].tiles[0], false)
        await model.settled()
        XCTAssertEqual(made.on, [])
        XCTAssertEqual(model.sections.first?.name, "Switched on", "it stays there until the panel opens again")
        XCTAssertFalse(model.isOn(try XCTUnwrap(model.sections[0].tiles[0].item)))
    }

    func testASwitchThatCouldNotBeTurnedGoesBack() async throws {
        withReadyMade(MadeUp.sale)
        made.refuses = true
        let model = await panel()
        let sale = try tile(model, "cha-ching")
        model.turn(sale, true)
        await model.settled()
        XCTAssertFalse(model.isOn(try XCTUnwrap(sale.item)))
        XCTAssertNil(model.card)
    }

    func testOneThatHasToKnowSomethingAsksItAndTheAnswerSwitchesItOn() async throws {
        withReadyMade(MadeUp.birthday)
        let model = await panel()
        let cake = try tile(model, "cake")
        model.turn(cake, true)
        await model.settled()
        XCTAssertEqual(made.on, [], "nobody knows yet whose birthday")
        XCTAssertFalse(model.isOn(try XCTUnwrap(cake.item)))
        let card = try XCTUnwrap(model.card)
        XCTAssertEqual(card.open, "blanks.who.start")
        XCTAssertEqual(card.stands?.on, false)
        card.take(.words("Mia"))
        await card.settled()
        XCTAssertEqual(made.on, ["cake"])
        XCTAssertEqual(card.stands?.on, true)
        XCTAssertTrue(card.kept)
        // They change their mind while the names are still there: that one counts.
        card.take(.words("Juno"))
        await card.settled()
        XCTAssertEqual(made.groups.last?.items.first?.value["blanks"]["who"]["start"], .words("Juno"))
        XCTAssertFalse(card.hasToKeep)
    }

    func testTheSwitchOnTheCardKeepsWhatWasChanged() async {
        withReadyMade(MadeUp.sale)
        let card = await card(MadeUp.sale)
        XCTAssertEqual(card.stands?.comes, "When somebody buys something")
        card.toggle("where")
        card.take(.words("corner"))
        await card.settled()
        XCTAssertTrue(card.hasToKeep)
        card.turn(true)
        XCTAssertEqual(card.stands?.on, true, "it doesn't wait for the answer")
        await card.settled()
        XCTAssertEqual(made.on, ["cha-ching"])
        XCTAssertEqual(made.groups.last?.items.first?.value["where"], .words("corner"))
        XCTAssertTrue(card.kept)
        card.turn(false)
        await card.settled()
        XCTAssertEqual(made.on, [])
        XCTAssertEqual(card.row["where"], .words("corner"), "only the switch went back")
        made.refuses = true
        card.turn(true)
        await card.settled()
        XCTAssertEqual(card.stands?.on, false)
        XCTAssertTrue(card.wrong)
    }

    func testKeepIsOnlyThereWhenThereIsSomethingToKeep() async {
        let kept = await card()
        XCTAssertFalse(kept.hasToKeep, "it is kept just like this")
        kept.toggle("where")
        kept.take(.words("corner"))
        await kept.settled()
        XCTAssertTrue(kept.hasToKeep)
        kept.undo()
        await kept.settled()
        XCTAssertFalse(kept.hasToKeep)
        let new = await card(MadeUp.tacos)
        XCTAssertTrue(new.hasToKeep, "nobody kept it yet")
        new.keep()
        await new.settled()
        XCTAssertFalse(new.hasToKeep)
        made.hasStanding = false
        let unknown = await card()
        XCTAssertTrue(unknown.hasToKeep, "the host doesn't say")
    }

    func testWordsThatSayWhenAreTheOrderItself() async throws {
        let waits = MadeUp.waiting(MadeUp.tacos, for: "sale")
        made.makes = { _, _ in waits }
        let model = await panel()
        model.typed = "when I make a sale make tacos rain"
        await model.settled()
        model.go()
        await model.settled()
        XCTAssertEqual(made.on, ["taco-storm"], "nobody has to press Keep as well")
        let first = try XCTUnwrap(model.sections.first?.tiles.first), item = try XCTUnwrap(first.item)
        XCTAssertEqual(first.id, "made/taco-storm")
        XCTAssertTrue(model.isOn(item))
        XCTAssertEqual(made.played.map { $0.0 }, [waits], "and they see it once")
        XCTAssertEqual(model.sections.flatMap(\.tiles).filter { $0.item?.id == "taco-storm" }.count, 1)
        // It is taken back where it stands.
        model.turn(first, false)
        await model.settled()
        XCTAssertEqual(made.on, [])
        XCTAssertFalse(model.isOn(try XCTUnwrap(model.sections.first?.tiles.first?.item)))
        model.typed = ""
        await model.settled()
        XCTAssertEqual(model.sections.first?.id, "yours", "it stands where it belongs")
        XCTAssertEqual(model.sections.first?.tiles.first?.item?.id, "taco-storm")
    }

    func testWordsThatLeaveSomethingOpenAreNotKeptYet() async throws {
        made.makes = { _, _ in MadeUp.birthday }
        let model = await panel()
        model.typed = "a cake on every birthday"
        await model.settled()
        model.go()
        await model.settled()
        XCTAssertTrue(made.kept.isEmpty)
        let first = try XCTUnwrap(model.sections.first?.tiles.first)
        XCTAssertEqual(first.item?.asks, "blanks.who.start")
        model.click(first)
        await model.card?.settled()
        XCTAssertEqual(model.card?.open, "blanks.who.start")
    }

    func testWhatIsThrownAwayCanBeBroughtBack() async throws {
        let model = await panel()
        model.change(try tile(model, "snow-day"))
        await model.card?.settled()
        XCTAssertNil(model.card?.stands?.leaves, "it isn't theirs")
        model.throwAway()
        XCTAssertTrue(made.forgot.isEmpty)
        model.change(try tile(model, "gold-rain"))
        await model.card?.settled()
        XCTAssertEqual(model.card?.stands?.leaves, .nothing)
        model.throwAway()
        await model.settled()
        XCTAssertEqual(made.forgot, [false])
        XCTAssertNil(model.card)
        XCTAssertEqual(model.thrown?.says, "“Gold rain” is gone.")
        model.bringBack()
        XCTAssertNil(model.thrown)
        await model.settled()
        XCTAssertEqual(made.forgot, [false, true])

        model.change(try tile(model, "gold-rain"))
        await model.card?.settled()
        model.throwAway()
        await model.settled()
        XCTAssertNotNil(model.thrown)
        model.typed = "d"
        XCTAssertNil(model.thrown, "they went on to something else")

        made.refuses = true
        model.typed = ""
        await model.settled()
        model.change(try tile(model, "coffee"))
        await model.card?.settled()
        model.throwAway()
        await model.settled()
        XCTAssertNotNil(model.card, "it is still there")
        XCTAssertNil(model.thrown)
    }

    func testWhatIsRunningOpensItsCard() async {
        let model = await panel()
        model.running = [MomentItem(moment: MadeUp.sale)]
        model.change(model.running[0])
        await model.card?.settled()
        XCTAssertEqual(model.card?.stands?.comes, "When somebody buys something")
    }

    // MARK: Playing and making

    func testAClickPlaysAtOnce() async throws {
        let model = await panel()
        model.click(try XCTUnwrap(model.sections.first?.tiles.first))
        XCTAssertEqual(made.played.map { $0.0 }, [MadeUp.coins])
        XCTAssertEqual(made.played.map { $0.1 }, [.now])
    }

    func testTwoWordsFindAndReturnPlaysTheFirst() async {
        let model = await panel()
        model.typed = "duck parade"
        await model.settled()
        XCTAssertNil(model.mayMake)
        XCTAssertEqual(model.sections.flatMap(\.tiles).compactMap(\.item?.id), ["ducks"])
        XCTAssertTrue(model.press(.take))
        XCTAssertEqual(made.played.first?.0["id"], .words("ducks"))
    }

    func testReturnBeforeTheAnswerPlaysWhatWasTyped() async {
        let model = await panel()
        model.typed = "disco"
        XCTAssertTrue(model.press(.take))
        XCTAssertTrue(made.played.isEmpty, "the first tile is still the one from before")
        await model.settled()
        XCTAssertEqual(made.played.map { $0.0["id"] }, [.words("disco")])
    }

    func testThreeWordsMakeIt() async throws {
        let model = await panel()
        model.typed = "make tacos rain"
        await model.settled()
        XCTAssertEqual(model.sections.first?.tiles.first, .make("make tacos rain"))
        XCTAssertTrue(model.press(.take))
        XCTAssertEqual(model.sections.first?.tiles.first, .making("make tacos rain"))
        // The closest ready-made ones stand beside it meanwhile.
        XCTAssertTrue(model.sections[0].tiles.count > 1)
        await model.settled()
        XCTAssertEqual(model.sections.first?.tiles.first, .made(MomentItem(moment: MadeUp.tacos)))
        XCTAssertEqual(made.played.map { $0.0 }, [MadeUp.tacos])
    }

    func testOneWordNobodyKnowsCanStillBeMade() async {
        let model = await panel()
        model.typed = "zeppelin"
        await model.settled()
        XCTAssertEqual(model.mayMake, "zeppelin")
    }

    func testWhatIsMadeWhileTheyMovedOnWaits() async {
        made.makes = { _, _ in
            try await Task.sleep(nanoseconds: 30_000_000)
            return MadeUp.tacos
        }
        let model = await panel()
        model.typed = "make tacos rain"
        model.make()
        model.typed = ""
        await model.settled()
        XCTAssertTrue(made.played.isEmpty)
        XCTAssertEqual(model.sections.first?.tiles, [.made(MomentItem(moment: MadeUp.tacos))])
    }

    func testAFailureSaysSoAndLeavesTheTiles() async {
        made.makes = { _, _ in throw MadeUpHost.No() }
        let model = await panel()
        model.typed = "make ducks rain"
        await model.settled()
        model.make()
        await model.settled()
        XCTAssertEqual(model.making, .wrong("make ducks rain"))
        XCTAssertEqual(model.sections.first?.tiles.first, .make("make ducks rain"))
    }

    func testAMomentInTwoGroupsIsFoundOnce() async {
        made.groups.append(MomentGroup(id: "again", name: "Again", items: made.groups[2].items))
        let model = await panel()
        model.typed = "disco"
        await model.settled()
        XCTAssertEqual(model.sections.flatMap(\.tiles).compactMap(\.item).count, 1)
    }

    func testMakingIsAlwaysOfferedBehindWhatWasFound() async {
        let model = await panel()
        model.typed = "disco"
        await model.settled()
        XCTAssertEqual(model.sections.first?.tiles.map(\.id), ["party/disco", "make"])
        XCTAssertEqual(model.sections.first?.tiles.last, .make("disco"))
        model.click(.make("disco"))
        XCTAssertEqual(model.sections.first?.tiles.first, .making("disco"))
        XCTAssertFalse(model.sections[0].tiles.contains(.make("disco")), "it is being made")
        await model.settled()
        XCTAssertEqual(model.sections.first?.tiles.map(\.id), ["made/taco-storm", "party/disco"])
        model.typed = ""
        XCTAssertFalse(model.sections.flatMap(\.tiles).contains { $0.id == "make" })
    }

    func testThePanelIsAsTallAsWhatWasFound() async throws {
        let model = await panel()
        XCTAssertNil(model.foundTall(548, look), "nobody searches")
        model.typed = "disco"
        await model.settled()
        let one = try XCTUnwrap(model.foundTall(548, look))
        XCTAssertLessThan(one, 260)
        made.groups = [MomentGroup(id: "many", name: "", items: (0..<9).map { index in
            MomentItem(id: "\(index)", name: "Disco \(index)", value: .fields(["id": .words("\(index)")]))
        })]
        model.look()
        await model.settled()
        XCTAssertGreaterThan(try XCTUnwrap(model.foundTall(548, look)), one + 200, "nine and the one that makes it stand on three lines")
        model.change(MomentItem(moment: MadeUp.tacos))
        XCTAssertNil(model.foundTall(548, look), "a card takes all the room")
    }

    // MARK: Stopping

    func testEscapeStopsBeforeItClosesAnything() async {
        let model = await panel()
        model.typed = "disco"
        model.running = [MomentItem(moment: MadeUp.coins)]
        XCTAssertTrue(model.press(.escape))
        XCTAssertEqual(made.stopped, [nil])
        XCTAssertEqual(model.typed, "disco")
        model.running = []
        XCTAssertTrue(model.press(.escape))
        XCTAssertEqual(model.typed, "")
        XCTAssertFalse(model.press(.escape), "with nothing left to close, the app closes the panel")
    }

    func testEscapeIsExplainedOnce() async {
        let model = await panel()
        model.running = [MomentItem(moment: MadeUp.coins)]
        XCTAssertTrue(model.saysEscape)
        model.running = []
        model.running = [MomentItem(moment: MadeUp.coins)]
        XCTAssertFalse(model.saysEscape)
        let tomorrow = await panel()
        tomorrow.running = [MomentItem(moment: MadeUp.coins)]
        XCTAssertFalse(tomorrow.saysEscape)
    }

    // MARK: The change card

    func testAChoiceIsTriedOnAndTakenOff() async {
        let card = await card()
        card.toggle("do.1.with.material")
        await card.settled()
        XCTAssertEqual(card.choices.first?.items.count, 30)
        card.rest(on: card.choices[0].items.first { $0.id == "felt" })
        await card.settled()
        XCTAssertEqual(MadeUp.sentence(card.shown).first { $0.kind == "material" }?.value, .words("felt"))
        XCTAssertEqual(card.row, MadeUp.coins, "only tried on")
        card.rest(on: nil)
        XCTAssertEqual(card.shown, MadeUp.coins)
    }

    func testTheLastOneThePointerRestedOnWins() async {
        let card = await card()
        made.slowly[.words("felt")] = 60_000_000
        card.toggle("do.1.with.material")
        await card.settled()
        card.rest(on: MomentItem(id: "felt", name: "Felt", value: .words("felt")))
        card.rest(on: MomentItem(id: "ice", name: "Ice", value: .words("ice")))
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(MadeUp.sentence(card.shown).first { $0.kind == "material" }?.value, .words("ice"))
    }

    func testTwoQuickClicksAreTwoChangesAndBothGoBack() async {
        let card = await card()
        made.slowly[.words("felt")] = 40_000_000
        card.toggle("do.1.with.material")
        card.take(.words("felt"))
        card.toggle("where")
        card.take(.words("corner"))
        await card.settled()
        let words = MadeUp.sentence(card.row)
        XCTAssertEqual(words.first { $0.kind == "material" }?.value, .words("felt"))
        XCTAssertEqual(words.first { $0.kind == "place" }?.value, .words("corner"))
        card.undo()
        card.undo()
        await card.settled()
        XCTAssertEqual(card.row, MadeUp.coins)
        XCTAssertFalse(card.canUndo)
        card.redo()
        await card.settled()
        XCTAssertEqual(MadeUp.sentence(card.row).first { $0.kind == "material" }?.value, .words("felt"))
    }

    func testANewBlankOpensByItself() async {
        let card = await card()
        card.toggle("when.0")
        await card.settled()
        card.take(.words("said"))
        await card.settled()
        XCTAssertEqual(card.open, "when.0.if.words")
        XCTAssertEqual(card.openWord?.value, .words("party time"))
    }

    func testAndThenAddsAStep() async {
        let card = await card()
        card.toggle(MomentCardModel.after)
        await card.settled()
        card.take(.fields(["play": .words("picture:🎂")]))
        await card.settled()
        XCTAssertEqual(card.row["do"].list.count, 3)
        XCTAssertNil(card.open)
    }

    func testWhatIsTakenOutIsGoneAndItsPickerWithIt() async {
        let card = await card()
        card.toggle("do.1.with.material")
        await card.settled()
        card.takeOut()
        await card.settled()
        XCTAssertFalse(card.sentence.contains { $0.kind == "material" })
        XCTAssertNil(card.open)
    }

    func testASoundIsPlayedSoftlyAndHushed() async {
        let card = await card()
        card.toggle("do.0.play")
        await card.settled()
        XCTAssertTrue(made.played.isEmpty, "a list that opens says nothing")
        let boing = MomentItem(id: "boing", name: "Boing", value: .words("sound:boing"))
        card.rest(on: boing)
        XCTAssertEqual(made.played.map { $0.1 }, [.softly])
        card.rest(on: nil)
        XCTAssertEqual(made.stopped, ["boing"])
    }

    func testPlainWordsChangeIt() async {
        made.makes = { words, row in
            XCTAssertEqual(words, "slower, and with my dog")
            return MadeUp.put(row!, ["where"], .words("corner"))
        }
        let card = await card()
        card.said = "slower, and with my dog"
        XCTAssertTrue(card.press(.take))
        XCTAssertTrue(card.changing)
        await card.settled()
        XCTAssertFalse(card.changing)
        XCTAssertEqual(card.said, "")
        XCTAssertEqual(card.row["where"], .words("corner"))
    }

    func testAFailedChangeKeepsTheWordsAndTheRow() async {
        made.makes = { _, _ in throw MadeUpHost.No() }
        let card = await card()
        card.said = "backwards"
        card.say()
        await card.settled()
        XCTAssertTrue(card.wrong)
        XCTAssertEqual(card.said, "backwards")
        XCTAssertEqual(card.row, MadeUp.coins)
        XCTAssertFalse(card.canUndo)
    }

    func testTheirOwnFileIsKeptAndPutIn() async {
        let card = await card()
        card.toggle("do.1.play")
        card.bring(.file(URL(fileURLWithPath: "/nowhere/my-dog.png")))
        await card.settled()
        XCTAssertEqual(card.row["do"].list[1]["play"], .words("picture:my-dog"))
    }

    func testAChangeThatWasNotKeptIsStillThere() async throws {
        let model = await panel()
        let tile = try XCTUnwrap(model.sections.first?.tiles.first)
        model.change(tile)
        model.card?.toggle("where")
        model.card?.take(.words("corner"))
        await model.card?.settled()
        model.closeCard()
        model.change(tile)
        XCTAssertEqual(model.card?.row["where"], .words("corner"))
        model.card?.keep()
        await model.card?.settled()
        XCTAssertEqual(model.card?.kept, true)
        model.closeCard()
        XCTAssertNil(model.card)
    }

    func testIconNameGroupAndColourAreChangedLikeAnyWord() async throws {
        made.hasHead = true
        let card = await card()
        XCTAssertEqual(card.head.compactMap(\.at), ["icon", "name", "group", "colour"])
        card.toggle("icon")
        XCTAssertTrue(card.opensHead)
        await card.settled()
        XCTAssertEqual(card.choices.map(\.id), ["symbols", "ours", "emoji"], "symbols first, then pictures, then every emoji")
        card.search = "medal"
        await card.settled()
        card.take(try XCTUnwrap(card.choices.first?.items.first))
        await card.settled()
        XCTAssertEqual(card.row["icon"], .words("symbol:medal.fill"))
        XCTAssertEqual(card.openWord?.value, card.row["icon"], "it stays open, to go on trying")
        for (at, value) in [("name", "Rain of gold"), ("group", "My show"), ("colour", "#7C4DFF")] {
            card.toggle(at)
            card.take(.words(value))
            await card.settled()
            XCTAssertEqual(card.row[at], .words(value))
        }
        card.close()
        XCTAssertFalse(card.opensHead)
        card.undo()
        await card.settled()
        XCTAssertEqual(card.row["colour"], MadeUp.coins["colour"])
        XCTAssertTrue(card.press(.right))
        XCTAssertEqual(card.word, "when.0", "the colour is the last above the sentence, and the keyboard goes on into it")
        XCTAssertTrue(card.press(.left))
        XCTAssertEqual(card.word, "colour")
    }

    func testAnAppOpensOneToChangeIt() async {
        let model = await panel()
        model.change(MomentItem(moment: MadeUp.tacos))
        XCTAssertEqual(model.card?.row, MadeUp.tacos)
        model.closeCard()
        XCTAssertNil(model.card)
    }

    func testKeysWalkTheSentenceAndThePicker() async {
        let card = await card()
        XCTAssertTrue(card.press(.right))
        XCTAssertEqual(card.word, "when.0")
        XCTAssertTrue(card.press(.right))
        XCTAssertEqual(card.word, "do.1.play")
        XCTAssertTrue(card.press(.left))
        XCTAssertTrue(card.press(.left))
        XCTAssertEqual(card.word, MomentCardModel.after)
        for _ in 0..<4 { XCTAssertTrue(card.press(.tab)) }
        XCTAssertEqual(card.word, "do.1.with.material")
        XCTAssertTrue(card.press(.take))
        await card.settled()
        XCTAssertTrue(card.press(.down))
        let items = card.choices[0].items
        let chosen = items.firstIndex { $0.value == card.row["do"].list[1]["with"]["material"] }!
        XCTAssertEqual(card.here, items[chosen].id, "the first key starts at what is chosen now")
        XCTAssertTrue(card.press(.right))
        await card.settled()
        let second = items[chosen + 1]
        XCTAssertEqual(card.here, second.id)
        XCTAssertNotEqual(card.shown, card.row, "the keyboard tries on too")
        XCTAssertTrue(card.press(.take))
        await card.settled()
        XCTAssertEqual(card.row["do"].list[1]["with"]["material"], second.value)
        XCTAssertTrue(card.press(.escape))
        XCTAssertNil(card.open)
        XCTAssertFalse(card.press(.escape))
        card.said = "slower"
        XCTAssertFalse(card.press(.left), "in the middle of typing the arrow belongs to the text")
    }

    /// The core says what a person calls each choice. What is put in is the value behind it.
    func testAChoiceIsCalledByItsWords() async throws {
        made.says = MadeUp.choosing
        let card = await card(MadeUp.tacos)
        card.wide = 556
        card.toggle("who")
        await card.settled()
        XCTAssertEqual(card.choices.flatMap(\.items).map(\.name), ["Just me", "A friend I pick", "Everybody in the room", "Everybody watching", "Friends, together"])
        card.take(try XCTUnwrap(card.choices.first?.items.first { $0.name == "Everybody watching" }))
        await card.settled()
        XCTAssertEqual(card.row["who"], .words("stream"))

        // A yes or a no is a choice like any other.
        card.toggle("when.0.if.first")
        await card.settled()
        XCTAssertEqual(card.choices.flatMap(\.items).map(\.value), [.yes(true), .yes(false)])

        // An older core sends no words: then the value stands for itself.
        let old = MomentWord(.fields(["words": .words("felt"), "at": .words("x"), "choices": .list([.words("felt"), .words("clay")])]))
        XCTAssertEqual(old.choices.map(\.name), ["felt", "clay"])
    }

    /// As many beside each other as fit without cutting a name short. The keys go down by that many.
    func testLongNamesGetTheRoomTheyNeed() async throws {
        made.says = MadeUp.choosing
        let card = await card(MadeUp.tacos)
        card.wide = 556
        card.toggle("blanks.costume.start")
        await card.settled()
        XCTAssertEqual(card.across, 3)
        _ = card.press(.down)
        XCTAssertEqual(card.here, "Felt")
        _ = card.press(.down)
        XCTAssertEqual(card.here, "Paper", "the one below")
        card.toggle("who")
        await card.settled()
        XCTAssertEqual(card.across, 2)
        card.wide = 300
        XCTAssertEqual(card.across, 1)
        card.wide = 556
        card.toggle("how.quiet")
        await card.settled()
        XCTAssertEqual(card.across, 1, "long names stand below each other")
    }

    /// A spot can be pointed at on the little desktop, like a place.
    func testASpotHasItsPartOfTheScreen() async throws {
        made.says = MadeUp.choosing
        let card = await card(MadeUp.tacos)
        card.toggle("do.1.with.place")
        await card.settled()
        let parts = ScreenPointer.parts(of: card.choices.flatMap(\.items))
        XCTAssertEqual(parts.count, 7)
        XCTAssertEqual(ScreenPointer.part(at: CGPoint(x: 0.1, y: 0.1), in: parts)?.value, .words("top-left"))
    }

    func testTheSliderMovesByKeysAndShowsItsNumberAfterTab() async {
        let card = await card()
        card.toggle("do.1.with.many")
        XCTAssertFalse(card.exact)
        XCTAssertTrue(card.press(.tab))
        XCTAssertTrue(card.exact)
        XCTAssertTrue(card.press(.right))
        await card.settled()
        XCTAssertGreaterThan(card.row["do"].list[1]["with"]["many"].number ?? 0, 60)
    }

    func testASliderWithoutANumberStillMoves() async {
        let card = await card(MadeUp.put(MadeUp.coins, ["do", "1", "with", "many"], .words("{amount}")))
        card.toggle("do.1.with.many")
        XCTAssertTrue(card.press(.right))
        await card.settled()
        XCTAssertEqual(card.row["do"].list[1]["with"]["many"].number, 2)
    }

    func testEveryEmojiIsAPicture() async {
        XCTAssertGreaterThan(MomentEmoji.items("").count, 1000)
        XCTAssertEqual(MomentEmoji.items("taco").map(\.value), [.words("picture:🌮")])
        XCTAssertFalse(MomentEmoji.items("").contains { $0.id == "🏻" })
        let card = await card()
        card.toggle("do.1.play")
        await card.settled()
        XCTAssertEqual(card.choices.map(\.id), ["ours", "emoji"])
    }

    func testCurlyBracketsAreNeverShown() {
        let word = MomentWord(MomentValue(any: ["words": "Thank you, ‹their name›", "at": "do.1.text", "kind": "words", "value": "Thank you, {name}", "shows": "Thank you, ‹their name›"]))
        XCTAssertEqual(word.shows, "Thank you, ‹their name›")
    }

    // MARK: Sending

    func testSendingAsksOnceAndSaysHowItWent() async throws {
        made.goesOut = { friend in
            try? await Task.sleep(nanoseconds: 20_000_000)
            return friend.id == "sam"
        }
        let card = await card()
        card.startSending()
        await card.settled()
        let sam = try XCTUnwrap(card.friends?.first)
        XCTAssertEqual(card.pointed, "sam")
        card.send(to: sam)
        card.send(to: sam)
        XCTAssertEqual(card.onTheWay, ["sam"])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(made.sent, ["sam"])
        XCTAssertEqual(card.onTheWay, ["sam"], "it went out, and nothing is known yet")
        card.heard("sam", MomentAnswer("Sam is busy, it waits"))
        XCTAssertEqual(card.answers["sam"], MomentAnswer("Sam is busy, it waits"))
        XCTAssertTrue(card.onTheWay.isEmpty)
        card.send(to: card.friends![1])
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(card.onTheWay.isEmpty, "it never went out")
        XCTAssertNil(card.answers["mia"])
    }

    func testSomebodyWhoComesWhileTheFacesAreOpenIsThere() async {
        made.people = []
        let card = await card()
        card.startSending()
        await card.settled()
        XCTAssertEqual(card.friends?.count, 0)
        made.people = MadeUp.friends
        card.lookForFriends()
        await card.settled()
        XCTAssertEqual(card.pointed, "sam")
        card.rest(on: MadeUp.friends[1])
        card.lookForFriends()
        await card.settled()
        XCTAssertEqual(card.pointed, "mia", "the one the pointer is on stays")
    }

    // MARK: Videos

    /// A made-up camera: it says how far it is, waits for `go`, and gives a real little file.
    @MainActor
    private final class Camera {
        var asked: [String] = []
        var running = 0
        var most = 0
        var stopped = 0
        var fails = false
        var isOpen = false
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-films-\(UUID().uuidString)")

        func film(_ row: MomentValue, _ video: MomentVideo, _ said: @escaping (Double) -> Void) async throws -> URL {
            asked.append(video.id)
            running += 1
            most = max(most, running)
            defer { running -= 1 }
            said(0.004)
            said(0.4)
            do { while !isOpen { try await Task.sleep(nanoseconds: 2_000_000) } } catch {
                stopped += 1
                throw error
            }
            struct No: LocalizedError { var errorDescription: String? { "The disk is full." } }
            if fails { throw No() }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(video.id)-\(asked.count).mp4")
            try Data([1]).write(to: file)
            return file
        }
    }

    private func soon(_ what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<500 where !isSo() { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(isSo(), what)
    }

    private func filming(_ camera: Camera) async -> (card: MomentCardModel, wide: MomentVideo, tall: MomentVideo) {
        made.films = { try await camera.film($0, $1, $2) }
        addTeardownBlock { try? FileManager.default.removeItem(at: camera.folder) }
        let card = await card()
        card.startSending()
        await card.settled()
        return (card, card.videos[0], card.videos[1])
    }

    func testAVideoIsMadeOnceAndSharedWhereItStands() async throws {
        let camera = Camera()
        let (card, wide, _) = await filming(camera)
        XCTAssertEqual(card.videos.map(\.name), ["Video", "For stories", "See\u{2011}through"])
        XCTAssertEqual(card.pointed, "sam", "somebody comes first")
        card.rest(on: wide)
        XCTAssertEqual(card.line, "Makes a video and saves it in Movies", "nothing is saved yet")
        var shared: [URL] = []
        let spot = NSView()
        card.spots.setObject(spot, forKey: wide.id as NSString)
        card.share = { file, view in
            XCTAssertTrue(view === spot)
            shared.append(file)
            return true
        }
        card.film(wide)
        XCTAssertEqual(card.films[wide.id], .making(0), "at once")
        XCTAssertEqual(card.line, "Making it…")
        try await soon("it says how far it is") { card.films[wide.id] == .making(0.4) }
        card.film(wide)
        XCTAssertEqual(card.films[wide.id], .making(0.4), "the second half of a double click stops nothing")
        camera.isOpen = true
        try await soon("the share list opens by itself") { shared.count == 1 }
        XCTAssertEqual(card.films[wide.id], .made(shared[0]))
        XCTAssertEqual(card.line, "Saved in Movies, ready to share")
        card.film(wide)
        XCTAssertEqual(shared.count, 2, "a click on one that is there shares it again")
        XCTAssertEqual(camera.asked, ["video.wide"])
        XCTAssertEqual(made.noted, [])
        try FileManager.default.removeItem(at: shared[0])
        card.film(wide)
        try await soon("somebody threw the file away, so it is made again") { shared.count == 3 }
        XCTAssertEqual(camera.asked.count, 2)
    }

    func testVideosAreMadeOneAfterTheOtherAndAClickStopsOne() async throws {
        let camera = Camera()
        let (card, wide, tall) = await filming(camera)
        card.film(wide)
        card.film(tall)
        try await soon("the first one runs") { card.films[wide.id] == .making(0.4) }
        XCTAssertEqual(card.films[tall.id], .making(0))
        XCTAssertEqual(camera.asked, ["video.wide"])
        try await Task.sleep(nanoseconds: 620_000_000)
        card.film(wide)
        XCTAssertNil(card.films[wide.id], "stopped at once")
        try await soon("the second one's turn") { camera.asked == ["video.wide", "video.tall"] }
        XCTAssertEqual(camera.stopped, 1)
        camera.isOpen = true
        try await soon("it is there") { if case .made = card.films[tall.id] { return true } else { return false } }
        XCTAssertNil(card.films[wide.id], "nothing of the stopped one comes back")
        XCTAssertEqual(camera.most, 1)
        XCTAssertEqual(made.noted, ["“Gold rain” is in Movies"], "nobody could see where it stands")
    }

    func testAVideoSaysWhyThereIsNone() async throws {
        let camera = Camera()
        camera.fails = true
        camera.isOpen = true
        let (card, wide, _) = await filming(camera)
        card.film(wide)
        try await soon("it failed") { card.films[wide.id] == .wrong("The disk is full.") }
        XCTAssertEqual(card.line, "The disk is full.")
        XCTAssertEqual(made.noted, [])
        camera.fails = false
        card.film(wide)
        try await soon("the next click tries again") { if case .made = card.films[wide.id] { return true } else { return false } }
        XCTAssertEqual(card.line, "Saved in Movies, ready to share")
    }

    func testAVideoGoesOnWhileNobodyLooksAndIsThereLater() async throws {
        let camera = Camera()
        made.films = { try await camera.film($0, $1, $2) }
        addTeardownBlock { try? FileManager.default.removeItem(at: camera.folder) }
        let model = await panel()
        let item = MadeUp.shelf.flatMap(\.items)[0]
        model.send(item)
        let card = try XCTUnwrap(model.card)
        await card.settled()
        card.film(card.videos[0])
        try await soon("it runs") { !camera.asked.isEmpty }
        model.closeCard()
        camera.isOpen = true
        try await soon("one line says where it is") { self.made.noted == ["“\(item.name)” is in Movies"] }
        model.send(item)
        XCTAssertTrue(model.card === card, "coming back, it is still there")
        model.closeCard()
        var other = item
        if case .fields(var fields) = item.value { fields["name"] = .words("Another"); other.value = .fields(fields) }
        model.send(other)
        XCTAssertFalse(model.card === card, "the moment is another by now")
    }

    func testAChangedMomentHasNoVideoYet() async throws {
        let camera = Camera()
        let (card, wide, tall) = await filming(camera)
        camera.isOpen = true
        card.film(wide)
        try await soon("it is there") { if case .made = card.films[wide.id] { return true } else { return false } }
        camera.isOpen = false
        card.film(tall)
        try await soon("it runs") { camera.asked.count == 2 }
        card.stopSending()
        card.toggle("do.1.play")
        card.take(.words("picture:rocket"))
        await card.settled()
        XCTAssertEqual(card.films, [:])
        try await soon("the camera is let go") { camera.running == 0 }
        XCTAssertEqual(camera.stopped, 1)
    }

    func testTheKeysReachTheVideosToo() async throws {
        let camera = Camera()
        camera.isOpen = true
        let (card, wide, tall) = await filming(camera)
        XCTAssertTrue(card.press(.down))
        XCTAssertEqual(card.pointed, wide.id)
        _ = card.press(.right)
        XCTAssertEqual(card.pointed, tall.id)
        _ = card.press(.take)
        try await soon("Return makes it") { camera.asked == [tall.id] }
        XCTAssertEqual(made.sent, [])
        _ = card.press(.up)
        XCTAssertEqual(card.pointed, "mia")

        // An app without friends still has the videos, and Return works at once.
        made.hasFriends = false
        let alone = await self.card()
        alone.startSending()
        XCTAssertNil(alone.friends)
        XCTAssertEqual(alone.pointed, wide.id)
        made.films = nil
        XCTAssertFalse(made.host.sends, "nothing is behind Send, so there is no button")
    }

    // MARK: The wheel

    func testTheWheel() {
        let items = MadeUp.shelf.flatMap(\.items)
        let wheel = MomentWheelModel(items: items, host: made.host, look: look)
        XCTAssertEqual(wheel.items.count, 8)
        XCTAssertFalse(wheel.letGo(at: .zero), "letting go in the middle does nothing")
        wheel.move(to: CGSize(width: 0, height: -80))
        XCTAssertEqual(wheel.pointed, 0)
        wheel.move(to: CGSize(width: 80, height: 0))
        XCTAssertEqual(wheel.pointed, 2)
        wheel.move(to: CGSize(width: -60, height: -60))
        XCTAssertEqual(wheel.pointed, 7)
        wheel.move(to: CGSize(width: 5, height: 5))
        XCTAssertNil(wheel.pointed)
        XCTAssertFalse(wheel.number(9, at: .zero))
        XCTAssertTrue(wheel.number(3, at: CGPoint(x: 10, y: 20)))
        XCTAssertEqual(made.played.first?.0, items[2].value)
        XCTAssertEqual(made.played.first?.1, .at(CGPoint(x: 10, y: 20)))
    }

    func testTheWheelStaysOnTheScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        XCTAssertEqual(MomentWheel.middle(for: CGPoint(x: 700, y: 450), on: screen, look: look), CGPoint(x: 700, y: 450))
        let rows = look.rows(MomentMakerLook.self).wheel
        let half = rows.reach + rows.tile * rows.grows / 2
        let corner = MomentWheel.middle(for: CGPoint(x: 1438, y: 3), on: screen, look: look)
        XCTAssertEqual(corner, CGPoint(x: 1440 - half, y: half))
        XCTAssertEqual(MomentWheel.middle(for: .zero, on: CGRect(x: 0, y: 0, width: 200, height: 200), look: look), CGPoint(x: 100, y: 100))

        // It opens with the pointer on a tile. Letting go without moving must not play it.
        let wheel = MomentWheelModel(items: MadeUp.shelf.flatMap(\.items), host: made.host, start: CGSize(width: 100, height: 0), look: look)
        wheel.move(to: CGSize(width: 103, height: 2))
        XCTAssertFalse(wheel.letGo(at: .zero))
        wheel.move(to: CGSize(width: 90, height: 0))
        XCTAssertEqual(wheel.pointed, 2)
        wheel.move(to: CGSize(width: 100, height: 0))
        XCTAssertEqual(wheel.pointed, 2, "once it moved, coming back to where it began counts")
    }

    // MARK: Pure parts

    func testTheScaleGoesThereAndBack() {
        let many = MomentScale(least: 1, most: 400)
        XCTAssertEqual(many.value(at: 0), 1)
        XCTAssertEqual(many.value(at: 1), 400)
        XCTAssertEqual(many.value(at: 0.5), 20)
        for value in [1.0, 2, 7, 60, 399] { XCTAssertEqual(many.value(at: many.place(of: value)), value) }
        let loud = MomentScale(least: 0, most: 1)
        XCTAssertEqual(loud.value(at: loud.place(of: 0.35)), 0.35)
        XCTAssertEqual(MomentScale(least: 3, most: 3).place(of: 3), 0)
    }

    func testTheSentenceBreaksWhereAPersonWould() {
        let pieces = SentencePiece.pieces(of: [MomentWord("When "), MomentWord("I tap it", at: "a"), MomentWord(", rain "), MomentWord("gold coins", at: "b"), MomentWord(".")])
        XCTAssertEqual(pieces.map(\.text), ["When", "I", "tap", "it", ",", "rain", "gold", "coins", "."])
        XCTAssertEqual(pieces.map(\.gap), [false, true, true, true, false, true, true, true, false])
        XCTAssertEqual(pieces.map(\.goesOn), [false, false, true, true, false, false, false, true, false])
        let words = [40.0, 60, 5, 30].map { SentenceFlow.Word(width: $0, height: 20, baseline: 15) }
        let placed = SentenceFlow.arrange(words, gaps: [false, true, false, true], limit: 106, space: 5, lineGap: 4)
        // The comma would not fit any more, so the word it belongs to goes down with it.
        XCTAssertEqual(placed.origins, [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 24), CGPoint(x: 60, y: 24), CGPoint(x: 70, y: 24)])
        XCTAssertEqual(placed.size, CGSize(width: 100, height: 44))

        // A short piece goes down whole. A long one is broken like any text.
        let word = SentenceFlow.Word(width: 30, height: 20, baseline: 15)
        func lines(_ many: Int, limit: CGFloat) -> [CGFloat] {
            let goesOn = [false, false] + Array(repeating: true, count: many - 1)
            return SentenceFlow.arrange(Array(repeating: word, count: many + 1), gaps: [false] + Array(repeating: true, count: many), goesOn: goesOn, limit: limit, space: 5, lineGap: 4).origins.map(\.y)
        }
        XCTAssertEqual(lines(2, limit: 110), [0, 0, 0], "it fits")
        XCTAssertEqual(lines(2, limit: 85), [0, 0, 24], "more than its share of the line, so it breaks")
        XCTAssertEqual(lines(2, limit: 99), [0, 0, 24])
        XCTAssertEqual(lines(3, limit: 180), [0, 0, 0, 0])
        XCTAssertEqual(lines(2, limit: 130), [0, 0, 0])
        XCTAssertEqual(lines(5, limit: 110), [0, 0, 0, 24, 24, 24])
        let two = SentenceFlow.arrange([word, word, word, word], gaps: [false, true, true, true], goesOn: [false, false, false, true], limit: 125, space: 5, lineGap: 4)
        XCTAssertEqual(two.origins.map(\.y), [0, 0, 24, 24], "a short piece goes to the next line whole")
    }

    func testPointingAtAPartOfTheScreen() {
        let places = MadeUp.choices("place", "").flatMap(\.items)
        let parts = ScreenPointer.parts(of: places)
        XCTAssertEqual(parts.filter { $0.box == [0, 0, 1, 1] }.map(\.id), ["screen"])
        XCTAssertEqual(ScreenPointer.part(at: CGPoint(x: 0.5, y: 0.5), in: parts)?.id, "screen")
        XCTAssertEqual(ScreenPointer.part(at: CGPoint(x: 0.5, y: 0.9), in: parts)?.id, "bottom-edge")
        XCTAssertEqual(ScreenPointer.part(at: CGPoint(x: 0.85, y: 0.8), in: parts)?.id, "corner")
    }

    func testOneThingStandsForAMoment() {
        func row(_ more: [String: String] = [:]) -> MomentValue {
            var row = MadeUp.put(MadeUp.row("r", "R", "Something happens.", [("☁️", 12, 0.05), ("🐟", 1, 0.4)], "#2E7D5B"), ["icon"], .none)
            for (at, value) in more { row = MadeUp.put(row, [at], .words(value)) }
            return row
        }
        XCTAssertEqual(MomentStill.one(of: row()), "🐟", "the biggest")
        XCTAssertEqual(MomentStill.one(of: row(["still": "picture:gold-coin"])), "gold-coin")
        XCTAssertEqual(MomentStill.one(of: row(["still": "picture:gold-coin", "icon": "picture:trophy"])), "trophy")
        XCTAssertNil(MomentStill.one(of: row(["still": "picture:gold-coin", "icon": "symbol:bell.fill"])), "a symbol is drawn by its name")
    }

    func testAStillIsTheSameEveryTime() {
        XCTAssertEqual(MomentStill.things(in: MadeUp.coins), MomentStill.things(in: MadeUp.coins))
        XCTAssertEqual(MomentStill.things(in: MadeUp.coins).count, 18)
        // A plane with sparks behind it is a plane on its tile.
        let plane: [String: Any] = ["play": "picture:paper-plane", "as": "plane", "with": ["force": "orbit"]]
        let sparks: [String: Any] = ["play": "picture:✨", "every": 350, "with": ["place": "plane", "size": 0.016]]
        XCTAssertEqual(MomentStill.things(in: MomentValue(any: ["id": "mine", "do": [plane, sparks]] as [String: Any])).map(\.name), ["paper-plane"])
    }

    func testRowsGoToTheStageAndBack() {
        XCTAssertEqual(MomentValue(any: MadeUp.coins.any), MadeUp.coins)
        XCTAssertEqual(MomentValue(any: ["a": true, "b": 1, "c": NSNull()] as [String: Any]), .fields(["a": .yes(true), "b": .number(1), "c": .none]))
    }
}
