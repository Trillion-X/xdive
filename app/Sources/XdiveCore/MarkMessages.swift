import Foundation

/// A place an AI names for a mark, in picture pixels or, for a drawing, in the points all screens share.
public struct MarkSpotWire: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    /// How wide and high the picture is that this was measured in. Without of or drawing, use the newest picture.
    public var of: [Double]?
    /// The name of their drawing. Its rectangle is already in the points all screens share.
    public var drawing: String?
    /// The pose in the copy that supplied these coordinates.
    public var drawing_pose: DrawingPicturePose?
    /// A shared surface has already mapped this spot to display points.
    public var global: Bool?
    /// The table and number of the thing the rectangle is on. The rectangle may be only a part of that thing.
    public var table: String?
    public var n: Int?
    /// Only these words of the thing's text are meant.
    public var words: String?
}

public struct DrawingPicturePose: Codable, Equatable, Sendable {
    public let ref: String
    public let offset: [Double]
    public let scale: Double
    public let angle: Double
}

/// The kinds of mark an AI can ask for.
public enum MarkKind: String, Codable, Equatable, Sendable, CaseIterable {
    case circle, box, highlight, underline, cross, arrow, line, label, step, cover, draw
}

/// One mark as an AI asked for it.
public struct MarkWire: Codable, Equatable, Sendable {
    public var id: String
    public var kind: MarkKind
    public var color: String?
    public var width: Double?
    public var layer: String?
    /// May be absent: a mark without a thing.
    public var at: [MarkSpotWire]?
    public var to: MarkSpotWire?
    public var text: String?
    public var number: Int?
    /// An SVG path, for a drawing.
    public var draw: String?
    /// How wide and high the field is that `draw` was drawn in. Absent: 100 by 100.
    public var view: [Double]?
    /// Absent: the mark stays.
    public var seconds: Double?
    /// The sentence for somebody who cannot see the mark.
    public var says: String
}

/// `mark.show`: the marks one AI draws now.
public struct MarkShow: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var by: String
    public var marks: [MarkWire]
    public var edit: JSONValue?
}

/// `mark.clear`: the marks of one AI to take away. Without ids, all of its marks.
public struct MarkClear: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var by: String
    public var ids: [String]?
    /// Only those in this place: left, top, width and height in the points all screens share.
    public var `in`: [Double]?
}

/// What the app observed: the outcome of each mark of a `mark.show`, or how many a `mark.clear` took away. It goes in the
/// `observed` of a command result.
public struct MarkResult: Codable, Equatable, Sendable {
    public var marks: [MarkOutcome]?
    public var cleared: Int?

    public init(marks: [MarkOutcome]?, cleared: Int?) {
        self.marks = marks
        self.cleared = cleared
    }
}

public struct MarkOutcome: Codable, Equatable, Sendable {
    public var id: String
    public var ok: Bool
    /// gone, covered, off_screen, password, paused, hidden, seen, unreadable or no_overlay, when it is not ok.
    public var why: String?
    /// Which of the mark's spots it was about: counted from 0, `at` first, then `to`.
    public var spot: Int?
    /// Renderer truth: "painted", "accepted" (queued), "unavailable", or "refused".
    public var state: String?
    /// The display ID on which the mark was registered, when known.
    public var display: UInt32?
    /// Mark lifetime in seconds; nil when persistent (`keep: true`) or not drawn.
    public var seconds: Double?

    public init(
        id: String,
        ok: Bool,
        why: String? = nil,
        spot: Int? = nil,
        state: String? = nil,
        display: UInt32? = nil,
        seconds: Double? = nil
    ) {
        self.id = id
        self.ok = ok
        self.why = why
        self.spot = spot
        self.state = state
        self.display = display
        self.seconds = seconds
    }
}
