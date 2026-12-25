import SwiftUI

/// Colours of a chip in its on and off states.
public struct ChipOnOff: Codable, Sendable, Equatable {
    public var on: LookColour
    public var off: LookColour
}

/// The toggle chip: a label with a check mark while it is on. Row path: `chip.toggle`.
public struct ChipToggleRows: Codable, Sendable, Equatable {
    public var height: Double
    public var horizontalPadding: Double
    public var gap: Double
    public var cornerRadius: Double
    public var fontSize: Double
    public var onWeight: String
    public var offWeight: String
    public var checkSize: Double
    public var checkWeight: String
    public var fill: ChipOnOff
    public var stroke: ChipOnOff
    public var strokeWidth: Double
    public var ink: ChipOnOff
}

/// The filter chip: one of several choices, raised when chosen, with a hover well. Row path: `chip.filter`.
public struct ChipFilterRows: Codable, Sendable, Equatable {
    public var height: Double
    public var horizontalPadding: Double
    public var cornerRadius: Double
    public var fontSize: Double
    public var chosenWeight: String
    public var otherWeight: String
    public var hoverFill: LookColour
    /// The words colour: on when chosen, off otherwise.
    public var ink: ChipOnOff
    /// Scale while hovered and while pressed. Both are off under Reduce Motion or when a motion is 1.
    public var hoverScale: Double
    public var pressScale: Double
    public var hoverMotion: AnimationLook
    public var pressMotion: AnimationLook
    /// Opacity while the chip is disabled.
    public var disabledOpacity: Double
}

/// Both chip looks. Row path: `chip`.
public struct ChipLook: LookRows {
    public static var key: String { "chip" }

    public var toggle: ChipToggleRows
    public var filter: ChipFilterRows
}
