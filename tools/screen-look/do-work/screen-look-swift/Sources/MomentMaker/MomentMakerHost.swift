import ScreenLookMacChrome
import SwiftUI

/// One thing to pick: a moment, a picture, a sound, a material, a place. `value` is what is put in: the whole row for a
/// moment, a word like `picture:gold-coin` for the rest.
public struct MomentItem: Identifiable, Equatable, Sendable {
    public var id: String
    /// What a person calls it.
    public var name: String
    /// One sentence that says what it is or does.
    public var words: String
    public var value: MomentValue
    public var loved: Bool
    public var symbol: String?
    /// For a place on a screen: left, top, wide and tall, each from 0 to 1.
    public var box: [Double]?
    /// The place in the row that has to be filled in before a moment can play, such as whose cursor or which clip.
    public var asks: String?
    /// What it waits for, in words: "When somebody buys something". Nil: it only plays when somebody starts it.
    public var comes: String?
    /// It is switched on: when that happens, it comes by itself.
    public var on: Bool

    public init(
        id: String, name: String, words: String = "", value: MomentValue, loved: Bool = false, symbol: String? = nil, box: [Double]? = nil,
        asks: String? = nil, comes: String? = nil, on: Bool = false
    ) {
        self.id = id
        self.name = name
        self.words = words
        self.value = value
        self.loved = loved
        self.symbol = symbol
        self.box = box
        self.asks = asks
        self.comes = comes
        self.on = on
    }

    /// A moment, from its row. `words`: its sentence as the service reads it. Without that, one with names in curly
    /// brackets says nothing rather than those.
    public init(moment row: MomentValue, words: String? = nil, loved: Bool = false) {
        let own = row["words"].words ?? ""
        let name = row["name"].words ?? own
        self.init(id: row["id"].words ?? name, name: name, words: words ?? (own.contains("{") ? "" : own), value: row, loved: loved)
    }
}

/// Things that belong together, under their own folding name. An empty name draws no header.
public struct MomentGroup: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var items: [MomentItem]
    /// Whether it starts folded.
    public var folded: Bool
    /// It came with the player: what is in it stays off until the person switches it on.
    public var isReadyMade: Bool

    public init(id: String, name: String, items: [MomentItem], folded: Bool = false, isReadyMade: Bool = false) {
        self.id = id
        self.name = name
        self.items = items
        self.folded = folded
        self.isReadyMade = isReadyMade
    }
}

/// One thing a word can become: what is put in, and what a person calls it.
public struct MomentChoice: Equatable, Sendable {
    public var value: MomentValue
    public var name: String
    /// For a spot on the screen: left, top, wide and tall, each from 0 to 1.
    public var box: [Double]?

    public init(_ value: MomentValue, _ name: String, box: [Double]? = nil) {
        self.value = value
        self.name = name
        self.box = box
    }
}

/// A piece of the sentence that says what a moment does. One with an `at` can be changed.
public struct MomentWord: Equatable, Sendable {
    public var words: String
    public var at: String?
    public var kind: String?
    public var value: MomentValue
    /// The value as a person should see it while they type: ‹their name›, never a name in curly brackets.
    public var shows: String?
    public var least: Double?
    public var most: Double?
    public var choices: [MomentChoice]
    /// Whether it may be taken out altogether.
    public var mayGo: Bool
    /// For a part of a video or a sound: which one, as `video:name`.
    public var of: String?

    public init(
        _ words: String, at: String? = nil, kind: String? = nil, value: MomentValue = .none, shows: String? = nil,
        least: Double? = nil, most: Double? = nil, choices: [MomentChoice] = [], mayGo: Bool = false, of: String? = nil
    ) {
        self.words = words
        self.at = at
        self.kind = kind
        self.value = value
        self.shows = shows
        self.least = least
        self.most = most
        self.choices = choices
        self.mayGo = mayGo
        self.of = of
    }

    /// From one piece of what the core's `read` gives.
    public init(_ piece: MomentValue) {
        let names = piece["names"].list, boxes = piece["boxes"].list
        let choices = piece["choices"].list.enumerated().map { index, value in
            let box = boxes.indices.contains(index) ? boxes[index].list.compactMap(\.number) : []
            return MomentChoice(value, (names.indices.contains(index) ? names[index].words : value.words) ?? "", box: box.count == 4 ? box : nil)
        }
        self.init(
            piece["words"].words ?? "", at: piece["at"].words, kind: piece["kind"].words, value: piece["value"], shows: piece["shows"].words,
            least: piece["least"].number, most: piece["most"].number, choices: choices,
            mayGo: piece["may_go"] == .yes(true), of: piece["of"].words
        )
    }
}

public enum MomentSearch: Equatable, Sendable {
    /// Moments. No words: everything, theirs first.
    case moments(String)
    /// What the piece at `at` of this row can be changed to.
    case choices(kind: String, words: String, row: MomentValue, at: String)
}

public enum MomentPlay: Equatable, Sendable {
    case now
    /// From the wheel: where the pointer is, on the screen.
    case at(CGPoint)
    /// A moment that finishes being made after the person pressed.
    case automatic
    /// A sound chosen in the picker.
    case softly
}

public enum MomentKeep: Equatable, Sendable {
    case moment(MomentValue)
    case love(MomentValue, Bool)
    /// From now on it comes by itself, or no longer. What was changed is kept with it. When it has to know something before
    /// that, nothing is switched, and the item that comes back says what it `asks`.
    case on(MomentValue, Bool)
    /// A file of their own, dropped or chosen.
    case file(URL)
    /// A picture they copied.
    case picture(Data)
}

/// How a moment stands with whoever keeps it.
public struct MomentStanding: Equatable, Sendable {
    /// What is left after it was thrown away: nothing, or the ready-made one it was before they changed it.
    public enum Leaves: Sendable { case nothing, theOriginal }
    /// As in `MomentItem`.
    public var comes: String?
    public var on: Bool
    /// It is kept just like this, so there is nothing to keep.
    public var isKept: Bool
    /// The place in the row that has to be filled in before it can come.
    public var asks: String?
    /// Nil: nothing of it is theirs, so there is nothing to throw away.
    public var leaves: Leaves?

    public init(comes: String? = nil, on: Bool = false, isKept: Bool = false, asks: String? = nil, leaves: Leaves? = nil) {
        self.comes = comes
        self.on = on
        self.isKept = isKept
        self.asks = asks
        self.leaves = leaves
    }
}

/// A picture the host draws. A still when it isn't alive. There is never more than one alive in the maker.
public struct MomentPicture: Equatable, Sendable {
    /// `small`: a button or a tile of the wheel, with room for one clear thing.
    public enum Size: Sendable { case small, tile, desktop }
    /// `moment`, or the kind of the piece it is a choice for.
    public var kind: String
    public var value: MomentValue
    public var alive: Bool
    public var size: Size

    public init(kind: String, value: MomentValue, alive: Bool = false, size: Size = .tile) {
        self.kind = kind
        self.value = value
        self.alive = alive
        self.size = size
    }
}

/// Somebody a moment can be sent to: a friend, or a room with everybody in it.
public struct MomentFriend: Identifiable {
    public var id: String
    public var name: String
    /// Whose faces are drawn: one for a friend, the first ones of a room.
    public var faces: [String]
    /// Their own picture, in place of the living face.
    public var picture: Image?
    /// One line that says what will happen: "Sam is asked once."
    public var says: String

    public init(id: String, name: String, faces: [String], picture: Image? = nil, says: String) {
        self.id = id
        self.name = name
        self.faces = faces
        self.picture = picture
        self.says = says
    }
}

/// What the sender learns, and nothing more: never why. The words come from the app.
public struct MomentAnswer: Equatable, Sendable {
    public var words: String
    /// It plays there right now.
    public var plays: Bool

    public init(_ words: String, plays: Bool = false) {
        self.words = words
        self.plays = plays
    }
}

/// A video a moment can become: a row of `moment-maker.json`, so another size is another row.
public struct MomentVideo: Codable, Identifiable, Equatable, Sendable {
    /// `colour`: the moment's own behind it, as on its tile. `clear`: nothing, to lay it over another video.
    public enum Ground: String, Codable, Sendable { case colour, clear }

    public var id: String
    public var name: String
    public var width: Int
    public var height: Int
    public var ground: Ground
}

/// Everything the maker needs from an app. It knows no app, no service and no player.
@MainActor
public struct MomentMakerHost {
    public var find: (MomentSearch) async -> [MomentGroup]
    /// The sentence that says what a row does.
    public var read: (MomentValue) async -> [MomentWord]
    /// The row with one thing changed. `do.+` puts a step after the last one, nothing takes the piece out.
    public var put: (MomentValue, String, MomentValue) async throws -> MomentValue
    /// Plain words to a row. With a row: that one, changed as the words say.
    public var make: (String, MomentValue?) async throws -> MomentValue
    public var play: (MomentValue, MomentPlay) -> Void
    /// The id of what should stop, or nil for everything.
    public var stop: (String?) -> Void
    public var keep: (MomentKeep) async throws -> MomentItem
    /// Whether it went out. What becomes of it comes later (`MomentCardModel.heard`).
    public var send: (MomentValue, MomentFriend) async -> Bool
    /// Nil: nothing can be sent, and no button offers it.
    public var friends: (() async -> [MomentFriend])?
    /// Gets somebody in, when nobody is there. Nil: there is no button for it.
    public var invite: (() async -> Void)?
    public var view: (MomentPicture) -> AnyView
    /// The app's own dictation. Nil: no microphone is shown.
    public var listen: (() async -> String?)?
    /// How a row looks in a list, as pieces like those of the sentence: `icon`, `name`, `group` and `colour`. Nil: the card
    /// shows the sentence alone.
    public var head: ((MomentValue) async -> [MomentWord])?
    /// How a row stands. Nil: the card always offers Keep, and has no switch and nothing to throw away.
    public var stands: ((MomentValue) async -> MomentStanding?)?
    /// Throws away what is theirs of a moment. With true it brings back what was thrown away.
    public var forget: ((MomentValue, Bool) async throws -> Bool)?
    /// Films a moment into a file of the person's, best in their Movies, and says how far it is, from 0 to 1. It ends when its
    /// task is cancelled. Nil: no video is offered.
    public var film: ((MomentValue, MomentVideo, @escaping (Double) -> Void) async throws -> URL)?
    /// One quiet line, for what gets done while nobody looks at the maker.
    public var note: ((String) -> Void)?
    /// The file behind `video:name` or `sound:name`, for the strip that picks a part of it. Nil: no strip.
    public var part: ((String) async -> MomentPart?)?

    /// Allows the app to adjust sound as a clip plays.
    public var preview: ((ClipStripModel) -> Void)?
    /// Whether the press that is handled now is the person's own, and not one an AI made. Only theirs sends, saves or shares.
    public var isTheirs: () -> Bool = { true }

    /// Whether there is anything behind Send.
    var sends: Bool { friends != nil || film != nil }

    public init(
        find: @escaping (MomentSearch) async -> [MomentGroup],
        read: @escaping (MomentValue) async -> [MomentWord],
        put: @escaping (MomentValue, String, MomentValue) async throws -> MomentValue,
        make: @escaping (String, MomentValue?) async throws -> MomentValue,
        play: @escaping (MomentValue, MomentPlay) -> Void,
        stop: @escaping (String?) -> Void,
        keep: @escaping (MomentKeep) async throws -> MomentItem,
        send: @escaping (MomentValue, MomentFriend) async -> Bool = { _, _ in false },
        friends: (() async -> [MomentFriend])? = nil,
        invite: (() async -> Void)? = nil,
        view: @escaping (MomentPicture) -> AnyView,
        listen: (() async -> String?)? = nil,
        head: ((MomentValue) async -> [MomentWord])? = nil,
        stands: ((MomentValue) async -> MomentStanding?)? = nil,
        forget: ((MomentValue, Bool) async throws -> Bool)? = nil,
        film: ((MomentValue, MomentVideo, @escaping (Double) -> Void) async throws -> URL)? = nil,
        note: ((String) -> Void)? = nil,
        part: ((String) async -> MomentPart?)? = nil
    ) {
        self.find = find
        self.read = read
        self.put = put
        self.make = make
        self.play = play
        self.stop = stop
        self.keep = keep
        self.send = send
        self.friends = friends
        self.invite = invite
        self.view = view
        self.listen = listen
        self.head = head
        self.stands = stands
        self.forget = forget
        self.film = film
        self.note = note
        self.part = part
    }
}
