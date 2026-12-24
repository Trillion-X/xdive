import SwiftUI

/// The small shared parts: key cap, wrapping layout, drag grip and progress ring. Row path: `small`.
public struct SmallLook: LookRows {
    public static var key: String { "small" }

    public var keycap: KeycapRows
    public var wrap: WrapRows
    public var dragGrip: DragGripRows
    public var progressRing: ProgressRingRows
}

/// A key cap. `lit` swaps in the `lit` values. `height` nil lets the key size to its text.
public struct KeycapRows: Codable, Sendable, Equatable {
    public var fontSize: Double
    public var fontWeight: String
    public var horizontalPadding: Double
    public var height: Double?
    public var cornerRadius: Double
    public var text: LookColour
    public var fill: LookColour
    public var stroke: LookColour
    public var strokeWidth: Double
    public var lit: KeycapLit
    /// The raised look (a tactile face with larger type), used when `Keycap(raised: true)`.
    public var raised: KeycapRaised?

    /// The raised key cap's type and size. `rounded` picks the rounded design.
    public struct KeycapRaised: Codable, Sendable, Equatable {
        public var fontSize: Double
        public var fontWeight: String
        public var rounded: Bool
        public var text: LookColour
        public var horizontalPadding: Double
        public var minWidth: Double
        public var minHeight: Double
        /// While it is `lit` it is down: how far, and how it gets there.
        public var sinks: Double?
        public var motion: AnimationLook?
        public var word: KeycapWord?
    }

    /// A key with a sign and a word ("⌃ control") looks like the key on the keyboard: the sign above, the word under it. Nil: on one line.
    public struct KeycapWord: Codable, Sendable, Equatable {
        public var fontSize: Double
        public var fontWeight: String
        public var gap: Double
        public var horizontalPadding: Double
        public var minWidth: Double
        public var minHeight: Double
        public var cornerRadius: Double
    }
}

public struct KeycapLit: Codable, Sendable, Equatable {
    public var text: LookColour
    public var fill: LookColour
    public var stroke: LookColour
    public var strokeWidth: Double
}

/// Items in rows that wrap to the next line when they do not fit.
public struct WrapRows: Codable, Sendable, Equatable {
    public var horizontalSpacing: Double
    public var verticalSpacing: Double
    /// true: the layout reports the width it was offered; false: only the width its lines use.
    public var fillsProposal: Bool
    /// true: a gap follows every child on a line, even a zero-width one; false: a gap only follows a line that already has width.
    public var gapAfterEmpty: Bool
    /// How far past the edge a child may end and still stay on its line when it is placed.
    public var placementTolerance: Double
}

/// The grip of dots that moves a floating panel. Dots in `rows` by `columns`.
public struct DragGripRows: Codable, Sendable, Equatable {
    public var width: Double
    public var height: Double
    public var rows: Int
    public var columns: Int
    public var dotSize: Double
    public var dotSpacing: Double
    public var dot: LookColour
    /// Opacity while dragging, while shown, and while hidden.
    public var opacity: DragGripOpacity
    public var minimumDistance: Double
    /// Motion of the change between shown and hidden.
    public var visibilityMotion: AnimationLook
}

public struct DragGripOpacity: Codable, Sendable, Equatable {
    public var dragging: Double
    public var visible: Double
    public var hidden: Double
}

/// A small ring that drains as `progress` goes from 1 to 0, with an optional label in its middle.
public struct ProgressRingRows: Codable, Sendable, Equatable {
    public var diameter: Double
    public var lineWidth: Double
    /// Space between the ring's stroke and the edge of its box.
    public var inset: Double
    public var track: LookColour
    public var labelFontSize: Double
    public var labelFontWeight: String
    public var label: LookColour
}
