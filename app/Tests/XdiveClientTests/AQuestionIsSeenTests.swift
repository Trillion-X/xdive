import AppKit
import SwiftUI
import Testing
@testable import XdiveClient
@testable import XdiveCore

/// With the orb off, its default, a question showed nowhere on the screen, ended as a no after three seconds, and a second
/// one or another AI's work wiped it out.
@MainActor struct AQuestionIsSeenTests {
    private final class Heard { var answers: [String] = []; var now = 100.0 }

    private func model() -> (BuddyModel, Heard) {
        let model = BuddyModel(pointer: CGPoint(x: 700, y: 400)), heard = Heard()  // on the screen of these tests, wherever the real one is
        model.clock = { heard.now }
        model.injectedReason = { nil }
        model.onConfirm = { heard.answers.append("\($0) \($1.map { $0 ? "yes" : "no" } ?? "nobody")") }
        model.visible = false  // the orb is off
        return (model, heard)
    }

    /// Its AI gave up while somebody was about to press, and another question stands there. The press was not meant for that one.
    @Test func anAnswerCountsOnlyForTheQuestionThatWasRead() {
        let (model, heard) = model()
        for id in ["c1", "c2"] { model.requestConfirm(id: id, summary: "Press \"Send\"", countdown: 20) }
        heard.now += 1
        model.withdrawQuestion("c1")
        heard.now += 1
        model.answerConfirm(true, source: .click, to: "c1")
        model.answerConfirm(false, to: "c1")
        #expect(heard.answers.isEmpty && model.confirm?.id == "c2")
        model.answerConfirm(true, source: .click, to: "c2")
        #expect(heard.answers == ["c2 yes"] && model.confirm == nil)
    }

    /// One that came before there was a session still hears its answer when a session has come meanwhile, whichever way it ends.
    @Test func theAnswerGoesBackTheWayTheQuestionCame() {
        let (model, heard) = model()
        var early: [String] = []
        func asks(_ id: String, patience: Double = 60) {
            model.requestConfirm(id: id, summary: "Search the web", countdown: 60, patience: patience) { early.append("\(id) \($0.map { $0 ? "yes" : "no" } ?? "nobody")") }
        }
        asks("e1")
        asks("e2", patience: 1)
        asks("e3")
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20)
        heard.now += 1
        model.answerConfirm(true, source: .click)
        #expect(early == ["e1 yes", "e2 nobody"] && heard.answers.isEmpty && model.confirm?.id == "e3")
        model.dropQuestions()
        #expect(early == ["e1 yes", "e2 nobody", "e3 no"] && heard.answers == ["c1 no"])
        asks("e4")
        model.withdrawQuestion("e4")
        #expect(early.count == 3 && model.confirm == nil, "whoever no longer waits is told nothing")
    }

    /// Lays the overlay out as on the screen and says where it takes clicks.
    /// `atLeast`: so many places are waited for. A busy Mac may need long for them.
    private func taken(_ model: BuddyModel, atLeast: Int = 1) -> [CGRect] {
        let size = CGSize(width: 1440, height: 900)
        let host = NSHostingView(rootView: OverlayRootView(model: model, cursors: LiveCursors(), hoverGlanceState: ActorHoverGlanceState(), displayID: model.cardDisplay,
                                                           origin: .zero, size: size, visibleFrame: CGRect(origin: .zero, size: size)))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let end = Date() + 30
        while true {
            RunLoop.main.run(until: Date() + 0.1)
            let places = OverlayController.interactiveHitRects(visible: model.showsPill, pillRect: model.pillRect, card: model.cardRect)
            if places.count >= atLeast || Date() > end { return places }
        }
    }

    @Test func itStandsThereWithTheOrbOffAndSaysWhoAndWhat() throws {
        let (model, _) = model()
        #expect(taken(model, atLeast: 0).isEmpty)
        model.requestConfirm(id: "c1", summary: "Press \"Delete account\" in Bank", countdown: 20, who: "Claude Code")
        #expect(model.confirm?.words == "Claude Code wants to press \"Delete account\" in Bank")
        #expect(BuddyModel.Confirm(id: "c", summary: "Press \"Next\"", total: 9, start: 0).words == "An AI wants to press \"Next\"")
        for (program, name) in [("claude-code", "Claude Code"), ("codex-mcp-client", "Codex"), ("mcp-stdio", "An AI"), ("Rosa", "Rosa")] {
            #expect(BuddyModel.Confirm.name(program) == name)
        }
        let place = try #require(taken(model).first)
        #expect(place.width > 200 && place.height >= 36 && CGRect(x: 0, y: 0, width: 1440, height: 900).contains(place), "\(place)")
    }

    /// While the pen is out, the drawing bar stands where xDive's own pill stands else.
    @Test func nothingLiesOnTheDrawingBar() throws {
        let (model, _) = model(), bar = CGRect(x: 0, y: 900 - 58, width: 1440, height: 58)
        (model.visible, model.state) = (true, .listening)
        #expect(try #require(model.pillRect ?? taken(model).first).intersects(bar))
        model.isPenOut = true
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20, who: "Kai")
        let places = taken(model)
        let card = try #require(model.cardRect)
        #expect(places == [card] && !card.intersects(bar) && card.minY > 0, "\(places)")
    }

    /// While a listening bar is up (a problem or while drawing), a question stands above it, however long it is.
    @Test func aQuestionStandsAboveWhoHearsYou() throws {
        for (draws, summary) in [(false, "Press \"Send\""), (true, String(repeating: "Send this long letter to everybody in the club. ", count: 6))] {
            let (model, _) = model()
            (model.visible, model.isPenOut) = (false, draws)
            model.hears = draws ? .init(who: ["ada"], words: "Ada hears you") : .init(words: "Not answering", reach: .noAnswer)
            model.requestConfirm(id: "c1", summary: summary, countdown: 20, who: "Kai")
            let end = Date() + 30
            var gap: CGFloat = -1
            while gap < 7 || gap > 9, Date() < end {
                _ = taken(model, atLeast: 2)
                gap = try #require(model.pillRect).minY - (try #require(model.cardRect)).maxY
            }
            #expect(gap >= 7 && gap <= 9, "\(gap) between them")
            #expect(try #require(model.pillRect).maxY <= 900 - (draws ? 58 : 0))
        }
    }

    @Test(arguments: [true, false], [true, false])
    func cardsClearTheSpeakersWords(question: Bool, atTop: Bool) throws {
        let (model, _) = model()
        model.setFloatingPillOffset(CGSize(width: 0, height: atTop ? -900 : 0), persist: false)
        model.hears = .init(words: "Not answering", reach: .noAnswer)
        model.spoken = .init(keptOut: "Could you find the last train that leaves after the concert?", from: nil)
        if question { model.requestConfirm(id: "send", summary: "Press Send", countdown: 20) }
        else { model.tell("Input is blocked.", button: "Allow") {} }
        model.cardDisplay = model.hearsDisplay
        _ = taken(model, atLeast: 2)
        let bar = try #require(model.pillRect), card = try #require(model.cardRect)
        #expect(bar.height > 36)
        let gap = atTop ? card.minY - bar.maxY : bar.minY - card.maxY
        #expect(abs(gap - 8) <= 1, "bar \(bar), card \(card)")
    }

    @Test func twoAtOnceAreBothAnswered() {
        let (model, heard) = model()
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20)
        model.requestConfirm(id: "c2", summary: "Press \"Pay\"", countdown: 20)
        #expect(model.confirm?.id == "c1" && heard.answers.isEmpty)
        heard.now += 5
        model.answerConfirm(true, source: .click)
        #expect(model.confirm?.id == "c2" && heard.answers == ["c1 yes"] && model.state == .waiting)
        model.answerConfirm(true, source: .click)
        #expect(heard.answers == ["c1 yes"], "the second click of a double-click is no answer to the next one")
        heard.now += 1
        model.answerConfirm(true, source: .click)
        #expect(heard.answers == ["c1 yes", "c2 yes"] && model.confirm == nil)
    }

    @Test func oneWhoseAIGaveUpIsNotShown() {
        let (model, heard) = model()
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20, patience: 60)
        model.requestConfirm(id: "c2", summary: "Press \"Pay\"", countdown: 20, patience: 10)
        model.requestConfirm(id: "c3", summary: "Press \"Quit\"", countdown: 20, patience: 25)
        heard.now += 15
        model.answerConfirm(false)
        #expect(heard.answers == ["c1 no", "c2 nobody"] && model.confirm?.id == "c3" && model.confirm?.total == 10)
    }

    @Test func whatAnotherAIDoesEndsNoQuestionAndAStopEndsAll() {
        let (model, heard) = model()
        for id in ["c1", "c2"] { model.requestConfirm(id: id, summary: "Press \"Send\"", countdown: 20) }
        for label in ["Working", "Listening", "Thinking"] { model.setLabel(label) }
        model.set(state: .done)
        model.showError("Can't find Search")
        #expect(model.confirm?.id == "c1" && model.state == .waiting && heard.answers.isEmpty)
        model.dropQuestions()
        #expect(heard.answers == ["c1 no", "c2 no"] && model.confirm == nil && model.state == .idle)
    }

    @Test func oneThatItsAITookBackGoesAwayAndTheNextComes() {
        let (model, heard) = model()
        for id in ["c1", "c2", "c3"] { model.requestConfirm(id: id, summary: "Press \"Send\"", countdown: 20) }
        model.withdrawQuestion("c2")
        model.withdrawQuestion("c1")
        #expect(model.confirm?.id == "c3" && heard.answers.isEmpty)
        model.withdrawQuestion("c3")
        #expect(model.confirm == nil && model.state == .idle)
    }

    /// A pointer on the card stops the clock, but the AI doesn't wait longer for that. The card said "19 s left" for 45 s.
    @Test func theSecondsStayTrueUnderThePointer() throws {
        let (model, _) = model()
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20, patience: 45)
        var question = try #require(model.confirm)
        question.hoverStart = 101
        #expect(question.remaining(at: 120) == 19 && question.remaining(at: 135) == 10 && question.remaining(at: 145) == 0)
    }

    /// One touch of the card stopped its clock for good: it never heard that the pointer had left.
    @Test func theClockRunsAgainOnceThePointerIsOff() {
        let (model, heard) = model()
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20, patience: 45)
        model.cardRect = CGRect(x: 100, y: 100, width: 400, height: 40)
        for (second, x) in [(1.0, 0.0), (2, 200), (10, 200), (12, 0), (29, 0)] { model.advance(pointer: CGPoint(x: x, y: 120), now: 100 + second) }
        #expect(model.confirm?.pausedFor == 10 && heard.answers.isEmpty)
        model.advance(pointer: .zero, now: 130)
        #expect(heard.answers == ["c1 nobody"])
    }

    /// Its screen is unplugged while it stands: Allow works on the main screen at once, and the old place takes no click.
    @Test func itMovesWhenItsScreenIsGone() throws {
        let (model, _) = model()
        model.requestConfirm(id: "c1", summary: "Press \"Send\"", countdown: 20)
        model.cardDisplay = 999_999
        model.cardRect = CGRect(x: 3000, y: 700, width: 400, height: 40)
        model.keepCard(on: [CGMainDisplayID()])
        #expect(model.cardDisplay == CGMainDisplayID() && model.cardRect == nil)
        let places = taken(model)
        #expect(places.count == 1 && CGRect(x: 0, y: 0, width: 1440, height: 900).contains(places[0]), "\(places)")
    }

    /// Point 10 & 11: a long notice wraps inside the screen's width with height following, while the mode notice stays single-line at 36 pt.
    @Test func aLongNoticeWrapsInsideTheScreenAndKeepsTheModeNoticeAsToday() throws {
        func measure(_ model: BuddyModel, screen: CGSize) -> CGRect? {
            let host = NSHostingView(rootView: OverlayRootView(model: model, cursors: LiveCursors(), hoverGlanceState: ActorHoverGlanceState(), displayID: model.cardDisplay,
                                                               origin: .zero, size: screen, visibleFrame: CGRect(origin: .zero, size: screen)))
            host.frame = CGRect(origin: .zero, size: screen)
            host.layoutSubtreeIfNeeded()
            let end = Date() + 15
            while model.cardRect == nil && Date() < end {
                RunLoop.main.run(until: Date() + 0.05)
            }
            return model.cardRect
        }

        let narrow = CGSize(width: 640, height: 900)
        let (shortModel, _) = model()
        shortModel.tell("Your AIs can't click or type right now.", id: "mode", button: "Let them") {}
        let shortCard = try #require(measure(shortModel, screen: narrow))
        #expect(abs(shortCard.height - 36) <= 1 && shortCard.width <= narrow.width, "mode notice must stay 36 pt: \(shortCard)")

        let (longModel, _) = model()
        longModel.tell(
            "Emma picked who hears you: your server at very-long-machine-name.internal.example.com. Juno picked who speaks: your server at 10.0.0.4.",
            id: "voice",
            button: "Undo",
            close: "Keep"
        ) {}
        let longCard = try #require(measure(longModel, screen: narrow))
        #expect(longCard.height > 44, "long notice must wrap to multiple lines: \(longCard)")
        #expect(longCard.width <= narrow.width && CGRect(origin: .zero, size: narrow).contains(longCard), "must fit inside screen: \(longCard)")
    }

    @Test func keepWaitsAfterNoticeAppearsAndOverlayBindsNoticeIdentity() async throws {
        let (model, heard) = model()
        var answers: [Bool] = []
        model.tell("Emma picked who hears you: on this Mac.", id: "voice", mark: "m1", button: "Undo", close: "Keep") {
            answers.append($0)
            return nil
        }
        model.answerNotice(false)
        #expect(model.notice != nil && answers.isEmpty, "Keep must wait after the notice appears")
        heard.now += 1
        model.answerNotice(false)
        let end = Date() + 5
        while model.notice != nil && Date() < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.notice == nil && answers == [false])

        let overlay = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/XdiveClient/UI/Overlay.swift")
        let source = try String(contentsOf: overlay, encoding: .utf8)
        let card = try #require(source.components(separatedBy: "NoticePill(").last)
        let snippet = String(card.prefix(320))
        #expect(snippet.contains(".id(") && snippet.contains("notice.mark"))

        var secondAnswers: [Bool] = []
        model.tell("Emma picked who hears you: on this Mac.", id: "voice", mark: "m1", button: "Undo", close: "Keep") {
            secondAnswers.append($0)
            return nil
        }
        model.tell("Juno picked who speaks: on this Mac.", id: "voice", mark: "m2", button: "Undo", close: "Keep") {
            secondAnswers.append($0)
            return nil
        }
        heard.now += 1
        model.answerNotice(true, to: "voice", mark: "m1")
        model.answerNotice(false, to: "voice", mark: "m1")
        #expect(model.notice?.mark == "m2" && secondAnswers.isEmpty)
        model.clearNotice(id: "voice")
        model.answerNotice(true, to: "voice", mark: "m2")
        #expect(model.notice == nil && secondAnswers.isEmpty)
    }
}
