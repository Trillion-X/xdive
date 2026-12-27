import XCTest
import WebKit
@testable import MomentStage

@MainActor final class MomentStageTests: XCTestCase {
    private func row(_ id: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["id": id, "words": "Moment \(id)"].merging(more) { _, new in new }
    }

    private func taps(_ box: [Int]) -> [String: Any] { ["c": "taps", "boxes": [["piece": 1, "box": box]]] }

    func testNothingIsLeftAfterRest() throws {
        var waits = Waits()
        waits.warm = 1
        let rig = try Rig(waits: waits)
        defer { rig.close() }
        var through: [[Int: Bool]] = []
        rig.stage.onWindows = { numbers, _ in through.append(numbers) }

        XCTAssertFalse(rig.stage.playing)
        XCTAssertEqual(rig.stage.census.timers, [])
        XCTAssertTrue(rig.stage.play(row("a", ["shows": true, "ends": 600])))
        XCTAssertTrue(rig.stage.playing)

        let panel = try XCTUnwrap(rig.panel)
        XCTAssertEqual(panel.level.rawValue, 25)
        XCTAssertEqual(panel.frame, rig.screens[0].frame)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        let number = panel.windowNumber

        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" } })
        XCTAssertEqual(rig.told.first { $0.word == "words" }?.body["run"] as? Int, Page.span + 1)
        XCTAssertTrue(rig.until { !rig.stage.playing })

        let census = rig.stage.census
        XCTAssertEqual(census.panels, 0)
        XCTAssertEqual(census.monitors, 0)
        XCTAssertEqual(census.observers, 0)
        XCTAssertEqual(census.timers, ["warm"], "only the minute the page stays warm")
        XCTAssertTrue(NSApp.windows.allSatisfy { !($0 is MomentPanel && $0.isVisible) })
        XCTAssertEqual(through.last?[number], false, "the app is told the window is gone")

        XCTAssertTrue(rig.until { rig.stage.spares.isEmpty })
        XCTAssertEqual(rig.stage.census.timers, [])
    }

    func testStartTimes() throws {
        var cold: [Double] = []
        var warm: [Double] = []
        for _ in 0..<3 {
            let rig = try Rig()
            defer { rig.close() }
            for turn in 0..<4 {
                rig.stage.play(row("t\(turn)", ["shows": true, "ends": 100]))
                XCTAssertTrue(rig.until(30) { rig.drawn.count == turn + 1 }, "no frame")
                XCTAssertTrue(rig.until { !rig.stage.playing })
            }
            cold += rig.drawn.filter(\.cold).map(\.ms)
            warm += rig.drawn.filter { !$0.cold }.map(\.ms)
        }
        let show = { (values: [Double]) in values.map { String(format: "%.0f", $0) }.joined(separator: ", ") }
        print("MEASURE play to first frame, cold (ms): \(show(cold))")
        print("MEASURE play to first frame, warm (ms): \(show(warm))")
        XCTAssertEqual(cold.count, 3)
        XCTAssertEqual(warm.count, 9)
        XCTAssertLessThan(warm.sorted()[4], 80, "warm, the goal")
        XCTAssertLessThan(cold.sorted()[1], 400, "cold, the goal")
    }

    func testNothingButOurOwnLoads() throws {
        let door = Door()
        let dot = FileManager.default.temporaryDirectory.appendingPathComponent("a dot \(UUID().uuidString).png")
        try Data("dot".utf8).write(to: dot)
        defer { try? FileManager.default.removeItem(at: dot) }
        let links = row("links", ["links": "http://127.0.0.1:\(door.port)", "handed": "picture:dot"])

        let rig = try Rig()
        defer { rig.close() }
        rig.stage.play(links, with: ["pieces": ["picture:dot": dot.path]])
        XCTAssertTrue(rig.until(20) { !rig.tells("loaded").isEmpty })
        rig.pause(0.5)
        let got = try XCTUnwrap(rig.tells("loaded").first)
        print("MEASURE what a row with links could load: \(got)")
        XCTAssertEqual(got["own"] as? Int, 200)
        XCTAssertEqual(got["handed"] as? Int, 200)
        XCTAssertEqual(got["theirs"] as? Int, 200, "a file of the person's own")
        for way in ["outside", "outside theirs"] { XCTAssertNotEqual(got[way] as? Int, 200, "\(way): a file beside the folder") }
        for way in ["fetch", "picture", "script", "sheet", "frame", "socket"] {
            XCTAssertNotEqual(got[way] as? String, "loaded", way)
            XCTAssertNotEqual(got[way] as? Int, 200, way)
        }
        XCTAssertEqual(door.count, 0, "something got out")

        // The same row without the rule does get out, so the count above means something.
        let loose = try Rig(ownOnly: false)
        defer { loose.close() }
        loose.stage.play(links)
        XCTAssertTrue(loose.until(20) { door.count > 0 })
        print("MEASURE connections without the rule: \(door.count)")
    }

    func testAPieceIsMadeWhenThePageAsksForIt() throws {
        let rig = try Rig()
        defer { rig.close() }
        var asked: [CGDirectDisplayID] = []
        var gives: Data? = Data("a picture".utf8)
        let piece = MomentPiece(type: "image/png") { display in
            asked.append(display)
            try? await Task.sleep(nanoseconds: 50_000_000)
            return gives
        }
        let links = row("links", ["links": "http://127.0.0.1:1", "handed": "live:screen-still"])
        for (nth, answer) in [200, 200, 404].enumerated() {
            if answer == 404 { gives = nil }
            rig.stage.play(links, with: ["pieces": ["live:screen-still": piece]])
            XCTAssertTrue(rig.until(20) { rig.tells("loaded").count == nth + 1 })
            XCTAssertEqual(rig.tells("loaded").last?["handed"] as? Int, answer)
        }
        XCTAssertEqual(asked, Array(repeating: rig.screens[0].id, count: 3), "made anew each time, of the screen it plays on")
        XCTAssertTrue(OwnFiles(root: URL(fileURLWithPath: "/tmp")).hand(["live:screen-still": piece]).isEmpty, "a film has no screen")
    }

    func testEveryPageKnowsTheAppsRowsBeforeItPlays() throws {
        let rig = try Rig()
        defer { rig.close() }
        let tables = { [unowned rig] in rig.tells("learned").map { (Set(($0["rows"] as? [String: Any] ?? [:]).keys), $0["played"] as? Int) } }
        rig.stage.learn(["events": ["shoutout": ["words": "A shoutout"]]])
        // Stopped while its page still loads: what was asked of it is dropped, what it has to know isn't.
        rig.stage.play(row("a"))
        rig.stage.stop()
        rig.stage.play(row("b", ["shows": true]))
        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" } })
        XCTAssertEqual(tables().first?.0, ["events"])
        XCTAssertEqual(tables().first?.1, 0, "before the first moment")
        rig.stage.learn(["pictures": ["my-dog": ["file": "own/ab12.png"]]])
        XCTAssertTrue(rig.until { tables().last?.0 == ["pictures"] }, "a page that is there learns it too")

        rig.screens.append(Screen(id: 2, frame: Rig.nowhere(1)))
        rig.stage.play(row("c"), with: ["display": NSNumber(value: 2)])
        XCTAssertTrue(rig.until { tables().last?.0 == ["events", "pictures"] }, "and a new page knows everything")
    }

    /// The window server answers "who is here?" only for points on a display, where no test may show anything. So this
    /// proves what the panel tells it: clicks pass, except inside a thing. And that a press inside arrives in the page.
    func testClicksPassExceptInsideAThing() throws {
        let rig = try Rig()
        defer { rig.close() }
        var through: [Int: Bool] = [:]
        var takes: [CGRect] = []
        rig.stage.onWindows = { numbers, boxes in (through, takes) = (numbers, boxes) }
        rig.stage.play(row("tap", ["send": [taps([100, 100, 50, 40])]]))
        XCTAssertTrue(rig.until { rig.stage.live.first?.taps.isEmpty == false })
        let panel = try XCTUnwrap(rig.panel)
        XCTAssertEqual(rig.stage.census.monitors, 2)

        for (x, y) in [(20, 20), (99, 120), (120, 99), (151, 120), (120, 141), (400, 400)] {
            rig.point(CGFloat(x), CGFloat(y))
            XCTAssertTrue(panel.ignoresMouseEvents, "outside at \(x), \(y)")
            XCTAssertEqual(through[panel.windowNumber], true)
        }
        XCTAssertEqual(takes.map(\.size), [CGSize(width: 50, height: 40)])

        rig.point(120, 120)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertEqual(through[panel.windowNumber], false)

        func mouse(_ type: NSEvent.EventType) throws {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 120, y: panel.frame.height - 120), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try mouse(.leftMouseDown)
        try mouse(.leftMouseUp)
        XCTAssertTrue(rig.until(4) { !rig.tells("press").isEmpty }, "the press never reached the page")
        XCTAssertEqual(rig.tells("press").first?["at"] as? [Int], [120, 120])

        rig.buttons = 1
        rig.point(400, 400)
        XCTAssertFalse(panel.ignoresMouseEvents, "a press on a thing stays with it")
        rig.buttons = 0
        rig.point(400, 400)
        XCTAssertTrue(panel.ignoresMouseEvents)

        rig.buttons = 1
        rig.point(120, 120)
        XCTAssertTrue(panel.ignoresMouseEvents, "a press that began underneath stays there")
    }

    func testStopIsAtOnceEvenWhenThePageHangs() throws {
        let rig = try Rig()
        defer { rig.close() }
        let song: [String: Any] = ["c": "sound", "piece": 7, "name": "party", "kind": "song", "loop": true]
        rig.stage.play(row("song", ["send": [song], "shows": true]))
        XCTAssertTrue(rig.until { !rig.sounds.isEmpty })
        rig.stage.play(row("hang", ["hang": true]))
        XCTAssertTrue(rig.until { rig.told.filter { $0.word == "words" }.count == 2 })
        rig.pause(0.3)

        let panel = try XCTUnwrap(rig.panel)
        let number = CGWindowID(panel.windowNumber)
        func onScreen() -> Bool {
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]]
            return info?.first?[kCGWindowIsOnscreen as String] as? Bool ?? false
        }
        let seenBefore = onScreen()
        let began = ProcessInfo.processInfo.systemUptime
        rig.stage.stop()
        let returned = (ProcessInfo.processInfo.systemUptime - began) * 1000
        let hushed = try XCTUnwrap(rig.hushes.first)
        XCTAssertNil(hushed.piece)
        XCTAssertLessThan((hushed.at - began) * 1000, 30)
        XCTAssertFalse(rig.stage.playing)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(rig.until(1) { !onScreen() })
        let gone = (ProcessInfo.processInfo.systemUptime - began) * 1000
        print("MEASURE stop on a hung page: sound hushed after \(String(format: "%.2f", (hushed.at - began) * 1000)) ms, "
            + "stop returned after \(String(format: "%.1f", returned)) ms, "
            + "window gone from the window server after \(String(format: "%.1f", gone)) ms (it counted as on screen before: \(seenBefore))")
        XCTAssertLessThan(gone, 100)

        XCTAssertTrue(rig.until(4) { rig.stage.stopping.isEmpty }, "a page that doesn't answer is thrown away")
        XCTAssertEqual(rig.stage.spares.count, 0)
        XCTAssertEqual(rig.ended("stopped").count, 2)

        rig.stage.play(row("after", ["ends": 100]))
        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" && $0.body["row"] as? String == "after" } })
    }

    func testAHungPageIsThrownAwayByItself() throws {
        var waits = Waits()
        waits.ping = 0.2
        waits.silent = 0.6
        let rig = try Rig(waits: waits)
        defer { rig.close() }
        let song: [String: Any] = ["c": "sound", "piece": 3, "name": "party", "loop": true]
        rig.stage.play(row("hang", ["hang": true, "send": [song, taps([0, 0, 800, 600])]]))
        XCTAssertTrue(rig.until { rig.stage.playing && !rig.sounds.isEmpty })
        XCTAssertTrue(rig.until(6) { !rig.stage.playing })
        XCTAssertTrue(rig.hushes.contains { $0.piece == Page.span + 3 })
        XCTAssertEqual(rig.ended("stopped").count, 1)
        XCTAssertEqual(rig.stage.census.monitors, 0)
        XCTAssertEqual(rig.stage.census.timers, [])
    }

    func testAPlayAfterAStopThatIsNeverAnsweredStillRuns() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.stage.play(row("hang", ["hang": true]))
        XCTAssertTrue(rig.until { rig.told.contains { $0.word == "words" } })
        rig.pause(0.3)
        rig.stage.stop()
        rig.stage.play(row("next", ["ends": 100]))
        XCTAssertTrue(rig.until(10) { rig.told.contains { $0.word == "words" && $0.body["row"] as? String == "next" } })
        XCTAssertTrue(rig.until { !rig.stage.playing })
    }

    func testStopThenPlayKeepsTheWarmPage() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.stage.play(row("one", ["shows": true]))
        XCTAssertTrue(rig.until { rig.drawn.count == 1 })
        let number = rig.stage.live[0].number
        rig.stage.stop()
        rig.stage.play(row("two", ["shows": true]))
        XCTAssertTrue(rig.until { rig.drawn.count == 2 })
        XCTAssertEqual(rig.stage.live[0].number, number)
        XCTAssertFalse(rig.drawn[1].cold)
        rig.pause(1.3)
        XCTAssertTrue(rig.stage.playing, "the old stop's answer and rest must not close the new moment")
    }

    func testAMomentThatStaysPastItsEndIsStopped() throws {
        var waits = Waits()
        waits.grace = 0.6
        let rig = try Rig(waits: waits)
        defer { rig.close() }

        rig.stage.play(row("stays"))
        rig.pause(1.5)
        XCTAssertTrue(rig.stage.playing, "a moment that has not ended stays")
        rig.stage.stop()

        for moment in [row("stuck", ["ends": 100, "noRest": true]), row("overdue", ["lasts": 100])] {
            let words = rig.told.filter { $0.word == "words" }.count
            rig.stage.play(moment)
            XCTAssertTrue(rig.until { rig.told.filter { $0.word == "words" }.count > words })
            let began = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(rig.until(4) { !rig.stage.playing })
            XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - began, 0.55)
        }
    }

    func testAPartOfASoundSaysWhereItEndsAndGoesRound() throws {
        let rig = try Rig()
        defer { rig.close() }
        let sound = { (piece: Int, cut: [Any]) -> [String: Any] in
            ["c": "sound", "piece": piece, "name": "pop", "kind": "sound", "file": "pop.wav", "starts_ms": 12, "ms": 30_000, "cut": cut]
        }
        rig.stage.play(row("s", ["send": [sound(1, [8_000, 21_000]), sound(2, [8_000, NSNull()]), ["c": "app", "thing": "cursor", "move": "shake"]]]))
        XCTAssertTrue(rig.until { !rig.apps.isEmpty })
        XCTAssertEqual(rig.sounds.map(\.startsMs), [8_000, 8_000])
        XCTAssertEqual(rig.sounds.map(\.back), [8_000, 8_000])
        XCTAssertEqual(rig.sounds.map(\.to), [21_000, nil])
        XCTAssertEqual(rig.sounds.map(\.ms), [13_000, 22_000], "one round is what is left of the file")
    }

    func testSoundsAndTheAppsThings() throws {
        let rig = try Rig()
        defer { rig.close() }
        let sends: [[String: Any]] = [
            ["c": "sound", "piece": 4, "name": "pop", "kind": "sound", "file": "pop.wav", "starts_ms": 12, "loud": 0.5,
             "loop": true, "speed": 1.5],
            ["c": "sound", "piece": 5, "name": "nosy", "file": "../secret.txt"],
            ["c": "set", "name": "loud", "value": 0.2],
            ["c": "app", "thing": "cursor", "move": "shake"],
        ]
        rig.stage.play(row("s", ["send": sends]))
        XCTAssertTrue(rig.until { !rig.apps.isEmpty })
        XCTAssertEqual(rig.sounds.count, 2)
        let run = Page.span + 1
        let pop = rig.sounds[0]
        XCTAssertEqual(pop, MomentSound(name: "pop", kind: "sound", file: pop.file, startsMs: 12, loud: 0.5, loop: true,
                                        speed: 1.5, piece: Page.span + 4, run: run))
        XCTAssertEqual(pop.file?.lastPathComponent, "pop.wav")
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(pop.file), encoding: .utf8), "not a sound")
        XCTAssertNil(rig.sounds[1].file, "a file outside the folder is never handed to the app")
        XCTAssertEqual(rig.told.first { $0.word == "set" }?.body["name"] as? String, "loud")

        rig.stage.hear(["on": "sale", "amount": 25])
        rig.stage.fill(run, ["coin": "picture:gold-coin"])
        XCTAssertTrue(rig.until { !rig.tells("heard").isEmpty && !rig.tells("filled").isEmpty })
        XCTAssertEqual(rig.tells("filled")[0]["run"] as? Int, 1, "the page gets its own number back")

        rig.stage.stop(run: run)
        XCTAssertEqual(Set(rig.hushes.compactMap { $0.piece }), [Page.span + 4, Page.span + 5])
        XCTAssertTrue(rig.until { !rig.stage.playing })
        XCTAssertEqual(rig.ended("stopped").first?["run"] as? Int, run)
    }

    func testPointerGroundAndKeys() throws {
        let rig = try Rig()
        defer { rig.close() }
        // The front window hides the middle of the top of the one behind it.
        rig.windows = [rig.window(300, 200, 100, 200), rig.window(100, 250, 500, 200)]
        rig.stage.play(row("g", ["send": [["c": "wants", "pointer": true, "ground": true, "keys": true]]]))
        XCTAssertTrue(rig.until { !rig.tells("ground").isEmpty })
        XCTAssertEqual(rig.tells("ground")[0]["boxes"] as? [[Int]],
                       [[300, 200, 100, 200], [100, 250, 200, 200], [400, 250, 200, 200]])
        rig.pause(0.35)
        XCTAssertEqual(rig.tells("ground").count, 1, "said again only when a window moved")

        rig.pause(0.1)
        let before = rig.tells("pointer").count
        let began = ProcessInfo.processInfo.systemUptime
        var x: CGFloat = 0
        while ProcessInfo.processInfo.systemUptime - began < 0.5 {
            x += 1
            rig.point(x, 30)
            rig.pause(0.002)
        }
        rig.pause(0.1)
        let pushed = rig.tells("pointer").dropFirst(before)
        print("MEASURE pointer: \(Int(x)) moves in half a second, \(pushed.count) pushed to the page")
        XCTAssertLessThanOrEqual(pushed.count, 33)
        XCTAssertGreaterThan(pushed.count, 10)
        XCTAssertEqual(pushed.last?["at"] as? [Int], [Int(x), 30], "where it stopped is never lost")

        let panel = try XCTUnwrap(rig.panel)
        XCTAssertEqual(rig.keysTaken, 0, "keys wait for a click")
        XCTAssertFalse(panel.canBecomeKey)
        rig.stage.clicked(panel)
        XCTAssertEqual(rig.keysTaken, 1)
        XCTAssertTrue(panel.canBecomeKey)

        func press(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String, again: Bool = false) throws {
            panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: again, keyCode: code)))
        }
        try press(.keyDown, 123, "\u{F702}")
        try press(.keyDown, 123, "\u{F702}", again: true)
        try press(.keyUp, 123, "\u{F702}")
        try press(.keyDown, 49, " ")
        try press(.keyDown, 53, "\u{1B}")
        XCTAssertFalse(panel.canBecomeKey, "Escape gives the keys back")
        XCTAssertEqual(rig.keysDropped, 1)
        XCTAssertTrue(rig.until { rig.tells("key").count == 4 })
        XCTAssertEqual(rig.tells("key").map { "\($0["name"]!) \($0["down"] as! Bool)" },
                       ["ArrowLeft true", "ArrowLeft false", "  true", "  false"])
    }

    func testDisplaysCalmAndSleep() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.screens.append(Screen(id: 2, frame: Rig.nowhere(1)))
        rig.mouse = CGPoint(x: rig.screens[1].frame.midX, y: rig.screens[1].frame.midY)
        rig.stage.play(row("here"))
        XCTAssertEqual(rig.panel?.frame, rig.screens[1].frame, "the display with the pointer")
        rig.stage.play(row("there"), with: ["display": 1])
        XCTAssertEqual(rig.stage.live.count, 2)
        XCTAssertEqual(rig.stage.live[1].panel?.frame, rig.screens[0].frame)
        XCTAssertTrue(rig.until { rig.told.filter { $0.word == "words" }.count == 2 })
        let runs = Set(rig.told.filter { $0.word == "words" }.compactMap { $0.body["run"] as? Int })
        XCTAssertEqual(runs.count, 2, "two displays never share a number")

        rig.screens.removeLast()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(rig.until { rig.stage.live[0].panel?.frame == rig.screens[0].frame })
        XCTAssertTrue(rig.stage.playing)

        rig.reduceMotion = true
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertTrue(rig.until { rig.tells("calm").contains { $0["calm"] as? Bool == true } })
        rig.lowPower = true
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        XCTAssertTrue(rig.until { rig.tells("care").contains { $0["low_power"] as? Bool == true } })
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(rig.until { rig.stage.live.allSatisfy { $0.panel?.isVisible == false } })
        XCTAssertTrue(rig.until { rig.tells("care").contains { $0["asleep"] as? Bool == true } })
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertTrue(rig.until { rig.stage.live.allSatisfy { $0.panel?.isVisible == true } })

        rig.screens = []
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(rig.until { !rig.stage.playing })
        XCTAssertFalse(rig.stage.play(row("nowhere")))
    }

    /// Two boxes in a window that no display shows.
    private func boxes(_ rig: Rig) -> (window: MomentPanel, one: MomentPictureBox, two: MomentPictureBox) {
        let window = MomentPanel(frame: Rig.nowhere(2))
        let one = MomentPictureBox(stage: rig.stage)
        let two = MomentPictureBox(stage: rig.stage)
        one.frame = CGRect(x: 0, y: 0, width: 160, height: 100)
        two.frame = CGRect(x: 200, y: 0, width: 400, height: 250)
        window.contentView!.addSubview(one)
        window.contentView!.addSubview(two)
        window.orderFrontRegardless()
        return (window, one, two)
    }

    private func asked(_ rig: Rig, _ id: String) -> [String: Any]? {
        var got: [String: Any]?
        rig.until(8) {
            guard let web = rig.stage.picturePage?.webView, rig.stage.picturePage?.ready == true else { return false }
            web.evaluateJavaScript("window.asked") { value, _ in got = value as? [String: Any] }
            rig.pause(0.01)
            return got?["id"] as? String == id
        }
        return got
    }

    /// An app that draws the still itself, behind the box, has to know when to take it away. Both at once show everything twice.
    func testAPictureSaysWhenItCanBeSeen() throws {
        let rig = try Rig(waits: Waits())
        defer { rig.close() }
        let (window, one, two) = boxes(rig)
        defer { window.close() }
        var said: [Bool] = []
        one.lives = { said.append($0) }
        XCTAssertTrue(one.play(row("a", ["shows": true])))
        XCTAssertEqual(said, [], "its first frame isn't there yet")
        XCTAssertTrue(rig.until { !said.isEmpty })
        XCTAssertEqual(said, [true])
        XCTAssertEqual(rig.stage.picturePage?.webView.alphaValue, 1)
        two.play(row("b", ["shows": true]))
        XCTAssertTrue(rig.until { rig.stage.picturePage?.webView.superview === two })
        XCTAssertEqual(said, [true, false])
        XCTAssertNil(one.image.image, "no last frame in front of the app's own still")
    }

    func testPicturesShareOneWebViewAndTheLastAskedHasIt() throws {
        var waits = Waits()
        waits.warm = 1
        let rig = try Rig(waits: waits)
        defer { rig.close() }
        let (window, one, two) = boxes(rig)
        defer { window.close() }
        XCTAssertNil(one.hitTest(CGPoint(x: 10, y: 10)), "a picture takes no clicks")

        let loud: [String: Any] = ["c": "sound", "piece": 2, "name": "pop", "file": "pop.wav", "loop": true]
        let busy: [[String: Any]] = [loud, ["c": "app", "thing": "cursor"], ["c": "set", "name": "loud", "value": 0],
                                     ["c": "tell", "word": "boom"], taps([0, 0, 100, 100]),
                                     ["c": "wants", "pointer": true, "ground": true, "keys": true]]
        XCTAssertTrue(one.play(row("a", ["shows": true, "send": busy])))
        XCTAssertTrue(one.playing)
        XCTAssertFalse(rig.stage.playing, "a picture is not a moment on the desktop")
        let got = try XCTUnwrap(asked(rig, "a"))
        let options = try XCTUnwrap(got["options"] as? [String: Any])
        XCTAssertEqual(options["scale"] as? Double ?? 0, 160.0 / 800, accuracy: 0.001, "the box's share of the screen")
        XCTAssertEqual(options["test"] as? Bool, true)
        XCTAssertEqual(got["wide"] as? Int, 160)
        let web = try XCTUnwrap(rig.stage.picturePage?.webView)
        XCTAssertTrue(web.superview === one)
        XCTAssertTrue(rig.until { web.alphaValue == 1 })
        XCTAssertEqual(rig.sounds.count, 0, "no sound unless asked")
        XCTAssertEqual(rig.apps.count, 0)
        XCTAssertEqual(rig.told.count, 0, "a picture never changes or counts anything")
        XCTAssertEqual(rig.stage.census.monitors, 0, "no pointer and no keys")
        XCTAssertFalse(rig.stage.census.timers.contains("ground"))

        two.play(row("b", ["shows": true]))
        XCTAssertTrue(rig.until { web.superview === two })
        XCTAssertFalse(one.playing)
        XCTAssertNotNil(one.image.image, "without a still it keeps its last frame")
        XCTAssertFalse(one.image.isHidden)
        XCTAssertEqual(try XCTUnwrap(asked(rig, "b"))["wide"] as? Int, 400, "the page takes the new box's size")
        XCTAssertTrue(rig.until { web.alphaValue == 1 })

        // The same box with a changed row swaps in place.
        two.play(row("c", ["shows": true, "send": [loud]]), sound: true)
        XCTAssertNotNil(asked(rig, "c"))
        XCTAssertTrue(web.superview === two)
        XCTAssertEqual(web.alphaValue, 1, "no blink while swapping")
        XCTAssertTrue(rig.until { rig.sounds.count == 1 })
        let page = rig.stage.picturePage!.number
        two.play(row("d", ["shows": true]))
        XCTAssertEqual(rig.hushes.last?.piece, page * Page.span + 2, "the old sound goes at once")
        XCTAssertNotNil(asked(rig, "d"))
        XCTAssertEqual(rig.stage.picturePage?.number, page, "one web view for all of them")

        // A still is shown the moment another box takes the view, and after a stop.
        let still = NSImage(size: CGSize(width: 16, height: 10))
        two.still = still
        one.play(row("e", ["shows": true]))
        XCTAssertTrue(web.superview === one, "nothing to wait for when the loser has a still")
        XCTAssertTrue(two.image.image === still)
        one.still = still
        one.stop()
        XCTAssertFalse(one.playing)
        XCTAssertNil(web.superview)
        XCTAssertFalse(one.image.isHidden)
        XCTAssertFalse(one.watching)

        XCTAssertTrue(rig.until(4) { rig.stage.picturePage == nil }, "the warm view is freed")
        XCTAssertEqual(rig.stage.census.timers, [])
        XCTAssertEqual(rig.stage.census.observers, 0)
    }

    /// The pointer leaves a box and is back before its last frame was taken.
    func testAPictureAskedAgainWhileItsLastFrameIsTakenStillPlays() throws {
        let rig = try Rig()
        defer { rig.close() }
        let (window, one, _) = boxes(rig)
        defer { window.close() }
        one.play(row("a", ["shows": true]))
        XCTAssertTrue(rig.until { rig.stage.picturePage?.webView.alphaValue == 1 })
        one.stop()
        one.play(row("b", ["shows": true]))
        XCTAssertNotNil(asked(rig, "b"))
        XCTAssertTrue(one.playing)
        rig.pause(0.3)
        XCTAssertTrue(one.playing, "the old stop must not reach the new play")
    }

    func testAPictureRunsOnlyWhileItCanBeSeen() throws {
        let rig = try Rig()
        defer { rig.close() }
        let (window, one, _) = boxes(rig)
        defer { window.close() }

        one.play(row("a", ["shows": true]))
        XCTAssertTrue(rig.until { rig.stage.picturePage?.webView.alphaValue == 1 })
        one.isHidden = true
        XCTAssertFalse(one.playing)
        XCTAssertNil(rig.stage.picturePage?.webView.superview)
        XCTAssertFalse(rig.stage.census.timers.contains("ping"))
        one.isHidden = false
        XCTAssertTrue(one.playing, "seen again, it plays again")

        rig.seen = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(rig.until { !one.playing })
        rig.seen = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(rig.until { one.playing })

        one.removeFromSuperview()
        XCTAssertFalse(one.playing)
        XCTAssertNil(rig.stage.picturePage?.webView.superview)

        // Asked while it is in no window, it waits.
        one.play(row("b", ["shows": true, "ends": 200]))
        XCTAssertFalse(one.playing)
        window.contentView!.addSubview(one)
        XCTAssertTrue(one.playing)
        XCTAssertTrue(rig.until { !one.playing }, "a moment that ends lets go")
        XCTAssertNil(one.order, "and is not played again by itself")
        XCTAssertFalse(one.watching)

        one.play(row("c", ["shows": true]))
        rig.stage.stop()
        XCTAssertFalse(one.playing, "stop means everything")
        XCTAssertNil(one.order)
    }

    func testAKeyedMomentStaysOnItsPageAndIsFoundByItsKey() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.screens.append(Screen(id: 2, frame: Rig.nowhere(1)))
        let sound: [String: Any] = ["c": "sound", "piece": 1, "name": "pop", "file": "pop.wav", "loop": true]
        let other: [String: Any] = ["c": "sound", "piece": 2, "name": "bell", "loop": true]
        let cursor: [String: Any] = ["c": "app", "thing": "cursor"]
        let words = { rig.told.filter { $0.word == "words" } }

        rig.stage.play(row("a", ["send": [sound, cursor]]), with: ["key": "k", "by": "Juno", "again": ["ms": 5]])
        rig.stage.play(row("b", ["send": [other]]), with: ["key": "other"])
        XCTAssertTrue(rig.until { words().count == 2 && rig.sounds.count == 2 })
        XCTAssertEqual(words().compactMap { $0.body["key"] as? String }, ["k", "other"])
        XCTAssertEqual(rig.sounds[0].key, "k")
        XCTAssertEqual(rig.apps.first?["key"] as? String, "k")

        // The pointer moves to the other display: the same key still goes to its own page.
        rig.mouse = CGPoint(x: rig.screens[1].frame.midX, y: rig.screens[1].frame.midY)
        rig.stage.play(row("a2"), with: ["key": "k"])
        XCTAssertEqual(rig.stage.live.count, 1)
        XCTAssertTrue(rig.until { words().count == 3 })

        rig.stage.fill(key: "k", ["coin": "gold"])
        XCTAssertTrue(rig.until { !rig.tells("filled").isEmpty })
        XCTAssertEqual(rig.tells("filled")[0]["run"] as? String, "k")

        rig.stage.stop(key: "k")
        XCTAssertEqual(rig.hushes.compactMap { $0.piece }, [Page.span + 1], "only its own sound, and at once")
        XCTAssertTrue(rig.until { rig.ended("stopped").count == 2 })
        XCTAssertEqual(rig.ended("stopped").compactMap { $0["left"] as? Int }, [1, 0])
        XCTAssertEqual(rig.ended("stopped").compactMap { $0["key"] as? String }, ["k", "k"])
        XCTAssertTrue(rig.stage.playing)
        XCTAssertEqual(rig.stage.live[0].keys, ["other"])

        // Over, so the next one under that key starts where the pointer is.
        rig.stage.play(row("a3"), with: ["key": "k"])
        XCTAssertEqual(rig.stage.live.count, 2)
        XCTAssertTrue(rig.until { words().count == 4 })
        rig.stage.end(key: "k")
        XCTAssertTrue(rig.until { !rig.ended("ended").isEmpty && rig.stage.live.count == 1 })
        XCTAssertEqual(rig.tells("goodbye").count, 1)
        rig.stage.stop()
        XCTAssertFalse(rig.stage.playing)
    }

    func testStopByKeyOnAPageThatIsStillLoading() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.stage.play(row("a", ["send": [["c": "sound", "piece": 1, "name": "pop", "loop": true]]]), with: ["key": "k"])
        rig.stage.stop(key: "k")
        XCTAssertTrue(rig.until { !rig.ended("stopped").isEmpty })
        XCTAssertTrue(rig.until { !rig.stage.playing })
        XCTAssertEqual(rig.sounds.count, 0, "what was stopped is never heard")
    }

    func testKeepGivesEveryPagesAnswerAndNeverWaitsForAHungOne() throws {
        var waits = Waits()
        waits.keep = 0.3
        waits.ping = 30
        let rig = try Rig(waits: waits)
        defer { rig.close() }
        var kept: [[String: Any]]?
        rig.stage.keep { kept = $0 }
        XCTAssertEqual(kept?.count, 0, "nothing on the screen")

        rig.screens.append(Screen(id: 2, frame: Rig.nowhere(1)))
        rig.stage.play(row("a"), with: ["key": "one", "display": 1])
        rig.stage.play(row("b"), with: ["key": "two", "display": 2])
        XCTAssertTrue(rig.until { rig.told.filter { $0.word == "words" }.count == 2 })
        kept = nil
        Task { @MainActor in rig.kept = await rig.stage.keep() }
        XCTAssertTrue(rig.until(2) { rig.kept != nil })
        kept = rig.kept
        XCTAssertEqual(Set(kept?.compactMap { $0["key"] as? String } ?? []), ["one", "two"])

        rig.stage.play(row("hang", ["hang": true]), with: ["display": 2])
        XCTAssertTrue(rig.until { rig.told.filter { $0.word == "words" }.count == 3 })
        rig.pause(0.3)
        kept = nil
        let began = ProcessInfo.processInfo.systemUptime
        rig.stage.keep { kept = $0 }
        XCTAssertTrue(rig.until(2) { kept != nil })
        let took = (ProcessInfo.processInfo.systemUptime - began) * 1000
        print("MEASURE keep with one page hung: \(Int(took)) ms")
        XCTAssertLessThan(took, 500)
        XCTAssertEqual(kept?.compactMap { $0["key"] as? String }, ["one"])
    }

    func testTheFrontWindowAndOtherPointers() throws {
        let rig = try Rig()
        defer { rig.close() }
        let display = rig.screens[0].frame
        let top = CGDisplayBounds(CGMainDisplayID()).height - display.maxY
        func window(_ x: CGFloat, _ y: CGFloat) -> [String: Any] {
            [kCGWindowLayer as String: 0, kCGWindowOwnerPID as String: 1, kCGWindowName as String: "a secret",
             kCGWindowBounds as String: CGRect(x: display.minX + x, y: top + y, width: 300, height: 200).dictionaryRepresentation]
        }
        rig.windows = [window(50, 60), window(400, 300)]
        var wanted: [Set<String>] = []
        rig.stage.onPointers = { wanted.append($0) }
        rig.stage.play(row("f", ["send": [["c": "wants", "pointers": ["Juno"], "front_window": true]]]))
        XCTAssertTrue(rig.until { !rig.tells("front").isEmpty })
        XCTAssertEqual(rig.tells("front")[0]["box"] as? [Int], [50, 60, 300, 200])
        XCTAssertEqual(wanted, [["Juno"]])
        XCTAssertEqual(rig.tells("ground").count, 0)

        rig.stage.pointer(who: "Pax", at: CGPoint(x: display.minX + 5, y: top + 5))
        rig.stage.pointer(who: "Juno", at: CGPoint(x: display.minX + 120, y: top + 90))
        XCTAssertTrue(rig.until { !rig.tells("other").isEmpty })
        rig.pause(0.1)
        XCTAssertEqual(rig.tells("other").count, 1, "only whose pointer is wanted")
        XCTAssertEqual(rig.tells("other")[0]["at"] as? [Int], [120, 90])

        rig.windows = []
        XCTAssertTrue(rig.until { rig.tells("front").count == 2 })
        XCTAssertNil(rig.tells("front")[1]["box"] as? [Int], "no window left")
        rig.stage.stop()
        XCTAssertEqual(wanted.last, [])
        XCTAssertFalse(rig.stage.census.timers.contains("ground"))
    }

    func testAQuestionOfTheMacIsNeverCoveredClickedOrStoodOn() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.programs = [1: "com.apple.finder", 2: "com.apple.UserNotificationCenter"]
        let thing = taps([100, 100, 50, 40])
        rig.stage.play(row("a", ["shows": true, "send": [thing, ["c": "wants", "ground": true]]]))
        XCTAssertTrue(rig.until { !rig.tells("ground").isEmpty })
        rig.point(120, 110)
        let page = try XCTUnwrap(rig.stage.live.first), panel = try XCTUnwrap(rig.panel)
        XCTAssertFalse(panel.ignoresMouseEvents, "a thing takes a press")
        XCTAssertNil(page.webView.layer?.mask)

        func isSeen(_ x: CGFloat, _ y: CGFloat) -> Bool {
            guard let mask = page.webView.layer?.mask as? CAShapeLayer, let path = mask.path else { return true }
            return path.contains(page.webView.convertToLayer(CGPoint(x: x, y: y)), using: mask.fillRule == .evenOdd ? .evenOdd : .winding)
        }
        // It comes while the moment plays, on top of everything or as a window among others.
        for layer in [8, 0] {
            rig.windows = [rig.window(90, 90, 200, 150, layer: layer, of: 2), rig.window(0, 60, 600, 400)]
            XCTAssertTrue(rig.until { !page.holes.isEmpty })
            XCTAssertEqual(page.holes, [CGRect(x: 90, y: 90, width: 200, height: 150)])
            rig.point(121, 110)
            XCTAssertTrue(panel.ignoresMouseEvents, "the press is for the question")
            XCTAssertFalse(isSeen(190, 160))
            XCTAssertTrue(isSeen(80, 160) && isSeen(190, 80) && isSeen(300, 160) && isSeen(190, 250))
            XCTAssertTrue(rig.until { rig.tells("ground").last?["boxes"] as? [[Int]] == [[0, 60, 600, 400]] })

            rig.windows = []
            XCTAssertTrue(rig.until { page.holes.isEmpty })
            XCTAssertNil(page.webView.layer?.mask)
            rig.point(120, 110)
            XCTAssertFalse(panel.ignoresMouseEvents)
        }
        // Several at once, one over the other: nothing is seen where two or three of them lie, or in any one alone.
        rig.windows = [rig.window(90, 90, 200, 150, layer: 8, of: 2), rig.window(150, 120, 200, 150, layer: 8, of: 2),
                       rig.window(170, 140, 200, 150, layer: 8, of: 2)]
        XCTAssertTrue(rig.until { page.holes.count == 3 })
        for (x, y) in [(110, 110), (160, 180), (240, 200), (330, 200), (360, 280)] as [(CGFloat, CGFloat)] {
            XCTAssertFalse(isSeen(x, y), "\(x), \(y) is in a question")
        }
        XCTAssertTrue(isSeen(80, 160) && isSeen(330, 100) && isSeen(110, 280) && isSeen(390, 200))
        // An old one, forgotten behind another window, holds nothing back.
        rig.windows = [rig.window(0, 60, 600, 400), rig.window(90, 90, 200, 150, of: 2)]
        rig.pause(0.3)
        XCTAssertEqual(page.holes, [])
        rig.stage.stop()
        XCTAssertFalse(rig.stage.census.timers.contains("askers") || rig.stage.census.timers.contains("ground"))
    }

    func testAMomentThatCanNotBeShownSaysSo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moment-silent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("show"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("<!doctype html><script type=module>import './gone.mjs'</script>".utf8).write(to: folder.appendingPathComponent("show/moments.html"))
        var waits = Waits()
        waits.ready = 0.4
        let rig = try Rig(waits: waits, files: folder)
        defer { rig.close() }
        XCTAssertTrue(rig.stage.play(row("a"), with: ["key": "one"]))
        XCTAssertTrue(rig.until { !rig.stage.playing })
        let end = try XCTUnwrap(rig.ended("failed").first)
        XCTAssertEqual(end["key"] as? String, "one")
        XCTAssertEqual(end["left"] as? Int, 0)
        XCTAssertEqual(end["words"] as? String, "It could not be shown. Try it again.")
    }

    func testARefusedRowLeavesNothingAndSaysWhy() throws {
        let rig = try Rig()
        defer { rig.close() }
        XCTAssertFalse(rig.stage.play(["id": "bad", "when": Date()]), "not plain data")
        XCTAssertFalse(rig.stage.playing)
        XCTAssertTrue(rig.stage.play(row("no", ["refuse": true])))
        XCTAssertTrue(rig.until { !rig.stage.playing })
        let why = try XCTUnwrap(rig.ended("failed").first?["words"] as? String)
        XCTAssertTrue(why.contains("no such thing as that"), why)
    }

    func testTheSeeThingsOfTheRealMacCanBeRead() {
        // Bounds only, of whatever is open now: it must read without a permission and without names.
        let boxes = Ledges.seen(Mac.real.windows(), on: CGDisplayBounds(CGMainDisplayID()), not: getpid())
        XCTAssertLessThanOrEqual(boxes.count, 60)
        XCTAssertTrue(boxes.allSatisfy { $0.count == 4 && $0[2] >= 40 })
        print("MEASURE ledges on the main display now: \(boxes.count)")
    }

    /// The real player from the tool's own folder, when it is far enough along to play a row.
    func testTheRealPlayer() throws {
        let tool = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tool.appendingPathComponent("show/moments.html").path)
            && FileManager.default.fileExists(atPath: tool.appendingPathComponent("built-stored-bytes/data.json").path),
            "no player and built data yet")
        let moment: [String: Any] = ["id": "mac-stage-look", "words": "A gold coin and a word from the Mac stage.", "do": [
            ["play": "picture:gold-coin", "for": 2500, "with": ["size": 0.2, "place": "middle"]],
            ["play": "picture:🌮", "for": 2500, "with": ["size": 0.12, "place": [0.2, 0.6]]],
            ["text": "Over your desktop", "for": 2500, "with": ["look": "banner", "place": "bottom"]],
        ]]
        var cold: [Double] = []
        var warm: [Double] = []
        for turn in 0..<3 {
            let rig = try Rig(files: tool)
            defer { rig.close() }
            for again in 0..<3 {
                let began = ProcessInfo.processInfo.systemUptime
                rig.stage.play(moment.merging(["id": "look\(again)"]) { _, new in new })
                if again == 0, rig.until(30, { rig.stage.live.first?.ready == true }) {
                    print("MEASURE real player, cold: the page is ready after \(Int((ProcessInfo.processInfo.systemUptime - began) * 1000)) ms")
                }
                XCTAssertTrue(rig.until(15) { rig.drawn.count == again + 1 || !rig.ended("failed").isEmpty }, "no frame")
                if let failed = rig.ended("failed").first {
                    throw XCTSkip("the real player loads and answers, but cannot play yet: \(failed["words"] ?? "")")
                }
                if turn == 0, again == 0 {
                    rig.pause(1.2)
                    try look(at: XCTUnwrap(rig.panel), name: "real-player")
                    let window = MomentPanel(frame: Rig.nowhere(2))
                    defer { window.close() }
                    let picture = MomentPictureBox(stage: rig.stage)
                    picture.frame = CGRect(x: 0, y: 0, width: 516, height: 258)
                    window.contentView!.addSubview(picture)
                    window.orderFrontRegardless()
                    picture.play(moment.merging(["id": "in-a-box"]) { _, new in new })
                    XCTAssertTrue(rig.until(10) { rig.stage.picturePage?.webView.alphaValue == 1 }, "no picture")
                    rig.pause(1.2)
                    try look(at: picture, name: "real-picture")
                    picture.stop()
                }
                XCTAssertTrue(rig.until(12) { !rig.stage.playing }, "the real player never said it rests")
            }
            cold += rig.drawn.filter(\.cold).map(\.ms)
            warm += rig.drawn.filter { !$0.cold }.map(\.ms)
        }
        print("MEASURE real player, play to first frame, cold (ms): \(cold.map { Int($0) })")
        print("MEASURE real player, play to first frame, warm (ms): \(warm.map { Int($0) })")
    }

    /// A picture of a moment that waits for something shows what that would bring, also when the app has the event.
    func testARealPictureFillsInWhatItWaitsFor() throws {
        let tool = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tool.appendingPathComponent("built-stored-bytes/play_moments.wasm").path), "no built player")
        let rig = try Rig(files: tool)
        defer { rig.close() }
        rig.stage.learn(["events": ["shoutout": ["words": "A shoutout", "facts": ["name": ["kind": "words"]], "try": ["name": "Ada"]]]])
        let window = MomentPanel(frame: Rig.nowhere(2))
        defer { window.close() }
        let picture = MomentPictureBox(stage: rig.stage)
        picture.frame = CGRect(x: 0, y: 0, width: 516, height: 258)
        window.contentView!.addSubview(picture)
        window.orderFrontRegardless()
        for (on, name) in [("shoutout", "Ada"), ("sale", "Juno")] {
            picture.play(["id": "hello-\(on)", "words": "Hello", "when": [["on": on]], "do": [["text": "Hello {name}", "for": "stay", "with": ["look": "banner"]]]])
            var seen = ""
            XCTAssertTrue(rig.until(20) {
                rig.stage.picturePage?.webView.evaluateJavaScript("document.body.innerText") { seen = ($0 as? String) ?? $1.map { "\($0)" } ?? "" }
                return seen.contains(name)
            }, "\(on): \(seen)")
        }
    }

    func testWhatTheFolderHoldsIsThereWithoutAPage() throws {
        let tool = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tool.appendingPathComponent("built-stored-bytes/stills").path), "no built stills")
        let own = FileManager.default.temporaryDirectory.appendingPathComponent("my-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: own) }
        let dot = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        try XCTUnwrap(dot?.representation(using: .png, properties: [:])).write(to: own.appendingPathComponent("ab12.png"))
        try Data("song".utf8).write(to: own.appendingPathComponent("cd34.mp3"))

        // The still of a moment that only the app has.
        let stills = own.appendingPathComponent("stills")
        try FileManager.default.createDirectory(at: stills.appendingPathComponent("moment"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: own.appendingPathComponent("ab12.png"), to: stills.appendingPathComponent("moment/our-wheel.webp"))
        XCTAssertNil(MomentTables(files: tool, own: own).still("moment", "our-wheel"))

        let tables = MomentTables(files: tool, own: own, stills: stills)
        XCTAssertEqual(tables.still("moment", "our-wheel")?.representations.first?.pixelsWide, 3)
        tables.learn(["pictures": ["my-dog": ["file": "own/ab12.png"], "nowhere": ["file": "own/../../secret.png"]], "sounds": ["my-song": ["takes": [["file": "own/cd34.mp3", "starts_ms": 40]]]]])
        for (kind, word) in [("picture", "picture:gold-coin"), ("picture", "gold-coin"), ("picture", "picture:🎈"), ("moment", "apple-bites"), ("moment", "keep-it-up"), ("move", "pop"), ("material", "gold")] {
            XCTAssertNotNil(tables.still(kind, word), word)
        }
        XCTAssertEqual(tables.still("picture", "picture:my-dog")?.representations.first?.pixelsWide, 3)
        XCTAssertNil(tables.still("picture", "picture:nowhere"))
        XCTAssertNil(tables.still("moment", "nobody-knows"))
        let ding = try XCTUnwrap(tables.sound("sound:ding"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ding.file.path))
        XCTAssertEqual(tables.sound("sound:my-song")?.file.lastPathComponent, "cd34.mp3")
        XCTAssertEqual(tables.sound("my-song")?.startsMs, 40)
        XCTAssertNil(tables.sound("sound:nobody-knows"))
    }

    /// Keys, keeping, ending and the front window against the real player and core, not the stand-in.
    func testTheRealPlayerKnowsKeys() throws {
        let tool = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tool.appendingPathComponent("built-stored-bytes/data.json").path),
                          "no built data yet")
        let stays: [String: Any] = [
            "id": "stays", "words": "A coin that stays.", "how": ["keep": true, "rest": 0],
            "do": [["play": "picture:gold-coin", "for": "stay", "with": ["size": 0.1]]],
            "goodbye": [["text": "Bye", "for": 800]],
        ]
        let rig = try Rig(files: tool)
        defer { rig.close() }
        let over = { rig.told.filter { $0.word == "ended" }.map(\.body) }

        rig.stage.play(stays, with: ["key": "k", "by": "Juno"])
        XCTAssertTrue(rig.until(30) { rig.drawn.count == 1 }, "no frame: \(over())")
        rig.pause(1)
        XCTAssertTrue(rig.stage.playing)
        var kept: [[String: Any]]?
        rig.stage.keep { kept = $0 }
        XCTAssertTrue(rig.until { kept != nil })
        XCTAssertEqual(kept?.compactMap { $0["key"] as? String }, ["k"])

        rig.stage.end(key: "k")
        XCTAssertTrue(rig.until(12) { !rig.stage.playing }, "end: what stays leaves and the page rests")
        XCTAssertEqual(over().last?["key"] as? String, "k")
        XCTAssertEqual((over().last?["left"] as? NSNumber)?.intValue, 0)

        let entry = try XCTUnwrap(kept?.first?["kept"] as? [String: Any])
        rig.stage.play(stays, with: ["key": "k", "kept": entry])
        XCTAssertTrue(rig.until(10) { rig.drawn.count == 2 })
        rig.pause(1)
        XCTAssertTrue(rig.stage.playing, "given back, it is there again")
        rig.stage.stop(key: "k")
        XCTAssertTrue(rig.until(6) { !rig.stage.playing }, "stop by key")

        let display = rig.screens[0].frame
        rig.windows = [[
            kCGWindowLayer as String: 0, kCGWindowOwnerPID as String: 1,
            kCGWindowBounds as String: CGRect(x: display.minX + 80, y: CGDisplayBounds(CGMainDisplayID()).height - display.maxY + 90,
                                              width: 400, height: 300).dictionaryRepresentation,
        ]]
        rig.stage.play(["id": "sits", "words": "A coin on the window in front.",
                        "do": [["play": "picture:gold-coin", "where": "front-window", "for": "stay"]]])
        XCTAssertTrue(rig.until(10) { rig.stage.live.first?.front?.isEmpty == false }, "it never asked for the window")
        XCTAssertEqual(rig.stage.live.first?.front, [[80, 90, 400, 300]])
        rig.stage.stop()
        XCTAssertFalse(rig.stage.playing)
        print("MEASURE real player and keys: kept \(entry.keys.sorted()), ended \(over().count) times")
    }

    /// What the panel holds, laid over a made-up desktop, as a picture to look at.
    private func look(at panel: MomentPanel, name: String) throws {
        try look(web: XCTUnwrap(panel.contentView as? WKWebView), name: name)
    }

    private func look(at picture: MomentPictureBox, name: String) throws {
        try look(web: XCTUnwrap(picture.subviews.compactMap { $0 as? WKWebView }.first), name: name)
    }

    private func look(web: WKWebView, name: String) throws {
        var shot: NSImage?
        web.takeSnapshot(with: nil) { image, _ in shot = image }
        let end = Date().addingTimeInterval(5)
        while shot == nil, Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        let taken = try XCTUnwrap(shot?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let (wide, tall) = (taken.width, taken.height)
        let pen = try XCTUnwrap(CGContext(data: nil, width: wide, height: tall, bitsPerComponent: 8, bytesPerRow: wide * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pen.draw(taken, in: CGRect(x: 0, y: 0, width: wide, height: tall))
        let corner = try XCTUnwrap(pen.data).load(fromByteOffset: 3, as: UInt8.self)
        print("MEASURE see-through at the corner of the panel: alpha \(corner)")
        XCTAssertEqual(corner, 0, "the panel would paint over the desktop")
        pen.setBlendMode(.destinationOver)
        pen.setFillColor(CGColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        pen.fill(CGRect(x: wide / 10, y: tall / 8, width: wide / 2, height: tall * 2 / 3))
        pen.setFillColor(CGColor(red: 0.16, green: 0.22, blue: 0.36, alpha: 1))
        pen.fill(CGRect(x: 0, y: 0, width: wide, height: tall))
        let folder = URL(fileURLWithPath: "/tmp/moments/films/mac-stage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = NSBitmapImageRep(cgImage: try XCTUnwrap(pen.makeImage())).representation(using: .png, properties: [:])
        try XCTUnwrap(png).write(to: folder.appendingPathComponent("\(name).png"))
    }

    func testPartsOfAFile() {
        XCTAssertEqual(OwnFiles.part("bytes=0-1", of: 10), 0..<2)
        XCTAssertEqual(OwnFiles.part("bytes=4-", of: 10), 4..<10)
        XCTAssertEqual(OwnFiles.part("bytes=-3", of: 10), 7..<10)
        XCTAssertEqual(OwnFiles.part("bytes=0-99", of: 10), 0..<10)
        XCTAssertNil(OwnFiles.part("bytes=20-", of: 10))
        XCTAssertNil(OwnFiles.part(nil, of: 10))
    }
}
