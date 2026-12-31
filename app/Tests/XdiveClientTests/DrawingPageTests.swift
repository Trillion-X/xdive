import AppKit
import Testing
import WebKit
@testable import XdiveClient
@testable import XdiveCore

/// The drawing page that ships with the app, in a web view without a window. It has no service, so nothing leaves it.
@MainActor final class DrawingPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let left = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1200, heightPt: 800, scale: 2)
    static let right = DisplayGeometry(id: 2, x: 1200, y: 0, widthPt: 1200, heightPt: 800, scale: 2)

    let web: WKWebView
    /// What it told the app, oldest first.
    private(set) var told: [(type: String, payload: [String: Any])] = []
    private var loaded: CheckedContinuation<Void, Never>?

    /// On the screen `here`, one of `all`. The left one is the main screen.
    init(on here: DisplayGeometry = left, of all: [DisplayGeometry] = [left]) async throws {
        let setup = WKWebViewConfiguration()
        setup.userContentController.addUserScript(WKUserScript(
            source: ScreenLayerHostController.scriptForScreen(here, of: all, main: Self.left.id), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: here.widthPt, height: here.heightPt), configuration: setup)
        super.init()
        setup.userContentController.add(self, name: ScreenLayerHostController.messageHandlerName)
        web.navigationDelegate = self
        let page = try #require(ScreenLayerHostController.bundledFallbackURL())
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        await withCheckedContinuation { loaded = $0 }
        try await run(ScreenLayerHostController.scriptForSetInteractive(false))  // as the app does
    }

    func run(_ script: String?) async throws { _ = try await web.evaluateJavaScript("\(try #require(script));0") }
    func ask<Answer>(_ script: String) async throws -> Answer { try #require(try await web.evaluateJavaScript(script) as? Answer) }
    func click(_ testID: String) async throws { try await run("document.querySelector('[data-testid=\"\(testID)\"]').click()") }

    func draw(_ op: ScreenLayerOp, by: String = "agent:xdive") async throws {
        var op = op
        op.params["by"] = .string(by)
        try await run(ScreenLayerHostController.scriptForPushOperation(op.bridgeOperationPayload()))
    }

    /// Where each line is on this page, from its left to its right end.
    func lines() async throws -> [ClosedRange<Double>] {
        let ends: [[Double]] = try await ask("[...document.querySelectorAll('g[data-mark-ref]')].map((line) => line.getBoundingClientRect()).map((at) => [at.left, at.right])")
        return ends.map { $0[0]...$0[1] }
    }

    struct Seen: Equatable { var lines = 0, words: [String] = [], cards = 0, bar = false, takesClicks = false }
    func seen() async throws -> Seen {
        Seen(lines: try await lines().count,
             words: try await ask("[...document.querySelectorAll('g[data-mark-ref] text')].map((words) => words.textContent)"),
             cards: try await ask("document.querySelectorAll('.sl-item-card').length"),
             bar: try await ask("getComputedStyle(document.querySelector('[data-testid=\"mark-toolbar\"]')).display !== 'none'"),
             takesClicks: try await ask("window.xdiveLayerBridge.getInteractive()"))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let said = message.body as? [String: Any], let type = said["type"] as? String else { return }
        told.append((type, said["payload"] as? [String: Any] ?? [:]))
    }
}

/// The page and the app understand each other: what the app says is on the page, and what you press there reaches the app.
@MainActor
@Suite struct DrawingPageTests {
    private typealias App = ScreenLayerHostController

    @Test func aPenOnTheSecondDisplayIsSavedOnceAndReadThere() async throws {
        let both = [DrawingPage.left, DrawingPage.right]
        let pages = [try await DrawingPage(on: both[0], of: both), try await DrawingPage(on: both[1], of: both)]
        let day = MarkDay()
        day.marks.lead = nil
        var rows = [[String: Any]]()
        day.marks.layer = { rows += $0 }
        day.marks.show([MarkDay.circle("ring", by: "pen", at: MarkDay.spot(1300, 100))], now: day.now)
        day.pass(3)
        let data = try #require(App.encodeJSON(rows))
        for (i, page) in pages.enumerated() {
            try await page.run("window.xdiveLayerBridge.inkFrame(\(data))")
            let count: Int = try await page.ask("window.xdiveLayerBridge.editInk('pen',{action:'read'}).length")
            #expect(count == i)
            #expect(page.told.filter { $0.type == "mark:operation" }.count == 1 - i)
        }
    }

    @Test func aLongLabelStaysOnTheScreen() async throws {
        let page = try await DrawingPage(), day = MarkDay()
        day.marks.lead = nil
        day.marks.screens = [CGRect(x: 0, y: 0, width: 1200, height: 800)]
        var last = [[String: Any]]()
        day.marks.layer = { last = $0 }
        let words = String(repeating: "Wide words ", count: 12)
        day.marks.show([NewMark(id: "words", by: "pen", kind: .label, at: [MarkDay.spot(1100, 300, 80, 80)], text: words, says: "Words")], now: day.now)
        day.pass(3)
        try await page.run("window.xdiveLayerBridge.inkFrame(\(try #require(App.encodeJSON(last))))")
        let bounds: [Double] = try await page.ask("(() => { const r = document.querySelector('[data-mark-ref] text').getBoundingClientRect(); return [r.left,r.top,r.right,r.bottom] })()")
        #expect(bounds[0] >= 0 && bounds[1] >= 0 && bounds[2] <= 1100 && bounds[3] <= 800)
    }

    @Test func theMovingPenAndTheEditorUseTheSameLines() async throws {
        let page = try await DrawingPage()
        let day = MarkDay()
        var frames = [[[String: Any]]]()
        day.marks.layer = { frames.append($0) }
        day.marks.lead = nil
        let kinds = MarkKind.allCases
        day.marks.show(kinds.enumerated().map { i, kind in
            let point = MarkDay.spot(Double(i % 4) * 250 + 120, Double(i / 4) * 200 + 120)
            return NewMark(id: kind.rawValue, by: "pen", kind: kind, at: [point],
                           to: MarkDay.spot(960, 660), text: kind == .label ? "Hello" : nil,
                           number: kind == .step ? 1 : nil, path: kind == .draw ? "M 0 0 L 100 100" : nil,
                           says: kind.rawValue, color: "#3467ae", width: 4)
        }, now: day.now)
        day.pass(40)
        let data = try #require(App.encodeJSON(frames))
        try await page.run("for (const rows of \(data)) window.xdiveLayerBridge.inkFrame(rows)")
        let seen = try await page.seen()
        #expect(!seen.takesClicks && seen.words.contains("Hello") && seen.words.contains("1"))
        let ids: [String] = try await page.ask("window.xdiveLayerBridge.getState().operations.map(o => o.id)")
        #expect(ids == kinds.map(\.rawValue))
        let painted: [String] = try await page.ask("[...document.querySelectorAll('g[data-mark-ref]')].map(g => g.dataset.markRef.split(':')[0])")
        #expect(Set(painted) == Set(ids))
        // A cover is never saved: the app holds it, because it also keeps that place black for friends.
        let saved = kinds.filter { $0 != .cover }.count
        #expect(page.told.filter { $0.type == "mark:operation" }.count == saved)
        try await page.run("window.xdiveLayerBridge.toggleLayer('/workspace/pen/pen')")
        #expect(try await page.lines().isEmpty)
        try await page.run("window.xdiveLayerBridge.viewAllLayers()")
        #expect(try await page.lines().count == painted.count)
        let read = try await page.web.callAsyncJavaScript("return window.xdiveLayerBridge.editInk('pen', {action:'read'})", contentWorld: .page)
        #expect((read as? [[String: Any]])?.count == painted.count)
        let after = try await DrawingPage()
        let made: [Any] = try await page.ask("window.xdiveLayerBridge.unsaved()")
        try await after.run("window.xdiveLayerBridge.save(\(try #require(App.encodeJSON(made))))")
        #expect(try await after.lines().count == painted.filter { $0 != "cover" }.count)
        let count: Int = try await page.ask("window.xdiveLayerBridge.clearInk('pen', ['circle'])")
        #expect(count == 1)
        // The page takes off what it keeps. The cover goes when the app lets go of it, never before.
        try await page.run("window.xdiveLayerBridge.clearInk('pen', [])")
        #expect(try await page.lines().count == 1)
        frames = []
        #expect(day.marks.clear(by: "pen", ids: []) == 1)
        day.pass(3)
        #expect(day.marks.shown.isEmpty)
        try await page.run("for (const rows of \(try #require(App.encodeJSON(frames)))) window.xdiveLayerBridge.inkFrame(rows)")
        #expect(try await page.lines().isEmpty)
    }

    @Test func whileYouAreNotDrawingOnlyWhatIsThereShows() async throws {
        let page = try await DrawingPage()
        try await page.draw(ScreenLayerOp(kind: "circle", nums: [300, 300, 50], id: "c"))
        try await page.draw(ScreenLayerOp(kind: "arrow", nums: [100, 100, 260, 220], id: "a"))
        try await page.draw(ScreenLayerOp(kind: "text", nums: [120, 180], text: "Look here", id: "t"), by: "Juno")
        try await page.run(App.scriptForPutItem(["id": "note", "kind": "note", "made_by": "agent:xdive", "x": 40, "y": 60, "data": ["text": "Hi"]]))
        #expect(try await page.seen() == .init(lines: 3, words: ["Look here"], cards: 1))
        #expect(try await page.ask("getComputedStyle(document.querySelector('.sl-item-card')).pointerEvents") == "none")
        // Whoever clears takes only their own things.
        try await page.run(App.scriptForTakeAway(["agent:xdive"]))
        #expect(try await page.seen() == .init(lines: 1, words: ["Look here"]))
    }

    @Test func doneAndEscapeLeaveDrawingAndTheLinesStay() async throws {
        let page = try await DrawingPage()
        try await page.draw(ScreenLayerOp(kind: "line", nums: [100, 100, 300, 100]), by: "actor:human")
        let leaves = ["document.querySelector('[data-testid=\"toolbar-done\"]').click()",
                      "window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }))"]
        for (n, leave) in leaves.enumerated() {
            try await page.run(App.scriptForSetInteractive(true))
            #expect(try await page.seen() == .init(lines: 1, bar: true, takesClicks: true))
            try await page.run(leave)
            #expect(try await page.seen() == .init(lines: 1))
            #expect(page.told.filter { $0.type == "mode:interactive" && $0.payload["interactive"] as? Bool == false }.count == n + 2, "and at the start")
        }
    }

    /// An AI writes the whole card. Whatever number it puts on it, the press says which card it was.
    @Test func aPressOnACardSaysWhichCardItWas() async throws {
        let page = try await DrawingPage()
        try await page.run(App.scriptForPutItem(["id": "card:day", "kind": "decision", "made_by": "Juno", "x": 40, "y": 60, "data": ["recipe": [
            "decision_id": "knock:1", "title": "Which day?", "choices": [["id": "accept", "label": "Friday"]]]]]))
        try await page.run(App.scriptForSetInteractive(true))
        let button = "document.querySelector('[data-decision-choice=\"accept\"]')"
        for _ in 0..<250 where try await page.ask("\(button) === null") { try await Task.sleep(for: .milliseconds(20)) }
        try await page.run("\(button).click()")
        for _ in 0..<50 where !page.told.contains(where: { $0.type == "decision:respond" }) { try await Task.sleep(for: .milliseconds(20)) }
        let said = page.told.filter { $0.type == "decision:respond" }.map { $0.payload.compactMapValues { $0 as? String } }
        #expect(said == [["item_id": "card:day", "choice_id": "accept", "modality": "click"]])
    }

    /// Without a recipe, as most AIs place it. An answer can be just its words.
    @Test func aPlainQuestionShowsItsWordsAndItsAnswers() async throws {
        let page = try await DrawingPage()
        try await page.run(App.scriptForPutItem(["id": "card:tea", "kind": "decision", "made_by": "Juno", "x": 40, "y": 60, "data": [
            "title": "Tea or coffee?", "choices": ["Tea", ["id": "c", "label": "Coffee"]]]]))
        let answers = "[...document.querySelectorAll('[data-decision-choice]')].map((one) => one.textContent)"
        for _ in 0..<250 where try await page.ask("\(answers).length === 0") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await page.ask(answers) == ["Tea", "Coffee"])
        #expect(try await page.ask("document.querySelector('.sl-item-card').innerText.includes('Tea or coffee?')"))
    }

    /// The app says the same to the page on every screen. A line shows where it was drawn, and nowhere else.
    @Test func aLineIsOnTheScreenItWasDrawnOn() async throws {
        let both = [DrawingPage.left, DrawingPage.right], line = ScreenLayerOp(kind: "line", nums: [1300, 100, 1500, 100])
        let left = try await DrawingPage(on: both[0], of: both), right = try await DrawingPage(on: both[1], of: both), alone = try await DrawingPage()
        for page in [left, right, alone] {
            for by in ["actor:human", "Juno"] { try await page.draw(line, by: by) }
        }
        #expect(try await right.lines().allSatisfy { $0.contains(200) && !$0.contains(700) })
        #expect(try await left.lines().allSatisfy { $0.lowerBound >= 1200 }, "beyond its right edge")
        // That screen is gone: what is yours comes to the edge of the main one, and an AI's stays away.
        let there = try await alone.lines()
        #expect(there.filter { $0.upperBound <= 1200 + 4 }.count == 1 && there.filter { $0.lowerBound >= 1200 }.count == 1)
    }

    @Test func aFaceAtTheBarTellsTheAppWhose() async throws {
        let page = try await DrawingPage()
        func faces(_ makers: App.Makers) async throws -> Int {
            try await page.run(App.scriptForMakers(makers))
            return try await page.ask("document.querySelectorAll('[data-testid=\"only-person\"]').length")
        }
        let you = App.Makers.Person(id: "actor:me", name: "You", isYou: true, face: "", shown: true, makers: ["actor:human"])
        let juno = App.Makers.Person(id: "present:juno", name: "Juno", isYou: false, face: "", shown: true, makers: ["Juno"])
        try await page.run(App.scriptForSetInteractive(true))
        #expect(try await faces(.init(people: [you])) == 0, "alone your face says nothing")
        #expect(try await faces(.init(people: [you, juno])) == 2)
        try await page.run("[...document.querySelectorAll('[data-testid=\"only-person\"]')].at(-1).click()")
        #expect(page.told.last?.type == "people:only" && page.told.last?.payload["id"] as? String == "present:juno")
    }

    /// A page that comes after this one gets what the service doesn't have yet.
    @Test func whatWasNotSavedYetGoesToTheNextPage() async throws {
        let before = try await DrawingPage(), after = try await DrawingPage()
        try await before.run("window.xdiveLayerBridge.putItem({ id: 'n', kind: 'note', made_by: 'actor:human', x: 50, y: 50, data: { text: 'Hi' } })")
        let made: [Any] = try await before.ask("window.xdiveLayerBridge.unsaved()")
        try await after.run("window.xdiveLayerBridge.save(\(try #require(App.encodeJSON(made))))")
        #expect(made.count == 1)
        #expect(try await after.seen().cards == 1)
    }

    /// Safari's engine paints late. Lines that came in a row were once painted where another one stood.
    @Test func linesThatComeAllAtOnceEachStandInTheirOwnPlace() async throws {
        let before = try await DrawingPage(), after = try await DrawingPage()
        try await before.run(App.scriptForSetInteractive(true))
        for y in [200, 400, 600] {
            try await before.run("""
            (() => {
              const on = document.elementFromPoint(300, \(y));
              const hand = (type, x) => on.dispatchEvent(new PointerEvent(type, { pointerId: 7, isPrimary: true, pointerType: 'mouse', button: 0,
                buttons: type === 'pointerup' ? 0 : 1, clientX: x, clientY: \(y), bubbles: true, cancelable: true }));
              hand('pointerdown', 200);
              for (let x = 220; x <= 600; x += 20) hand('pointermove', x);
              hand('pointerup', 600);
            })()
            """)
        }
        let made: [Any] = try await before.ask("window.xdiveLayerBridge.unsaved()")
        #expect(made.count == 3)
        try await after.run("window.xdiveLayerBridge.save(\(try #require(App.encodeJSON(made))))")
        for (y, isThere) in [(200, true), (300, false), (400, true), (500, false), (600, true)] {
            var painted = -1.0
            for _ in 0..<200 where painted < 0 || (painted > 0.5) != isThere {
                painted = try await after.ask("""
                (() => {
                  const canvas = document.querySelector('.sl-ink canvas'), box = canvas.getBoundingClientRect(), scale = canvas.width / box.width;
                  if (!canvas.width) return 0;
                  const { data } = canvas.getContext('2d').getImageData((400 - box.left) * scale, (\(y) - 4 - box.top) * scale, 8 * scale, 8 * scale);
                  return data.filter((dot, at) => at % 4 === 3 && dot > 60).length / (data.length / 4);
                })()
                """)
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect((painted > 0.5) == isThere, "at \(y): \(painted)")
        }
    }

    // MARK: What the app does with it

    private func session(_ overlay: OverlayController) -> ClientSession {
        var config = SessionConfig()
        (config.mode, config.inputTap) = (.guide, false)
        return ClientSession(config: config, overlay: overlay)
    }

    /// Esc is pressed in every app all day. What a cover hides from friends must not show for it, nor when Esc twice stops an AI.
    @Test func escapeNeverTakesACoverOff() async throws {
        let overlay = OverlayController(), session = session(overlay), marks = overlay.marks
        var now = 0.0
        marks.show([MarkDay.circle("ring", at: MarkDay.spot(100, 100), seconds: 6),
                    NewMark(id: "hides", by: "pen", kind: .cover, at: [MarkDay.spot(300, 300)], says: "Hidden")], now: now)
        for press in [session.escapePressed, session.userStop] {
            press()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            for _ in 0..<120 { now += 1.0 / 60; marks.step(now: now) }
            #expect(marks.shown.map(\.id) == ["hides"])
        }
        marks.clearAll()
        for _ in 0..<120 { now += 1.0 / 60; marks.step(now: now) }
        #expect(marks.shown.isEmpty)
    }

    /// One Esc leaves drawing and nothing else. The next one takes off what the AIs show you, and Esc twice does both.
    @Test func escapeWipesNothingYouDrew() async throws {
        let overlay = OverlayController(), session = session(overlay), layer = overlay.screenLayer, marks = overlay.marks
        var now = 0.0
        func show() { marks.show([MarkDay.circle("ring", at: MarkDay.spot(100, 100), seconds: 6)], now: now) }
        /// After two seconds, enough to fade.
        func isThere() async -> Bool {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            for _ in 0..<120 { now += 1.0 / 60; marks.step(now: now) }
            return !marks.shown.isEmpty
        }
        show()
        layer.setInteractive(true)
        let said = layer.pendingScripts.count
        session.escapePressed()
        session.escapePressed()  // the same key, heard by the panel and by the tap
        #expect(!layer.isInteractive)
        #expect(await isThere())
        #expect(layer.pendingScripts.dropFirst(said).allSatisfy { $0.contains("setInteractive(false)") || $0.contains("setMakers") }, "the page is told nothing else")
        try await Task.sleep(for: .milliseconds(350))
        session.escapePressed()
        #expect(await !isThere())
        show()
        layer.setInteractive(true)
        session.userStop()
        #expect(!layer.isInteractive)
        #expect(await !isThere())
    }

    @Test func whatAnAIDrawsHasTheColourOfItsCursorAndClearTakesOnlyItsOwn() async throws {
        let overlay = OverlayController(), session = session(overlay), layer = overlay.screenLayer
        var done: [Bool] = []
        session.events.commandDone = { done.append($1.ok) }
        func say(_ line: String) async throws -> String {
            let count = done.count
            var command = WireCommand(cmdID: UUID().uuidString, line: line, mode: "guide")
            command.by = "chat-Juno"
            session.queue = [command]
            session.pump()
            for _ in 0..<3000 where done.count == count { try await Task.sleep(for: .milliseconds(10)) }
            return layer.pendingScripts.last { !$0.contains("setMakers") } ?? ""
        }
        let colour = overlay.cursors.hex(of: "chat-Juno")
        #expect(try await say("circle 400 300 40").contains("\"color\":\"\(colour)\""))
        #expect(try await say("circle 400 300 40 color=red").contains("\"color\":\"red\""), "it may choose another")
        #expect(try await say("clear") == App.scriptForTakeAway(["chat-Juno"]))
        layer.isPaused = true
        #expect(try await say("circle 400 300 40") == App.scriptForTakeAway(["chat-Juno"]), "you turned it off: nothing is drawn")
        #expect(done == [true, true, true, false])
    }
}

extension DrawingPageTests {
    @Test func aRestingPenOnAnotherDesktopLeavesTheAppItsButtons() async throws {
        let layer = ScreenLayerHostController()
        var here = true
        layer.opensWindows = false
        layer.isOnDesktop = { _ in here }
        let other = DisplayGeometry(id: 8, x: -1200, y: -800, widthPt: 1200, heightPt: 800, scale: 2)
        layer.rebuild(on: [DrawingPage.left, other], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.last), panel = try #require(layer.hostedPanels.last)
        for _ in 0..<300 where try await web.evaluateJavaScript("!!window.xdiveLayerBridge") as? Bool != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        layer.inkFrame([["by":"pen", "name":"Blue", "id":"one", "lines":[[[-900,-500],[-750,-500]]],
                        "width":5, "color":"#3399aa", "part":1, "alpha":1, "save":true]])
        let line = CGPoint(x: -830, y: -500)
        // A button of the app below lies under the drawing: that press belongs to the app.
        panel.inkPress.under.controlBeneath = { _ in CGRect(x: line.x - 20, y: line.y - 10, width: 40, height: 20) }
        for _ in 0..<50 {
            layer.step(pointer: line, pressed: false)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.ignoresMouseEvents && !layer.isInteractive)
        let button = try #require(try await web.evaluateJavaScript("""
            (() => { const r=document.querySelector('.sl-ink-actions button')?.getBoundingClientRect();
            return r ? [r.x+r.width/2,r.y+r.height/2] : null })()
            """) as? [Double])
        let press = CGPoint(x: button[0]-1200, y: button[1]-800)
        layer.step(pointer: press, pressed: true)
        #expect(panel.ignoresMouseEvents)
        layer.step(pointer: press, pressed: false)
        #expect(!panel.ignoresMouseEvents && !panel.canBecomeKey && layer.hostedPanels[0].ignoresMouseEvents)
        layer.step(pointer: line, pressed: false)
        #expect(panel.ignoresMouseEvents)
        // With nothing of the app below under it, the drawing can be taken in the hand.
        panel.inkPress.under.controlBeneath = { _ in nil }
        let bare = CGPoint(x: -780, y: -500)
        for _ in 0..<300 where panel.ignoresMouseEvents {
            layer.step(pointer: bare, pressed: false)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!panel.ignoresMouseEvents && !layer.isInteractive)
        layer.step(pointer: press, pressed: false)
        here = false
        layer.step(pointer: press, pressed: false)
        #expect(panel.ignoresMouseEvents)
        here = true
        layer.step(pointer: press, pressed: false)
        #expect(panel.ignoresMouseEvents)
    }

    @Test func aReplacementPageGetsTheWholeLiveStroke() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        func ready() async throws -> WKWebView {
            let web = try #require(layer.hostedWebViews.first)
            for _ in 0..<300 where try await web.evaluateJavaScript("!!window.xdiveLayerBridge") as? Bool != true {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(80))
            return web
        }
        _ = try await ready()
        layer.inkFrame([["by":"pen","name":"Blue","id":"line","lines":[[[25,100],[325,100]]],
                         "width":5,"color":"#3399aa","part":0.4,"alpha":1,"save":false]])
        layer.rebuild(on: [DrawingPage.left], service: nil)
        let next = try await ready()
        layer.inkFrame([["by":"pen","id":"line","part":0.7,"alpha":1,"save":false]])
        #expect(try await next.evaluateJavaScript("document.querySelectorAll('[data-mark-ref]').length") as? Int == 1)
        #expect(try await next.evaluateJavaScript("window.xdiveLayerBridge.unsaved().length") as? Int == 0)
        layer.inkFrame([["by":"pen","id":"line","gone":true]])
        #expect(try await next.evaluateJavaScript("document.querySelectorAll('[data-mark-ref]').length") as? Int == 0)
    }

    @Test func aTerminatedPageReleasesItsButtonsBeforeReload() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.isOnDesktop = { _ in true }
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.first)
        let panel = try #require(layer.hostedPanels.first)
        let button = ["x": 42, "y": 212, "width": 80, "height": 32]
        layer.handleScriptMessage(body: ["type":"ink:places", "payload":["buttons":[button], "boxes":[]]], from:web)
        layer.step(pointer: CGPoint(x: 60, y: 225), pressed: false)
        #expect(!panel.ignoresMouseEvents)
        layer.webViewWebContentProcessDidTerminate(web)
        #expect(panel.ignoresMouseEvents)
        layer.step(pointer: CGPoint(x: 60, y: 225), pressed: false)
        #expect(panel.ignoresMouseEvents)
    }

    @Test func aSavedLineWaitsForTheNewPageToFinishLoading() async throws {
        let layer = ScreenLayerHostController()
        layer.opensWindows = false
        layer.rebuild(on: [DrawingPage.left], service: nil)
        defer { layer.hide() }
        let web = try #require(layer.hostedWebViews.first)
        for _ in 0..<500 where web.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await web.evaluateJavaScript("window.received = 0; window.xdiveLayerBridge.inkFrame = rows => { received += rows.length }; 0")
        layer.webView(web, didCommit: nil)
        layer.inkFrame([["by":"pen", "id":"line", "save":true, "lines":[[[25,100],[325,100]]]]])
        #expect(try await web.evaluateJavaScript("received") as? Int == 0)
        layer.webView(web, didFinish: nil)
        #expect(try await web.evaluateJavaScript("received") as? Int == 1)
    }

    @Test func aCoverGrowsWithTheWindowAndStaysSolidUnderTheSpotlight() async throws {
        let page = try await DrawingPage()
        try await page.run("""
            const b = window.xdiveLayerBridge;
            b.setSpotlight('other',0.2);
            for (const width of [80,180]) b.inkFrame([{id:'mask',by:'pen',name:'Blue',lines:[],
              areas:[[100,200,width,60]],color:'#333333',cover:true,part:1,alpha:1,save:false}])
            """)
        #expect(try await page.lines() == [100.0...280.0])
        let opacity: String = try await page.ask("getComputedStyle(document.querySelector('[data-mark-ref]')).opacity")
        #expect(opacity == "1")
    }
}
