import Foundation
import MomentStage

/// A game with friends. The service decides who is asked and when it begins. What the game says while it runs goes from the
/// stage straight to the room and from the room straight to the stage: it can't wait for a round through the service.
extension MomentFriends {
    /// The game that is on here: its id, and whose connection (`room/id`) each player's name in it is.
    struct Game: Equatable { var id: String; var players: [String: String] }

    /// What came over the road for a game. Only a player of the game that is on is heard, under the name that belongs to the
    /// connection it came on. A name inside the message changes nothing.
    func heard(game message: [String: Any], on connection: String) {
        guard let game, message["id"] as? String == game.id, let name = game.players[connection] else { return }
        moments.stage?.heard(message, from: name)
    }

    /// What the stage's game says, to one player by name, or to all of them.
    func say(_ message: [String: Any], lane: String, to: String?) {
        guard let game, message["id"] as? String == game.id else { return }
        for (connection, name) in game.players where to == nil || to == name { tellRoom(connection, message, lane) }
    }

    func begins(_ id: String, players: [String: String]) { game = Game(id: id, players: players) }
}
