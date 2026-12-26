// A game with friends on the Mac stage, against the stand-in page: what it is given, what it says, and what never
// leaves this computer. Nothing is seen or heard.
import AppKit
import XCTest
@testable import MomentStage

@MainActor final class MomentGameTests: XCTestCase {
    private func options(_ id: String = "g1") -> [String: Any] {
        ["id": id, "me": "Maya", "from": "Juno", "people": ["Juno", "Maya"]]
    }

    /// A game that wants keys and has one thing on the screen.
    private let keyed: [String: Any] = [
        "id": "pong", "words": "Pong", "shows": true,
        "send": [["c": "taps", "boxes": [["piece": 1, "box": [100, 100, 50, 40]]]], ["c": "wants", "pointer": true, "keys": true]],
    ]

    private func press(_ panel: MomentPanel, _ type: NSEvent.EventType, _ code: UInt16, _ characters: String) throws {
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
    }

    private func playing(_ rig: Rig) throws -> MomentPanel {
        XCTAssertTrue(rig.stage.game(keyed, with: options()))
        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" } && rig.panel != nil })
        rig.pause(0.1)
        return try XCTUnwrap(rig.panel)
    }

    private func asked(_ rig: Rig) throws -> [String: Any] {
        var got: [String: Any]?
        let page = try XCTUnwrap(rig.stage.live.first)
        page.call("return window.asked") { if case .success(let value) = $0 { got = value as? [String: Any] } }
        XCTAssertTrue(rig.until { got != nil })
        return try XCTUnwrap(got)
    }

    func testAGameStandsOnTheDisplayThePersonIsOn() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.screens = [Screen(id: 1, frame: Rig.nowhere()), Screen(id: 2, frame: Rig.nowhere(1))]
        rig.mouse = CGPoint(x: rig.screens[1].frame.midX, y: rig.screens[1].frame.midY)
        XCTAssertTrue(rig.stage.game(keyed, with: options()))
        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" } })
        XCTAssertEqual(rig.stage.live.map(\.display), [2])

        let got = try asked(rig)["options"] as? [String: Any]
        XCTAssertEqual(got?["me"] as? String, "Maya")
        XCTAssertEqual(got?["from"] as? String, "Juno")
        XCTAssertEqual(got?["people"] as? [String], ["Juno", "Maya"])
        XCTAssertEqual(got?["key"] as? String, "g1", "a game is stopped by its id")

        // Invited twice is invited once, wherever the pointer is by now.
        rig.mouse = CGPoint(x: rig.screens[0].frame.midX, y: rig.screens[0].frame.midY)
        XCTAssertTrue(rig.stage.game(keyed, with: options()))
        rig.pause(0.3)
        XCTAssertEqual(rig.stage.live.count, 1)
        XCTAssertEqual(rig.told.filter { $0.word == "words" }.count, 1)
    }

    func testNoGameOverAQuestionOfTheMac() throws {
        let rig = try Rig()
        defer { rig.close() }
        // The rows name them, before any page has run.
        try FileManager.default.createDirectory(at: rig.root.appendingPathComponent("built-stored-bytes"), withIntermediateDirectories: true)
        try Data(#"{"askers":{"com.apple.SecurityAgent":{}}}"#.utf8)
            .write(to: rig.root.appendingPathComponent("built-stored-bytes/data.json"))
        rig.windows = [rig.window(200, 200, 400, 200, of: 7)]
        rig.programs = [7: "com.apple.SecurityAgent"]
        XCTAssertFalse(rig.stage.game(keyed, with: options()), "a password is being asked for")
        XCTAssertFalse(rig.stage.playing)
        rig.windows = []
        XCTAssertTrue(rig.stage.game(keyed, with: options()))
    }

    func testWhatAGameSaysGoesOutAndWhatComesGoesIn() throws {
        let rig = try Rig()
        defer { rig.close() }
        _ = try playing(rig)
        let answer: [[String: Any]] = [
            ["c": "send", "message": ["say": "game", "id": "g1", "k": "at"], "lane": "cursor"],
            ["c": "send", "message": ["say": "game", "id": "g1", "k": "do"], "lane": "control", "to": "Juno"],
            // Not this game's, and not a game's: a page can't send these.
            ["c": "send", "message": ["say": "game", "id": "other", "k": "do"], "lane": "control"],
            ["c": "send", "message": ["say": "ask", "id": "g1"], "lane": "control"],
        ]
        rig.stage.heard(["say": "game", "id": "g1", "k": "now", "answer": answer], from: "Juno")
        rig.stage.heard(["say": "game", "id": "other", "k": "now"], from: "Juno")
        XCTAssertTrue(rig.until { rig.sent.count == 2 })
        rig.pause(0.2)
        XCTAssertEqual(rig.sent.map(\.lane), ["cursor", "control"])
        XCTAssertEqual(rig.sent.map(\.to), [nil, "Juno"])
        XCTAssertEqual(rig.sent.map { $0.message["type"] as? String }, ["moment", "moment"])
        XCTAssertEqual(rig.sent.map { $0.message["k"] as? String }, ["at", "do"])
        XCTAssertEqual(rig.tells("arrived").count, 1, "another game's message is not ours")
        XCTAssertEqual(rig.tells("arrived")[0]["from"] as? String, "Juno")

        rig.stage.left(id: "g1", name: "Juno")
        rig.stage.left(id: "other", name: "Juno")
        XCTAssertTrue(rig.until { !rig.tells("left").isEmpty })
        rig.pause(0.1)
        XCTAssertEqual(rig.tells("left").count, 1)
    }

    func testStopSaysByeToTheOthers() throws {
        let rig = try Rig()
        defer { rig.close() }
        let panel = try playing(rig)
        rig.stage.stop()
        XCTAssertFalse(panel.isVisible, "gone before the page is asked")
        XCTAssertFalse(rig.stage.playing)
        XCTAssertTrue(rig.until { !rig.sent.isEmpty && !rig.ended("stopped").isEmpty })
        XCTAssertEqual(rig.sent.map { $0.message["k"] as? String }, ["bye"])
        XCTAssertEqual(rig.ended("stopped").count, 1)
    }

    func testEscapeTakesThisPersonOutAtOnce() throws {
        let rig = try Rig()
        defer { rig.close() }
        let panel = try playing(rig)
        rig.stage.clicked(panel)
        XCTAssertTrue(panel.canBecomeKey)
        try press(panel, .keyDown, 53, "\u{1B}")
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertTrue(rig.until { !rig.sent.isEmpty && !rig.stage.playing })
        XCTAssertEqual(rig.sent.map { $0.message["k"] as? String }, ["bye"])
        XCTAssertEqual(rig.ended("stopped").first?["key"] as? String, "g1")
    }

    /// The person clicks into the game, types, then works in another program. Only the first letter is the game's.
    func testWhatIsTypedInAnotherAppNeverReachesTheGame() throws {
        let rig = try Rig()
        defer { rig.close() }
        let panel = try playing(rig)
        // Theirs, standing for another program's window.
        let other = NSWindow(contentRect: Rig.nowhere(2), styleMask: [.borderless], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        func elsewhere(_ letter: String) throws {
            NSApplication.shared.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: other.windowNumber, context: nil,
                characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 0)))
        }
        try elsewhere("a")
        rig.pause(0.2)
        XCTAssertEqual(rig.tells("key").count, 0, "nothing before a click into the game")
        XCTAssertEqual(rig.keysTaken, 0)

        rig.stage.clicked(panel)
        try press(panel, .keyDown, 1, "s")
        XCTAssertTrue(rig.until { rig.tells("key").count == 1 })

        // A press in another program.
        rig.stage.pressedElsewhere()
        XCTAssertEqual(rig.keysDropped, 1)
        XCTAssertFalse(panel.canBecomeKey)
        try elsewhere("p")
        // The page asks for keys again with every change: without a new click it gets none.
        rig.stage.heard(["id": "g1", "answer": [["c": "wants", "pointer": true, "keys": true]]], from: "Juno")
        rig.pause(0.3)
        XCTAssertEqual(rig.keysTaken, 1)

        // Another window takes the keys without a press, as the window switcher does.
        rig.stage.clicked(panel)
        XCTAssertEqual(rig.keysTaken, 2)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertFalse(panel.canBecomeKey)
        // It goes down once, and is let go when the keys go back. No other letter came.
        XCTAssertEqual(rig.tells("key").map { $0["name"] as? String }, ["s", "s"])
        XCTAssertEqual(rig.tells("key").map { $0["down"] as? Bool }, [true, false])
        XCTAssertTrue(MomentStage.watched.isDisjoint(with: [.keyDown, .keyUp, .flagsChanged]), "no key of another program is watched")
    }
}
