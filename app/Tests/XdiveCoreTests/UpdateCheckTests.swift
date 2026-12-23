import Foundation
import Testing
@testable import XdiveCore

@Suite struct UpdateCheckTests {
    /// What GitHub's compare answers, seen on 23 Dec 2026 for an older, the same, a newer and an unknown commit.
    @Test(arguments: [
        (200, #"{"status":"ahead","ahead_by":1,"behind_by":0}"#, UpdateCheck.Outcome.available),
        (200, #"{"status":"identical","ahead_by":0,"behind_by":0}"#, .upToDate),
        (200, #"{"status":"behind","ahead_by":0,"behind_by":23}"#, .upToDate),
        (200, #"{"status":"diverged","ahead_by":2,"behind_by":3}"#, .ownBuild),
        (404, #"{"message":"Not Found"}"#, .ownBuild),
    ])
    func readsGitHubsAnswer(status: Int, body: String, want: UpdateCheck.Outcome) {
        #expect(UpdateCheck.outcome(status: status, body: Data(body.utf8)) == want)
    }

    @Test(arguments: [(200, "<html>"), (200, #"{"status":"new word"}"#), (403, "{}"), (429, "{}"), (500, ""), (0, "")])
    func neverCallsAStrangeAnswerUpToDate(status: Int, body: String) {
        guard case .failed(let why) = UpdateCheck.outcome(status: status, body: Data(body.utf8)) else {
            Issue.record("\(status) \(body) was not a failure"); return
        }
        #expect(why.hasSuffix("."))
    }

    @Test func asksOnlyAboutACommit() throws {
        let url = try #require(UpdateCheck.request(commit: "14608d6")?.url?.absoluteString)
        #expect(url == "https://api.github.com/repos/Trillion-X/xdive/compare/14608d6...latest?per_page=1&page=2")
        for not in ["", "main", "14608", "14608d6/../x", "14608d6?", String(repeating: "a", count: 41)] {
            #expect(UpdateCheck.request(commit: not) == nil, "\(not)")
        }
    }

    @Test func theDailyCheckIsOffUntilTurnedOnAndRunsOnceADay() {
        let now = Date()
        #expect(UpdateCheck.shouldCheck(.user, dailyOptIn: false, lastCheck: now, now: now))
        #expect(!UpdateCheck.shouldCheck(.daily, dailyOptIn: false, lastCheck: nil, now: now))
        #expect(UpdateCheck.shouldCheck(.daily, dailyOptIn: true, lastCheck: nil, now: now))
        #expect(!UpdateCheck.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(-3600), now: now))
        #expect(UpdateCheck.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(-86_400), now: now))
        #expect(UpdateCheck.shouldCheck(.daily, dailyOptIn: true, lastCheck: now.addingTimeInterval(3600), now: now))
    }
}
