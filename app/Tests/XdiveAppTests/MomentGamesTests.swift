import Foundation
import MomentStage
import Testing
@testable import XdiveApp

/// A game with friends, in the app: what the service says reaches the stage, what the stage's game says reaches only the
/// players, and only they are heard. The service and the stage are made up; their rules have their own tests.
@Suite(.serialized) @MainActor struct MomentGamesTests {
    private func app() -> (MadeUpApp, Said) {
        let app = MadeUpApp(), said = Said()
        app.moments.friends.panel.show = { _ in }
        app.moments.friends.panel.screen = { MomentsOnTheRealPageTests.nowhere() }
        app.moments.friends.panel.typing = { nil }
        app.moments.friends.tellRoom = { said.sent.append(($0, $1, $2)) }
        return (app, said)
    }

    @MainActor final class Said { var sent: [(to: String, message: [String: Any], lane: String)] = [] }

    /// Maya's own game with Juno and Kim.
    private func begins(_ id: String = "g1") -> [String: Any] {
        ["id": id, "row": ["id": "tug", "name": "Tug", "words": "Tug.", "who": "together", "do": [["text": "Pull"]]], "me": "Maya", "from": "Maya",
         "people": ["Maya", "Juno", "Kim"], "players": ["r/juno": "Juno", "r/kim": "Kim"],
         "with": ["id": "r/juno", "by": "Juno and Kim", "stop": "Stop", "stop_all": "Stop everything from Juno and Kim"]]
    }

    private func message(_ k: String, id: String = "g1") -> [String: Any] { ["type": "moment", "say": "game", "id": id, "k": k] }

    @Test func itStandsOnTheStageAndOnlyItsPlayersAreHeard() async {
        let (app, said) = app()
        defer { app.forget() }
        app.moments.hear("moment:game", begins())
        #expect(app.stage.asked == ["game g1"])
        let with = app.stage.games[0].with
        #expect(with["me"] as? String == "Maya" && with["from"] as? String == "Maya" && with["people"] as? [String] == ["Maya", "Juno", "Kim"])
        #expect(app.moments.running.map(\.key) == ["g1"] && app.moments.friends.playing.map(\.by) == ["Juno and Kim"])

        let friends = app.moments.friends
        friends.heard(game: message("hand"), on: "r/juno")
        friends.heard(game: message("hand"), on: "r/mallory")
        friends.heard(game: message("hand", id: "other"), on: "r/juno")
        #expect(app.stage.heard.map(\.from) == ["Juno"], "a player of this game, under the connection's name")

        app.stage.host.send(message("at"), "cursor", nil)
        app.stage.host.send(message("do"), "control", "Kim")
        app.stage.host.send(message("do", id: "other"), "control", nil)
        #expect(said.sent.map(\.to).sorted() == ["r/juno", "r/kim", "r/kim"])
        #expect(said.sent.map(\.lane).sorted() == ["control", "cursor", "cursor"])
    }

    @Test func howItEndsIsToldToTheService() async {
        let (app, _) = app()
        defer { app.forget() }
        app.moments.hear("moment:game", begins())
        app.moments.hear("moment:game-left", ["id": "g1", "name": "Kim"])
        #expect(app.stage.left == ["Kim"])
        app.stage.host.told("ended", ["key": "g1", "why": "done", "left": 0])
        #expect(await app.until { app.heard("moment:ended").count == 1 })
        #expect(app.heard("moment:ended")[0]["stopped"] as? Bool == false && app.moments.running.isEmpty)

        app.moments.hear("moment:game", begins("g2"))
        app.stage.host.told("ended", ["key": "g2", "why": "stopped", "left": 0])
        #expect(await app.until { app.heard("moment:ended").count == 2 })
        #expect(app.heard("moment:ended")[1]["stopped"] as? Bool == true)

        app.moments.hear("moment:game", begins("g3"))
        app.moments.hear("moment:game-stop", ["id": "g3"])
        #expect(app.stage.asked.last == "stop g3" && app.moments.running.isEmpty)
    }

    @Test func escapeAndALockedScreenTakeThisPersonOut() async {
        let (app, _) = app()
        defer { app.forget() }
        app.moments.hear("moment:game", begins())
        #expect(app.moments.stops(escape(50)))
        #expect(app.stage.asked.last == "stop" && app.moments.running.isEmpty)
        #expect(await app.until { app.heard("moments_stop").count == 1 })

        let (other, _) = self.app()
        defer { other.forget() }
        other.moments.hear("moment:game", begins())
        other.busy.sleeps("lock", true)
        #expect(await other.until { other.heard("moment:ended").count == 1 })
        #expect(other.heard("moment:ended")[0]["stopped"] as? Bool == true, "the others hear of it")
    }

    @Test func noGameStartsOverAPassword() async {
        let (app, _) = app()
        defer { app.forget() }
        app.busy.hands = { (.infinity, 120) }
        app.moments.hear("moment:game", begins())
        #expect(app.stage.games.isEmpty && app.moments.running.isEmpty)
        #expect(await app.until { app.heard("moment:ended").count == 1 })
        #expect(app.heard("moment:ended")[0]["stopped"] as? Bool == true)
    }

    @Test func aMomentAndAGameOfOneFriendAreTwoCards() async {
        let (app, _) = app()
        defer { app.forget() }
        let friends = app.moments.friends
        let choices: [[String: Any]] = [["id": "once", "words": "Play", "main": true], ["id": "no", "words": "Not now", "no": true]]
        let moment: [String: Any] = ["from": "r/juno", "name": "Juno", "by": "Juno", "words": "Juno sent you stars.", "shown": 1, "choices": choices]
        var game = moment
        (game["words"], game["shown"], game["game"]) = ("Juno wants to play Sea pong", 2, "g1")
        app.moments.hear("moment:card", moment)
        app.moments.hear("moment:card", game)
        #expect(friends.cards.map(\.shown) == [1, 2])
        app.moments.hear("moment:card-gone", ["from": "r/juno"])
        #expect(friends.cards.map(\.game) == ["g1"])
        friends.answer(friends.cards[0], friends.cards[0].choices[0])
        #expect(friends.cards.isEmpty)
        #expect(await app.until { app.heard("moment:answer").count == 1 })
        #expect(app.heard("moment:answer")[0]["shown"] as? Int == 2)
    }
}
