import SwiftUI

/// Somebody else's pointer on your screen, and the card that hangs from it. Row path: `cursor`.
public struct CursorLook: LookRows {
    public static var key: String { "cursor" }

    /// What people are told apart by.
    public var colours: [LookColour]
    public var pointer: CursorPointerRows
    public var card: CursorCardRows
    public var motion: CursorMotionRows
    public var place: CursorPlaceRows
    public var seconds: CursorSecondsRows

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
    public func card(of size: CGSize, onLeft: Bool) -> CGRect {
        CGRect(origin: CGPoint(x: onLeft ? arrow.width - card.x - size.width : card.x, y: card.y), size: size)
    }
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
}

public struct CursorTextRows: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: String
    public var colour: LookColour
}

/// The card. `x` and `y` run from the arrow's tip to its near corner.
public struct CursorCardRows: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    /// Closed, or open on one line.
    public var height: Double
    public var maxWidth: Double
    /// The face's height, and the room around it.
    public var face: Double
    public var padding: Double
    /// Beside the words: on the face's side, and on the far side.
    public var wordsLeading: Double
    public var wordsTrailing: Double
    /// Between the name and the word, and between the lines.
    public var gap: Double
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
    public var name: CursorTextRows
    public var word: CursorTextRows
    public var line: CursorTextRows
}

public struct CursorMotionRows: Codable, Sendable, Equatable {
    public var open: AnimationLook
    public var close: AnimationLook
    public var word: AnimationLook
    /// How far a new word comes from, and the old one goes to.
    public var wordTravel: Double
    /// One real step is one small press.
    public var pressScale: Double
    public var press: AnimationLook
    public var release: AnimationLook
    public var appear: AnimationLook
    public var appearScale: Double
    public var nodDegrees: Double
    public var nod: AnimationLook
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
    /// How long your pointer rests on a cursor before the cursor takes your click.
    public var rest: Double
    /// How long a cursor stays at the thing it pointed at.
    public var target: Double
    public var toYou: Double
    /// One that has not changed for this long gives its place to one that has.
    public var yield: Double
    /// How long one that is done stays to say so.
    public var done: Double
}
