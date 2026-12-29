import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing

@testable import XdiveClient
import XdiveCore

/// The confirmation pill never says yes on its own: Allow has no Return shortcut,
/// ignores the first 0.5 s, ignores input Freefall posted (tagged, or while
/// the executor acts), and every approval is logged with its source. No
/// event is posted: CGEvents are built only to read their fields.
@Suite @MainActor struct ConfirmPillTests {  // BuddyModel belongs to the main thread; in parallel it crashed the run
    final class Box: @unchecked Sendable {
        var t = 100.0
        var injected: String?
        var answers: [(String, Bool?)] = []
        var log: [String] = []
    }

    func model() -> (BuddyModel, Box) {
        let m = BuddyModel()
        let b = Box()
        m.clock = { b.t }
        m.injectedReason = { b.injected }
        m.onConfirm = { id, ok in b.answers.append((id, ok)) }
        m.onLog = { b.log.append($0) }
        m.requestConfirm(id: "c1", summary: "Press Send", countdown: 10)
        return (m, b)
    }

    @Test func nowIgnoresTheFirstHalfSecond() {
        let (m, b) = model()
        b.t = 100.4
        m.answerConfirm(true, source: .click)
        #expect(m.confirm != nil && b.answers.isEmpty)  // still waiting for the user
        #expect(b.log == ["confirmation c1: approval by click ignored: it came less than 0.5 s after the pill appeared"])
        b.t = 100.6
        m.answerConfirm(true, source: .click)
        #expect(m.confirm == nil && b.answers.count == 1 && b.answers[0] == ("c1", true))
    }

    @Test func inputFreefallPostedNeverApproves() {
        for reason in ["the event was posted by xdive", "xdive was posting input"] {
            let (m, b) = model()
            b.t = 105
            b.injected = reason
            for source in [BuddyModel.ConfirmSource.click, .key, .accessibility, .program] {
                m.answerConfirm(true, source: source)
            }
            #expect(m.confirm != nil && b.answers.isEmpty)
            #expect(b.log.count == 4 && b.log.allSatisfy { $0.hasSuffix("ignored: \(reason)") })
            // A "no" always counts, whatever sent it.
            m.answerConfirm(false, source: .key)
            #expect(m.confirm == nil && b.answers.count == 1 && b.answers[0] == ("c1", false))
        }
    }

    @Test func everyApprovalIsLoggedWithItsSource() {
        for (source, words) in [(BuddyModel.ConfirmSource.click, "click"), (.key, "key"),
                                (.accessibility, "accessibility action")] {
            let (m, b) = model()
            b.t = 101
            m.answerConfirm(true, source: source)
            #expect(b.log == ["confirmation c1 approved (\(words))"])
            #expect(b.answers.count == 1 && b.answers[0].1 == true)
        }
        // A cancel is not an approval: nothing to log.
        let (m, b) = model()
        m.answerConfirm(false)
        #expect(b.log.isEmpty)
    }

    /// The words said "in 10 seconds", as if it would go ahead by itself.
    @Test func noAnswerMeansNoAndTheWordsSaySo() {
        let (m, b) = model()
        m.advance(pointer: .zero, now: 111)
        #expect(b.answers.map(\.1) == [nil], "nobody said no")
        let reply = ConfirmReply(confirmID: "c1", approved: nil)
        #expect(!reply.approved && reply.unanswered == true && ConfirmReply(confirmID: "c1", approved: false).unanswered == nil)
        #expect(BuddyModel.confirmWords("Claude wants to press \"Send\" in Mail", seconds: 10)
            == "xdive needs your OK. Claude wants to press \"Send\" in Mail. 10 seconds. Nothing happens if you don't answer.")
    }

    /// Whoever says yes to a command has read it, or heard it.
    @Test func whatWouldHappenStandsUnderTheQuestionWordForWord() throws {
        let (m, _) = model()
        m.answerConfirm(false)
        m.requestConfirm(id: "c2", summary: "list files in Downloads.\nls ~/Downloads\n| head", countdown: 120, who: "Juno")
        let asks = try #require(m.confirm)
        #expect(asks.words == "Juno wants to list files in Downloads." && asks.exactly == "ls ~/Downloads\n| head")
        #expect(BuddyModel.confirmWords(asks.aloud, seconds: 120).hasPrefix("xdive needs your OK. Juno wants to list files in Downloads. ls ~/Downloads\n| head. 120 seconds. Nothing happens"))
    }

    @Test func theClockHasUnitsAndStopsWithoutAnAnswer() {
        #expect(BuddyModel.Confirm.seconds(13) == "13 s")
        #expect(BuddyModel.Confirm.noAnswer == "Nothing happens if you don't answer.")
    }

    /// What takes more than eight lines scrolls. Before, the end of a long command was cut off, and somebody could say yes to it.
    @Test func allOfItCanBeRead() {
        #expect(WordForWord.lines("ls ~/Downloads") == 1 && WordForWord.lines("one\n\nthree") == 3)
        #expect(WordForWord.lines(String(repeating: "a", count: 60)) == 1 && WordForWord.lines(String(repeating: "a", count: 61)) == 2)
        func height(_ words: String) -> CGFloat {
            NSHostingView(rootView: ConfirmPill(summary: "Juno wants to tidy up.", exactly: words, remaining: 9, onApprove: { _ in }, onCancel: {})).fittingSize.height
        }
        let eight = height(Array(repeating: "rm old.zip", count: 8).joined(separator: "\n")), hundred = height(Array(repeating: "rm old.zip", count: 100).joined(separator: "\n"))
        #expect(eight > height("rm old.zip") + 60)
        #expect(abs(hundred - eight) < 30, "a hundred lines take no more room than eight: \(eight), \(hundred)")
    }

    @Test func confirmationAndWorkShareTheSameBareMark() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/XdiveClient/UI/BuddyViews.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let pill = try #require(source.components(separatedBy: "public struct ConfirmPill: View {").last)
        #expect(pill.contains("PillFace("))
        #expect(source.components(separatedBy: "PillFace(").count >= 3)
    }

    @Test func theFaceBelongsToTheQuestion() {
        func face(_ who: String?) -> String? {
            let c = BuddyModel.Confirm(id: "check", summary: "Send", total: 9, start: 0, who: who)
            return ConfirmPill(c, remaining: 9, onApprove: { _ in }, onCancel: {}).faceID
        }
        #expect(face("Ada") == "Ada" && face("codex-mcp-client") == "Codex")
        #expect(face("xdive") == nil && face(nil) == nil)
    }

    @Test func onlyCommandsKeepFixedWidthLetters() {
        func width(_ summary: String, _ text: String) -> CGFloat {
            let question = BuddyModel.Confirm(id: "check", summary: summary, exactly: text, total: 9, start: 0, who: "Ada")
            return NSHostingView(rootView: ConfirmPill(question, remaining: 9, onApprove: { _ in }, onCancel: {})).fittingSize.width
        }
        let narrow = "Item: " + String(repeating: "i", count: 32)
        let wide = "Item: " + String(repeating: "W", count: 32)
        #expect(width("Press \"Delete\"", wide) > width("Press \"Delete\"", narrow) + 40)
        #expect(width("Run a command", wide) == width("Run a command", narrow))
    }

    /// Return still on its way from the agent's typed line must not press Allow:
    /// the pill has Esc for Cancel and no default action. (Read from the
    /// source: SwiftUI does not expose a view's shortcuts.)
    @Test func nowHasNoReturnShortcut() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/XdiveClient/UI/BuddyViews.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "public struct ConfirmPill: View {"))
        let end = try #require(source.range(of: "struct PillTextButton", range: start.upperBound..<source.endIndex))
        let pill = String(source[start.lowerBound..<end.lowerBound])
        #expect(!pill.contains(".defaultAction"))
        #expect(pill.contains(".keyboardShortcut(.cancelAction)"))
    }

    // MARK: Freefall's own input

    @Test func theExecutorMarksTheTimeItActs() {
        let tracker = InjectedInput()
        var t = 50.0
        tracker.clock = { t }
        #expect(!tracker.posting)
        tracker.begin()
        #expect(tracker.posting)
        tracker.begin()
        tracker.end()
        #expect(tracker.posting)  // the outer one still runs
        tracker.end()
        t += InjectedInput.grace / 2
        #expect(tracker.posting)  // events still in flight
        t += InjectedInput.grace
        #expect(!tracker.posting)
    }

    @Test func anExecutedLineCountsAsPosting() {
        let tracker = InjectedInput()
        var t = 50.0
        tracker.clock = { t }
        let e = Executor(mode: .drive, poster: RecordingPoster())
        e.injected = tracker
        e.whoHasTheKeys = { nil }
        _ = e.execute(.press(keys: ["return"]), mapping: nil)
        #expect(tracker.posting)
        t += 1
        #expect(!tracker.posting)
    }

    @Test func ourTagIsRecognised() throws {
        let tagged = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        tagged.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
        let plain = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        #expect(InjectedInput.isOurs(tagged))
        #expect(!InjectedInput.isOurs(plain))
        #expect(!InjectedInput.isOurs(nil))
    }

    @Test func theOverlayDropsKeysAndClicksFreefallPosted() throws {
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
        for (type, event) in [(NSEvent.EventType.keyDown, key), (.leftMouseDown, click)] {
            #expect(!OverlayPanel.dropsInjected(type, event), "a user's \(type) goes through")
            event.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag)
            #expect(OverlayPanel.dropsInjected(type, event), "xdive's own \(type) is dropped")
        }
        for type in [NSEvent.EventType.keyUp, .leftMouseUp, .rightMouseDown, .otherMouseUp, .flagsChanged] {
            #expect(OverlayPanel.dropsInjected(type, key))
        }
    }
}
