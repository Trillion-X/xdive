import AppKit
import SwiftUI
import XCTest
@testable import MomentMaker
@testable import ScreenLookMacChrome

/// The ready-made host, with a made-up keeper behind it that writes down what it is asked.
@MainActor
final class MomentKeeperTests: XCTestCase {
    private var asked: [[String: Any]] = []
    private var answers: [String: [String: Any]] = [:]
    private var notes: [String] = []
    private var soft: [String?] = []
    private var keeper: MomentKeeper!
    private var host: MomentMakerHost!

    private let chime: [String: Any] = ["id": "chime", "name": "Chime", "words": "One small bell.", "icon": "symbol:bell.fill", "do": [["play": "sound:ding"]]]

    override func setUp() async throws {
        keeper = MomentKeeper(
            ask: { [unowned self] question, _ in
                asked.append(question)
                return answers[question["op"] as? String ?? ""] ?? ["ok": true]
            },
            note: { [unowned self] in notes.append($0) },
            still: { _, _ in nil }, alive: { _, _ in nil },
            softly: { [unowned self] in soft.append($0) }
        )
        host = keeper.host
        answers["moments_find"] = ["ok": true, "groups": [["id": "buttons", "name": "Buttons", "items": [["id": "chime", "name": "Chime", "words": "One small bell.", "icon": "symbol:bell.fill", "loved": true, "value": chime]]]]]
        answers["moments_read"] = ["ok": true, "row": chime, "yours": false, "loved": true, "sentence": ["parts": [["words": "It plays a "], ["words": "bell", "at": "do.0.play", "kind": "sound", "value": "sound:ding"]], "head": [["words": "its icon", "at": "icon", "kind": "icon", "value": "symbol:bell.fill"]]]]
    }

    private func row(_ more: [String: Any] = [:]) -> MomentValue { MomentValue(any: chime.merging(more) { $1 }) }
    /// What is asked in a task of its own is there a moment later.
    private func waitFor(_ right: @escaping () -> Bool) async {
        for _ in 0..<200 where !right() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(right(), "\(asked) \(notes)")
    }

    func testWhatIsKeptIsNamedAndWhatIsChangedIsSentWhole() async throws {
        let found = await host.find(.moments("bell"))
        XCTAssertEqual(found.first?.items.first?.symbol, "bell.fill")
        XCTAssertEqual(found.first?.items.first?.loved, true)
        host.play(found[0].items[0].value, .now)
        await waitFor { self.asked.count == 2 }
        XCTAssertEqual(asked[1]["id"] as? String, "chime")
        XCTAssertNil(asked[1]["row"])
        host.play(row(["name": "Bell"]), .now)
        await waitFor { self.asked.count == 3 }
        XCTAssertNil(asked[2]["id"])
        XCTAssertEqual((asked[2]["row"] as? [String: Any])?["name"] as? String, "Bell")
    }

    func testOneThatHasToKnowSomethingFirstOpensThatQuestion() async throws {
        let one = row(["id": "one", "blanks": ["who": ["label": "Who stays?", "kind": "person"]]])
        answers["moments_find"] = ["ok": true, "groups": [["id": "cursors", "name": "Cursors", "items": [["id": "one", "name": "Just this one", "asks": "blanks.who.start", "value": one.any]]]]]
        answers["moments_read"] = ["ok": true, "row": one.any, "sentence": ["parts": [["words": "Show "], ["words": "somebody I pick’s", "at": "blanks.who.start", "kind": "person", "value": NSNull()], ["words": " cursor."]]]]
        let model = MomentMakerModel(host: host, look: try MadeUp.look())
        model.look()
        await model.settled()
        let tile = try XCTUnwrap(model.sections.first?.tiles.first)
        model.click(tile)
        await model.card?.settled()
        XCTAssertEqual(model.card?.open, "blanks.who.start")
        XCTAssertFalse(asked.contains { $0["op"] as? String == "moments_play" }, "it doesn't play half of itself")
    }

    func testATileIsNeverReadAloudWithBrackets() async throws {
        let plane = row(["id": "plane", "words": "{name} folded a plane."])
        answers["moments_read"] = ["ok": true, "row": plane.any, "words": "Somebody folded a plane."]
        let item = try await keeper.moment("plane")
        XCTAssertEqual(item.words, "Somebody folded a plane.")
        XCTAssertEqual(MomentItem(moment: plane).words, "", "one that nobody has read yet")
        XCTAssertEqual(MomentItem(moment: row()).words, "One small bell.")
    }

    func testAListIsAskedForByTheWordItIsFor() async {
        _ = await host.find(.choices(kind: "event", words: "nobody", row: row(), at: "ends.0"))
        XCTAssertEqual(["choices", "words", "at"].map { asked.last?[$0] as? String }, ["event", "nobody", "ends.0"])
    }

    func testTheSentenceAndTheHeadAreOneQuestion() async {
        let words = await host.read(row())
        let head = await host.head?(row())
        XCTAssertEqual(words.compactMap(\.at), ["do.0.play"])
        XCTAssertEqual(head?.first?.value, .words("symbol:bell.fill"))
        XCTAssertEqual(asked.count, 1)
    }

    func testHowARowStandsIsTheSameQuestionAndIsNeverRemembered() async throws {
        answers["moments_read"]?.merge(["comes": "When somebody buys something", "on": true, "forget": "as-it-came"]) { $1 }
        _ = await host.find(.moments(""))
        asked = []
        _ = await host.read(row())
        _ = await host.head?(row())
        let stands = await host.stands?(row())
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(stands, MomentStanding(comes: "When somebody buys something", on: true, isKept: true, leaves: .theOriginal))
        answers["moments_read"]?["on"] = false
        _ = await host.read(row())
        let now = await host.stands?(row())
        XCTAssertEqual(now?.on, false, "somebody switched it off meanwhile")
        let changed = await host.stands?(row(["name": "Bell"]))
        XCTAssertEqual(changed?.isKept, false)
        answers["moments_read"] = ["ok": false, "words": "There is no moment."]
        let nobody = await host.stands?(row(["id": "nobody"]))
        XCTAssertNil(nobody)
    }

    func testOnlyWhatCameWithThePlayerIsReadyMade() async {
        answers["moments_find"] = ["ok": true, "groups": [
            ["id": "home", "name": "The show", "home": true, "items": []], ["id": "own:mine", "name": "Mine", "home": false, "items": []],
            ["id": "yours", "name": "Yours", "home": false, "items": []], ["id": "party", "name": "Party", "home": false, "items": [["id": "chime", "comes": "When I say “ding”", "on": true, "value": chime]]],
        ]]
        let groups = await host.find(.moments(""))
        XCTAssertEqual(groups.filter(\.isReadyMade).map(\.id), ["party"])
        XCTAssertEqual(groups.last?.items.first?.comes, "When I say “ding”")
        XCTAssertEqual(groups.last?.items.first?.on, true)
    }

    func testTheSwitchNamesItAndKeepsWhatWasChangedFirst() async throws {
        _ = await host.find(.moments(""))
        answers["moments_change"] = ["ok": true, "row": chime, "comes": "When somebody buys something", "on": true]
        let on = try await host.keep(.on(row(), true))
        XCTAssertTrue(on.on)
        XCTAssertEqual(asked.last?["id"] as? String, "chime")
        XCTAssertEqual(asked.last?["on"] as? Bool, true)
        XCTAssertEqual(asked.filter { $0["op"] as? String == "moments_change" }.count, 1, "there was nothing to keep")

        asked = []
        answers["moments_change"] = ["ok": true, "row": row(["name": "Bell"]).any, "yours": true, "on": true]
        _ = try await host.keep(.on(row(["name": "Bell"]), true))
        XCTAssertEqual(asked.map { $0["op"] as? String }, ["moments_read", "moments_change", "moments_change"])
        XCTAssertEqual((asked[1]["row"] as? [String: Any])?["name"] as? String, "Bell")
        XCTAssertNil(asked[1]["on"])
        XCTAssertEqual(asked[2]["on"] as? Bool, true)

        asked = []
        _ = try await host.keep(.on(row(["name": "Another"]), false))
        XCTAssertEqual(asked.map { $0["op"] as? String }, ["moments_change"], "switching off keeps nothing")
        XCTAssertEqual(asked[0]["on"] as? Bool, false)
        XCTAssertNil(asked[0]["row"])
    }

    func testNothingIsSwitchedOnBeforeItKnowsWhatItHasTo() async throws {
        answers["moments_read"]?["asks"] = "blanks.who.start"
        let item = try await host.keep(.on(row(), true))
        XCTAssertEqual(item.asks, "blanks.who.start")
        XCTAssertEqual(asked.map { $0["op"] as? String }, ["moments_read"])
    }

    func testWhatIsThrownAwayIsForgottenHereTooAndComesBack() async throws {
        _ = await host.find(.moments(""))
        XCTAssertNotNil(keeper.known("chime"))
        try await host.forget?(row(), false)
        XCTAssertEqual([asked.last?["op"] as? String, asked.last?["id"] as? String], ["moments_forget", "chime"])
        XCTAssertNil(asked.last?["undo"])
        XCTAssertNil(keeper.known("chime"))
        answers["moments_forget"] = ["ok": true, "row": chime, "yours": true]
        try await host.forget?(row(), true)
        XCTAssertEqual(asked.last?["undo"] as? Bool, true)
        XCTAssertEqual(keeper.known("chime"), row())
    }

    func testChangingKeepsNothingAndKeepingKnowsWhichOneItIs() async throws {
        answers["moments_change"] = ["ok": true, "row": row(["name": "Bell"]).any, "yours": true]
        let changed = try await host.put(row(), "name", .words("Bell"))
        XCTAssertEqual(changed["name"], .words("Bell"))
        XCTAssertEqual(asked.last?["keep"] as? Bool, false)
        answers["moments_make"] = ["ok": true, "row": row(["id": "chime-2", "name": "Bell"]).any, "yours": true]
        let new = try await host.keep(.moment(changed))
        XCTAssertEqual(asked.last?["op"] as? String, "moments_make", "nobody has seen a kept one with this id")
        XCTAssertEqual(new.id, "chime-2")
        _ = try await host.keep(.moment(new.value))
        XCTAssertEqual([asked.last?["op"] as? String, asked.last?["id"] as? String], ["moments_change", "chime-2"])
    }

    func testWhatAnAIWroteIsKeptUnderTheNameTheKeeperKnows() async throws {
        answers["moments_make"] = ["ok": true, "row": row(["id": "party"]).any, "making": "made-7"]
        let made = try await host.make("a party", nil)
        XCTAssertEqual(asked.last?["words"] as? String, "a party")
        _ = try await host.keep(.moment(made))
        XCTAssertEqual(asked.last?["making"] as? String, "made-7")
        answers["moments_change"] = ["ok": true, "row": row(["id": "party", "name": "Slower"]).any]
        _ = try await host.make("slower", made)
        XCTAssertEqual([asked.last?["id"] as? String, asked.last?["words"] as? String], ["party", "slower"])
        XCTAssertEqual(asked.last?["keep"] as? Bool, false)
    }

    func testAHeartOnOneThatIsNotKeptKeepsItFirst() async throws {
        answers["moments_make"] = ["ok": true, "row": row(["id": "new"]).any, "yours": true]
        answers["moments_change"] = ["ok": true, "row": row(["id": "new"]).any, "yours": true, "loved": true]
        let loved = try await host.keep(.love(row(["id": "new"]), true))
        XCTAssertEqual(asked.map { $0["op"] as? String }, ["moments_make", "moments_change"])
        XCTAssertEqual(asked.last?["loved"] as? Bool, true)
        XCTAssertTrue(loved.loved)
    }

    func testANoIsSaidInItsOwnWords() async {
        answers["moments_play"] = ["ok": false, "kind": "nothing", "words": "There is no moment “chime”."]
        host.play(row(), .now)
        await waitFor { self.notes == ["There is no moment “chime”."] }
        answers["moments_play"] = ["ok": true, "answer": "play", "run_key": "r1", "words": NSNull()]
        host.play(row(), .now)
        await waitFor { self.asked.count == 2 }
        XCTAssertEqual(notes.count, 1, "nothing is said when it plays")
    }

    func testASoundUnderThePointerIsLetGoAndNothingElseStops() async {
        host.play(.words("sound:ding"), .softly)
        host.stop("ding")
        XCTAssertEqual(soft, ["sound:ding", nil])
        host.stop("chime")
        await waitFor { self.asked.count == 1 }
        XCTAssertEqual(asked[0]["id"] as? String, "chime")
        host.stop(nil)
        await waitFor { self.asked.count == 2 }
        XCTAssertNil(asked[1]["id"])
    }

    func testAPhotoIsMadeUprightAndSmallAndADrawableOneStaysAsItIs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("photos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func photo(_ name: String, _ type: String, _ wide: Int, _ tall: Int, _ facts: [CFString: Any] = [:]) throws -> URL {
            let page = try XCTUnwrap(CGContext(data: nil, width: wide, height: tall, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            page.setFillColor(.init(red: 0.2, green: 0.6, blue: 0.4, alpha: 1))
            page.fill(CGRect(x: 0, y: 0, width: wide, height: tall))
            let file = folder.appendingPathComponent(name)
            let writes = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, type as CFString, 1, nil))
            CGImageDestinationAddImage(writes, try XCTUnwrap(page.makeImage()), facts as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(writes))
            return file
        }
        let small = try photo("star.png", "public.png", 64, 64)
        XCTAssertEqual(OwnPicture.ready(small), small)
        let words = folder.appendingPathComponent("song.mp3")
        try Data("no picture".utf8).write(to: words)
        XCTAssertEqual(OwnPicture.ready(words), words, "a sound goes as it is")

        // On its side, as a phone writes it: wide in the file, and tall for whoever looks at it.
        for (name, type) in [("My dog.jpg", "public.jpeg"), ("My cat.tiff", "public.tiff")] {
            let ready = OwnPicture.ready(try photo(name, type, 3000, 2000, [kCGImagePropertyOrientation: 6]))
            XCTAssertEqual(ready.lastPathComponent, "\(name.prefix(6)).png")
            let made = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: ready)))
            XCTAssertEqual(made.pixelsHigh, 1024, name)
            XCTAssertLessThan(made.pixelsWide, made.pixelsHigh, name)
            try FileManager.default.removeItem(at: ready.deletingLastPathComponent())
        }

        answers["moments_piece"] = ["ok": true, "kind": "picture", "id": "my-dog", "name": "My dog", "value": "picture:my-dog"]
        let brought = try await host.keep(.picture(Data(contentsOf: small)))
        XCTAssertEqual(brought.value, .words("picture:my-dog"))
        let sent = try XCTUnwrap(asked.last?["file"] as? String)
        XCTAssertEqual((sent as NSString).lastPathComponent, "My picture.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent), "the service has its copy, so ours is gone")
    }
}
