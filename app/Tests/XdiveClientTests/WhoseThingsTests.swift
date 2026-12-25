import AppKit
import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// Whose things are on the screen, and what happens when you hide one person's, see only theirs, or take them off.
@MainActor
@Suite(.motion(reduced: false)) struct WhoseThingsTests {
    /// Juno drew twice and stuck a sticker. You wrote a note and stuck a sticker, each under another name for you. An AI without a
    /// name drew a line.
    @MainActor final class Screen {
        let day: LiveCursorsTests.Day
        let marks = LiveMarks(look: MarkDay.look, card: MarkDay.card)
        let hand = StickerDirectOverlayController(transport: { _ in (Data(), 200) })
        let panel = ScreenLayerHostController()
        let things: WhoseThings
        var onPanel: [ScreenLayerHostController.MadeThing] = [
            .init(id: "line", by: "chat-Juno", kind: "mark"), .init(id: "note", by: "actor:human", kind: "note"), .init(id: "x", by: "mcp_rust_1f", kind: "mark"),
        ]
        var settings: CursorSettings { day.cursors.settings }

        init() async throws {
            day = try LiveCursorsTests.Day(["Juno", "Kai"])
            hand.displays = { [] }
            things = WhoseThings(cursors: day.cursors, marks: marks, panel: panel, stickers: hand)
            things.yours = { ("Alex", "actor:alex") }
            things.look = { [unowned self] in onPanel }
            marks.runLook = { work, back in back(work()) }
            marks.screens = [MarkDay.screen]
            marks.show([MarkDay.circle("ring", by: "chat-Juno", at: MarkDay.spot(100, 100))], now: day.now)
            for (id, by) in [("star", "Juno"), ("cat", "actor:alex")] { hand.upsertLocalSticker(StickerPlacement(id: id, src: "", madeBy: by)) }
            await look()
        }

        subscript(_ name: String) -> WhoseThings.Somebody? { things.people.first { $0.name == name } }
        /// What was chosen has reached everything that draws.
        func look() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            await things.refresh()
        }
        func pass(_ seconds: Double) {
            let end = day.now + seconds
            while day.now < end {
                day.pass(1.0 / 60)
                marks.step(now: day.now)
            }
        }
        var stickers: [String] { hand.visibleStickers.map(\.id).sorted() }
        var ring: Double? { marks.shown.first?.opacity }
    }

    @Test func everybodyWithSomethingThereIsNamedOnce() async throws {
        let screen = try await Screen()
        #expect(screen.things.people.map(\.name) == ["You", "An AI", "Juno"])
        #expect(screen.things.people.map(\.what) == ["1 note, 1 sticker", "1 drawing", "2 drawings, 1 sticker"])
        #expect(screen["Juno"]?.actor?.id == "present:Juno" && screen["You"]?.isYou == true)
        #expect(!screen.things.people.contains { !$0.isShown })
        #expect(WhoseThings.words(for: ["mark", "gif", "meme", "a2ui"]) == "2 stickers, 1 card, 1 drawing")
    }

    @Test func hidingSomebodyHidesAllOfTheirsAndNothingElseAndStaysSo() async throws {
        let screen = try await Screen()
        screen.pass(2)
        #expect(screen.ring == 1)
        screen.things.toggle(try #require(screen["Juno"]))
        await screen.look()
        #expect(["chat-Juno", "present:Juno", "Juno", " juno"].allSatisfy { !screen.things.shows($0) })
        #expect(["actor:me", "actor:alex", "Kai", "mcp_rust_1f", "somebody new"].allSatisfy(screen.things.shows))
        #expect(screen.stickers == ["cat"])
        screen.pass(1)
        #expect(screen.ring == 0, "its mark fades")
        #expect(screen["Juno"]?.isShown == false && screen["Juno"]?.what == "2 drawings, 1 sticker")

        // The next start of the app knows it, and the cursor itself is not touched.
        let again = CursorSettings(defaults: screen.day.store)
        #expect(again.now(for: ["present:juno"]).things == false && again.isShown("present:Juno"))

        // With nothing of theirs left they are still there to show again.
        screen.onPanel = []
        screen.hand.clear(id: "star")
        screen.marks.clearAll()
        screen.pass(1)
        await screen.look()
        #expect(screen["Juno"]?.what == "" && screen["An AI"] == nil)
        screen.things.toggle(try #require(screen["Juno"]))
        await screen.look()
        #expect(screen["Juno"] == nil && screen.things.shows("Juno") && screen.settings.choices.isEmpty)
    }

    @Test func onlyOnesThingsAlsoHidesWhatSomebodyNewMakes() async throws {
        let screen = try await Screen()
        screen.things.toggleOnly(try #require(screen["Juno"]))
        await screen.look()
        #expect(!screen.things.showsEverybodys && screen.things.shows("Juno"))
        #expect(["actor:me", "actor:alex", "Kai", "somebody new"].allSatisfy { !screen.things.shows($0) })
        #expect(screen.stickers == ["star"])
        screen.things.toggleOnly(try #require(screen["Juno"]))
        await screen.look()
        #expect(screen.stickers == ["cat", "star"] && screen.settings.choices.isEmpty)
    }

    @Test func whatYouTakeOffComesBackUntilTheLineIsGone() async throws {
        let screen = try await Screen()
        screen.pass(2)
        screen.things.takeOff(try #require(screen["Juno"]))
        await screen.look()
        #expect(screen["Juno"] == nil && screen.stickers == ["cat"])
        #expect(screen.day.cursors.note?.words == "Juno's things are gone")
        screen.day.cursors.takeBack()
        await screen.look()
        #expect(screen["Juno"]?.isShown == true && screen.stickers == ["cat", "star"] && screen.marks.shown.count == 1)

        screen.things.takeOff(try #require(screen["Juno"]))
        screen.pass(LiveCursorsTests.look.seconds.note + 1)
        screen.onPanel.removeAll { $0.by == "chat-Juno" }  // the panel was told too
        await screen.look()
        #expect(screen.hand.stickers.map(\.id) == ["cat"] && screen.marks.shown.isEmpty && screen["Juno"] == nil)
        #expect(screen.things.shows("Juno") && screen.settings.choices.isEmpty, "what it makes next shows")
    }

    /// Changing something else meanwhile doesn't bring back what you took off.
    @Test func theNextChangeMakesItFinal() async throws {
        let screen = try await Screen()
        screen.things.takeOff(try #require(screen["Juno"]))
        screen.day.cursors.change("Everyone is hidden", at: nil) { $0.show([CursorSettings.everybody: .none]) }
        #expect(screen.hand.stickers.map(\.id) == ["cat"])
        screen.day.cursors.takeBack()
        await screen.look()
        #expect(screen.hand.stickers.map(\.id) == ["cat"] && screen.settings.choices.isEmpty)
    }

    /// The page that ships with the app does what it is told, for lines and for everything else.
    @Test func theRealPanelHidesAndTakesOffByMaker() async throws {
        let page = try await DrawingPage()
        func run(_ script: String?) async throws { try await page.run(script) }
        func seen() async throws -> [Int] {
            let seen = try await page.seen()
            return [seen.lines, seen.cards]
        }
        for (id, by, y) in [("one", "chat-Juno", 100.0), ("two", "Juno", 150), ("mine", "actor:human", 200)] {
            var line = ScreenLayerOp(kind: "line", nums: [100, y, 300, y], id: id)
            line.params["by"] = .string(by)
            try await run(ScreenLayerHostController.scriptForPushOperation(line.bridgeOperationPayload()))
        }
        try await run(ScreenLayerHostController.scriptForPutItem(["id": "note", "kind": "note", "made_by": "chat-Juno", "x": 20, "y": 300, "data": ["text": "Hi"]]))
        #expect(try await seen() == [3, 1])
        try await run(ScreenLayerHostController.scriptForMakers(.init(by: ["chat-juno": false, "juno": false])))
        #expect(try await seen() == [1, 0])
        try await run(ScreenLayerHostController.scriptForMakers(.init(others: false, by: ["juno": true])))
        #expect(try await seen() == [1, 0])
        // Rubbing out counts, whoever is hidden.
        try await run(ScreenLayerHostController.scriptForPushOperation(ScreenLayerOp(kind: "erase", id: "two").bridgeOperationPayload()))
        #expect(try await seen() == [0, 0])
        try await run(ScreenLayerHostController.scriptForMakers(.init()))
        #expect(try await seen() == [2, 1])
        try await run(ScreenLayerHostController.scriptForTakeAway(["chat-Juno"]))
        #expect(try await seen() == [1, 0])
    }

    /// While you draw, the bar has the face of everybody whose things are there. Pressing one shows only theirs, and again everybody's.
    @Test func theDrawingBarHasTheirFaces() async throws {
        let screen = try await Screen()
        #expect(screen.panel.makers?.people.map(\.name) == ["You", "An AI", "Juno"] && screen.panel.makers?.people.contains { !$0.face.isEmpty } == false)
        screen.panel.setInteractive(true)
        defer { screen.panel.setInteractive(false) }
        await screen.look()
        let people = try #require(screen.panel.makers?.people)
        #expect(people.allSatisfy { $0.face.hasPrefix("data:image/png;base64,") && $0.shown } && Set(people.map(\.face)).count == 3)
        #expect(people.first?.makers == ["actor:alex", "actor:human"])
        #expect(screen["You"]?.face == "Alex")

        func press(_ name: String) async { screen.panel.handleScriptMessage(body: ["type": "people:only", "payload": ["id": people.first { $0.name == name }?.id]]); await screen.look() }
        await press("Juno")
        #expect(screen.panel.makers?.others == false && screen.panel.makers?.by["juno"] == true && screen.stickers == ["star"])
        #expect(screen.panel.makers?.people.map(\.shown) == [false, false, true])
        await press("Juno")
        #expect(screen.panel.makers?.others == true && screen.panel.makers?.by == [:] && screen.stickers == ["cat", "star"])
    }
}
