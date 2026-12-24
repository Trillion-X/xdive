import SwiftUI

/// Ink drawn over a screen to show what is meant: circles, boxes, underlines, crosses, highlights, arrows, covers and free lines.
/// Lengths are points unless a row says otherwise. Row path: `mark`.
public struct MarkLook: LookRows {
    public static var key: String { "mark" }

    public var ink: MarkInkRows
    public var hand: MarkHandRows
    public var room: MarkRoomRows
    public var box: MarkBoxRows
    public var underline: MarkUnderlineRows
    public var cross: MarkCrossRows
    public var highlight: MarkHighlightRows
    public var arrow: MarkArrowRows
    public var label: MarkLabelRows
    public var step: MarkStepRows
    public var cover: MarkCoverRows
    public var draw: MarkDrawRows
    public var points: MarkPointsRows
    /// How long a mark takes to fade when it goes.
    public var leaveSeconds: Double
    public var live: MarkLiveRows

    /// How long a mark takes to draw: its length over the pen's speed, kept between `least` and `most`.
    public func seconds(for shape: MarkShape) -> Double {
        min(max(shape.length / draw.pointsPerSecond, draw.least), draw.most)
    }
}

/// The pen.
public struct MarkInkRows: Codable, Sendable, Equatable {
    public var width: Double
    /// How much its width breathes, as a part of it.
    public var pressure: Double
    /// Over how much of the line it thins at both ends, and what part of its width is left there.
    public var taper: Double
    public var thinEnds: Double
    public var casing: LookColour
    public var casingWidth: Double
    public var shadow: CursorShadowRows
}

/// How a hand goes round something.
public struct MarkHandRows: Codable, Sendable, Equatable {
    /// Where a circle begins, in degrees: -90 is the top, 0 is right.
    public var startsAt: Double
    /// How far it goes on past its own start: a part of the way round, and at most so many points.
    public var further: Double
    public var furtherMost: Double
    /// How far outside the loop it comes from and goes to, when it goes on for `furtherMost`; less when it goes on for less.
    public var comesFrom: Double
    public var goesTo: Double
    /// How far it strays from the exact line, at most.
    public var wander: Double
    /// What part of a circle's room its corners may use.
    public var inner: Double
}

/// The air round each kind of mark.
public struct MarkRoomRows: Codable, Sendable, Equatable {
    public var circle: Double
    public var box: Double
    public var underline: Double
    public var highlight: Double
    public var cover: Double
}

public struct MarkBoxRows: Codable, Sendable, Equatable {
    public var cornerRadius: Double
}

/// How far an underline reaches past the thing on both sides, and its bow.
public struct MarkUnderlineRows: Codable, Sendable, Equatable {
    public var reach: Double
    public var bow: Double
}

/// What crosses a thing out: how far it reaches past the thing, its bow, and how much it rises on its way to the right. A line of
/// words, more than `wide` times as wide as it is high, is crossed out by one stroke.
public struct MarkCrossRows: Codable, Sendable, Equatable {
    public var reach: Double
    public var bow: Double
    public var rise: Double
    public var wide: Double
}

public struct MarkHighlightRows: Codable, Sendable, Equatable {
    public var opacity: Double
    /// One swipe for each `lineHeight` of the thing's height, with `between` of air from one to the next.
    public var lineHeight: Double
    public var between: Double
    public var cornerRadius: Double
}

public struct MarkArrowRows: Codable, Sendable, Equatable {
    /// The air at both ends.
    public var gap: Double
    /// A part of its length, and at most so many points.
    public var bow: Double
    public var bowMost: Double
    /// Each side of the head, and the angle between it and the line.
    public var head: Double
    public var headDegrees: Double
}

public struct MarkLabelRows: Codable, Sendable, Equatable {
    public var lines: Int
}

public struct MarkStepRows: Codable, Sendable, Equatable {
    public var size: Double
    /// The number's size, as a part of the badge's.
    public var text: Double
    /// The number's colour on a dark and on a light badge, and the lightness (0 to 1) from which a badge is light.
    public var onDark: LookColour
    public var onLight: LookColour
    public var lightAbove: Double
    public var outline: LookColour
    public var outlineWidth: Double
    public var shadow: CursorShadowRows
}

public struct MarkCoverRows: Codable, Sendable, Equatable {
    public var surface: LookColour
    public var cornerRadius: Double
    /// What says that something is hidden here.
    public var symbol: String
    public var symbolSize: Double
    public var symbolColour: LookColour
}

public struct MarkDrawRows: Codable, Sendable, Equatable {
    public var pointsPerSecond: Double
    public var least: Double
    public var most: Double
    /// How far apart the points of a mark's line are.
    public var spacing: Double
}

/// A person's own line of more than `thinAbove` points is thinned, and strays from what they drew by at most `thinBy`.
public struct MarkPointsRows: Codable, Sendable, Equatable {
    public var thinAbove: Int
    public var thinBy: Double
}

/// How marks are kept on the screen. What each row means stands beside it in mark.json.
public struct MarkLiveRows: Codable, Sendable, Equatable {
    public var fadeSeconds: Double
    public var perAI: Int
    public var manyAbove: Int
    public var manyShare: Double
    public var lookEverySeconds: Double
    public var lookWhileMovingSeconds: Double
    public var movingSeconds: Double
    public var resizeMoreThan: Double
    public var wordGap: Double
    public var noteFromTop: Double
    public var noteSide: Double
}
