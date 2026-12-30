import Foundation

/// A place an AI names for a mark: a rectangle in picture pixels, and the thing it is on, when it is on one.
public struct MarkSpotWire: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    /// How wide and high the picture is that this was measured in. Absent: the newest one.
    public var of: [Double]?
    /// The table and number of the thing the rectangle is on. The rectangle may be only a part of that thing.
    public var table: String?
    public var n: Int?
    /// Only these words of the thing's text are meant.
    public var words: String?
}

/// The kinds of mark an AI can ask for.
public enum MarkKind: String, Codable, Equatable, Sendable, CaseIterable {
    case circle, box, highlight, underline, cross, arrow, line, label, step, cover, draw
}

/// One mark as an AI asked for it.
public struct MarkWire: Codable, Equatable, Sendable {
    public var id: String
    public var kind: MarkKind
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
