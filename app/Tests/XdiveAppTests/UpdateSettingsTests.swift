import Foundation
import ScreenLookMacChrome
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@MainActor @Suite struct UpdateSettingsTests {
    /// A controller that asks a stand-in for GitHub, with what was shown and opened.
    final class Rig {
        var asked = 0, shown: [String] = [], opened: [URL] = [], answer = BigQuestionAnswer.press
        let state: AppState, suite: String
        var updates: UpdateController!

        @MainActor init(_ name: String, status: Int = 200, answer: String?, commit: String = "14608d6") throws {
            suite = "ai.xdive.app.updates.\(name)"
            let store = try #require(UserDefaults(suiteName: suite))
            store.removePersistentDomain(forName: suite)
            state = AppState(store: store)
            updates = UpdateController(state: state, commit: commit) { [unowned self] request in
                asked += 1
                guard let answer else { throw URLError(.notConnectedToInternet) }
                return (Data(answer.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            updates.ask = { [unowned self] words in shown.append(words.title); return self.answer }
            updates.open = { [unowned self] in opened.append($0) }
        }
        deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    @Test func aNewerReleaseIsOfferedAndDownloadOpensIt() async throws {
        let r = try Rig("newer", answer: #"{"status":"ahead"}"#)
        await r.updates.check(.user)
        #expect(r.shown == ["There's a new xDive."])
        #expect(r.opened == [UpdateCheck.download])
        #expect(r.updates.menuTitle == "Download the New xdive…" && r.updates.menuEnabled)
        r.answer = .later
        r.updates.menuAction()
        while r.shown.count < 2 { await Task.yield() }
        #expect(r.asked == 1 && r.shown.count == 2 && r.opened.count == 1, "it stays in the menu without asking GitHub again")
    }

    @Test func theNewestCopySaysSo() async throws {
        let r = try Rig("same", answer: #"{"status":"identical"}"#)
        await r.updates.check(.user)
        #expect(r.shown == ["You have the newest xDive."] && r.opened.isEmpty)
        #expect(r.updates.menuTitle == "Check for Updates…")
    }

    @Test func offlineSaysSoAndIsNotTheDaysCheck() async throws {
        let r = try Rig("offline", answer: nil)
        r.answer = .later
        await r.updates.check(.user)
        #expect(r.shown == ["xDive couldn't check for updates."])
        #expect(r.state.defaults.object(forKey: "updateLastCheck") == nil)
    }

    @Test func aCopyWithNoCommitAsksNothing() async throws {
        let r = try Rig("own", answer: #"{"status":"ahead"}"#, commit: "")
        await r.updates.check(.user)
        #expect(r.asked == 0 && r.shown == ["This xDive was built from source."])
    }

    @Test func theDailyCheckIsOffUntilTurnedOnAndOnlyLeavesANote() async throws {
        let r = try Rig("daily", answer: #"{"status":"ahead"}"#)
        await r.updates.check(.daily)
        #expect(!r.state.updateDaily && r.asked == 0 && r.state.updateNote == nil)
        r.state.updateDaily = true
        await r.updates.check(.daily)
        #expect(r.asked == 1 && r.shown.isEmpty && r.opened.isEmpty)
        #expect(r.state.updateNote == "There's a new xDive.")
    }
}
