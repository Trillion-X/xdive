import SwiftUI

/// Somebody else's pointer on your screen, and the card that hangs from it. Row path: `cursor`.
public struct CursorLook: LookRows {
    public static var key: String { "cursor" }

    /// What people are told apart by.
    public var colours: [LookColour]
    public var pointer: CursorPointerRows
    public var card: CursorCardRows
    /// The bigger card of a pointer that asks for something (`CursorAsk`).
    public var ask: CursorAskRows
    public var motion: CursorMotionRows
    public var place: CursorPlaceRows
    public var seconds: CursorSecondsRows
    /// What it does when something happens, by the word for that.
    public var moves: [String: CursorMoveRows]
    public var sizes: CursorSizeRows

    /// Which of `colours` somebody gets: always the same one, unless somebody else on screen has it.
    public func colour(for id: String, taken: Set<Int> = []) -> Int {
        let first = Int(id.unicodeScalars.reduce(UInt32(0)) { $0 &* 31 &+ $1.value } % UInt32(max(colours.count, 1)))
        return colours.indices.map { (first + $0) % colours.count }.first { !taken.contains($0) } ?? first
    }

    /// The arrow, from its tip.
    public var arrow: CGRect {
        let tip = pointer.tip
        return CGRect(x: 0, y: 0, width: pointer.size.width - tip.x, height: pointer.size.height - tip.y)
    }

    /// A card of this size, from the arrow's tip. On the left it mirrors: its right edge is as near as its left one was.
    /// Without an arrow the card's own corner stands there.
    public func card(of size: CGSize, onLeft: Bool, hasArrow: Bool = true) -> CGRect {
        guard hasArrow else { return CGRect(origin: CGPoint(x: onLeft ? -size.width : 0, y: 0), size: size) }
        return CGRect(origin: CGPoint(x: onLeft ? arrow.width - card.x - size.width : card.x, y: card.y), size: size)
    }

    /// The look of a cursor this many times as big. Hairlines, times and places stay as they are.
    public func sized(_ by: Double) -> CursorLook {
        guard by != 1 else { return self }
        var big = self
        big.pointer.width *= by
        big.pointer.shadow = pointer.shadow.sized(by)
        big.card = card.sized(by)
        big.motion.wordTravel *= by
        big.motion.ring = CursorRingRows(from: motion.ring.from * by, to: motion.ring.to * by, width: motion.ring.width * by, seconds: motion.ring.seconds)
        return big
    }
}

private struct CursorSizeKey: EnvironmentKey {
    static let defaultValue = 1.0
}

public extension EnvironmentValues {
    /// How many times as big as its rows say a cursor is drawn.
    var cursorSize: Double {
        get { self[CursorSizeKey.self] }
        set { self[CursorSizeKey.self] = newValue }
    }
}

/// What a cursor does with itself when something happens.
public struct CursorMoveRows: Codable, Sendable, Equatable {
    public enum Of: String, Codable, Sendable { case arrow, face, both }

    public init(of: Of, move: String? = nil) {
        self.of = of
        self.move = move
    }

    /// For people who choose what it does: "When it clicks". Left out where there is nothing to choose.
    public var when: String?
    /// What its card says meanwhile, in our own words.
    public var says: String?
    public var of: Of
    /// A row of `motions.json`.
    public var move: String?
    /// How far the motion goes. Left out: as its row says.
    public var much: Double?
    /// A ring goes out from the arrow's tip.
    public var ring: Bool?
}

/// How big people may make a cursor, and the sizes they choose from.
public struct CursorSizeRows: Codable, Sendable, Equatable {
    public struct Choice: Codable, Sendable, Equatable {
        public var name: String
        public var size: Double
    }

    public var least: Double
    public var most: Double
    public var choices: [Choice]
}

/// The arrow. The two line widths are for a width of 28 and grow with it.
public struct CursorPointerRows: Codable, Sendable, Equatable {
    public var width: Double
    public var outline: LookColour
    public var outlineWidth: Double
    public var shine: LookColour
    public var shineWidth: Double
    public var shadow: CursorShadowRows

    var scale: Double { width / PointerShape.box.width }
    public var size: CGSize { CGSize(width: width, height: (PointerShape.box.height * scale).rounded()) }
    /// Where the arrow points, inside its own frame.
    public var tip: CGPoint { CGPoint(x: PointerShape.tip.x * scale, y: PointerShape.tip.y * scale) }
}

public struct CursorShadowRows: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var radius: Double
    public var y: Double

    func sized(_ by: Double) -> Self { Self(colour: colour, radius: radius * by, y: y * by) }
}

public struct CursorTextRows: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: String
    public var colour: LookColour

    func sized(_ by: Double) -> Self { Self(size: size * by, weight: weight, colour: colour) }
}

/// The card. `x` and `y` run from the arrow's tip to its near corner.
public struct CursorCardRows: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    /// Closed, or open on one line.
    public var height: Double
    public var maxWidth: Double
    /// No card is wider than this, however big the cursor is.
    public var widest: Double
    /// The face's height, and the room around it.
    public var face: Double
    public var padding: Double
    /// Beside the words: on the face's side, and on the far side.
    public var wordsLeading: Double
    public var wordsTrailing: Double
    /// Between the name and the word, and between the lines.
    public var gap: Double
    /// Beside something else on its line, the word gets at least this much, or all it needs if that is less. Otherwise it isn't there.
    public var wordMinWidth: Double
    public var lineGap: Double
    /// Under the last line, when there is more than the first.
    public var lineBottom: Double
    public var cornerRadius: Double
    public var surface: LookColour
    public var border: LookColour
    public var borderWidth: Double
    /// The outline in the person's own colour, while you talk to them.
    public var chosenBorderWidth: Double
    public var shadows: [CursorShadowRows]
    /// Under the face while the card is closed: then there is no card, only the face.
    public var faceShadow: CursorShadowRows
    public var figure: CursorFigureRows
    public var name: CursorTextRows
    public var word: CursorTextRows
    /// What somebody says, and how many lines of it there is room for. A cursor that is bigger than usual has fewer, and its letters get
    /// smaller until all of it is there.
    public var says: CursorTextRows
    public var saysLines: Int
    public var saysLinesBig: Int
    public var line: CursorTextRows
    /// What it did before.
    public var past: CursorTextRows
    /// The number of the others. It has no card, so its colour is the same on a light and a dark screen.
    public var more: CursorTextRows

    func sized(_ by: Double) -> Self {
        var big = self
        for part: WritableKeyPath<Self, Double> in [\.x, \.y, \.height, \.face, \.padding, \.wordsLeading, \.wordsTrailing, \.gap, \.wordMinWidth, \.lineGap, \.lineBottom, \.cornerRadius, \.chosenBorderWidth] {
            big[keyPath: part] *= by
        }
        big.maxWidth = min(maxWidth * by, max(maxWidth, widest))
        if by > 1 { big.saysLines = saysLinesBig }
        big.shadows = shadows.map { $0.sized(by) }
        big.faceShadow = faceShadow.sized(by)
        big.figure = figure.sized(by)
        (big.name, big.word, big.says, big.line, big.past, big.more) = (name.sized(by), word.sized(by), says.sized(by), line.sized(by), past.sized(by), more.sized(by))
        return big
    }
}

/// The face beside an arrow. It stands on its own as the arrow does: cut along its own outline, with an edge around it and
/// nothing behind it. It reaches a little out of its room, and out of the card.
public struct CursorFigureRows: Codable, Sendable, Equatable {
    /// Its longest side. A face that fills its whole picture is a circle instead, `round` wide.
    public var longest: Double
    public var round: Double
    public var edge: Double
    /// The edge of one that needs you, or speaks: it has the colour for that.
    public var callingEdge: Double
    public var colour: LookColour

    func sized(_ by: Double) -> Self {
        Self(longest: longest * by, round: round * by, edge: edge * by, callingEdge: callingEdge * by, colour: colour)
    }
}

public struct CursorMotionRows: Codable, Sendable, Equatable {
    public var open: AnimationLook
    public var close: AnimationLook
    /// Words come once there is room for them, and are gone before the card closes over them.
    public var wordsCome: AnimationLook
    public var wordsGo: AnimationLook
    public var word: AnimationLook
    /// How far a new word comes from, and the old one goes to.
    public var wordTravel: Double
    public var appear: AnimationLook
    public var appearScale: Double
    /// Another size.
    public var size: AnimationLook
    /// A real click on the screen leaves this ring.
    public var ring: CursorRingRows
    public var follow: CursorFollowRows
}

/// Seconds a cursor stays behind what it goes along with: a window that is dragged, a person's own hand.
public struct CursorFollowRows: Codable, Sendable, Equatable {
    public var window: Double
    public var hand: Double
}

public struct CursorRingRows: Codable, Sendable, Equatable {
    public var from: Double
    public var to: Double
    public var width: Double
    public var seconds: Double
}

/// Where cursors stand. Points.
public struct CursorPlaceRows: Codable, Sendable, Equatable {
    /// How many at once; the rest are a number.
    public var most: Int
    /// Down a window's right edge.
    public var fromTop: Double
    public var step: Double
    public var fromBottom: Double
    /// Inside that edge, and outside it.
    public var inside: Double
    public var outside: Double
    /// Room around your own pointer.
    public var clear: Double
    /// How near one that needs you comes.
    public var toYouX: Double
    public var toYouY: Double
}

public struct CursorSecondsRows: Codable, Sendable, Equatable {
    /// How long a new word stays open, and how soon another may follow.
    public var word: Double
    public var betweenWords: Double
    /// How long what somebody says stays, so that you can read it.
    public var says: CursorReadingRows
    /// How long your pointer rests on a cursor before the cursor takes your click.
    public var rest: Double
    /// How long a cursor stays at the thing it pointed at.
    public var target: Double
    public var toYou: Double
    /// One that has not changed for this long gives its place to one that has.
    public var yield: Double
    /// How long one that is done stays to say so.
    public var done: Double
    /// How long the line stays that takes back what you changed.
    public var note: Double
}

/// How long words stay so that they can be read: this much for each letter, but not less than `least` nor more than `most`.
public struct CursorReadingRows: Codable, Sendable, Equatable {
    public var least: Double
    public var letter: Double
    public var most: Double

    public func seconds(for words: String) -> Double { min(max(Double(words.count) * letter, least), most) }
}
