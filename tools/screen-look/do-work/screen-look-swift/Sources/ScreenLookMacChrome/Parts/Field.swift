import SwiftUI

/// The field family's numbers and colours: the text field, search field and number field. Row path: `field`
/// (`field.text`, `field.search`, `field.number`). The base rows hold the common values; an app's folder overrides what differs.
public struct FieldLook: LookRows {
    public static var key: String { "field" }
    public var text: FieldTextRows
    public var search: FieldSearchRows
    public var number: FieldNumberRows
}

/// A font: its size, weight, and whether its digits are monospaced (`.monospacedDigit()`, the same style as the system's monospaced label).
public struct FieldFontLook: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var monospacedDigits: Bool

    public var font: Font {
        let base = Font.system(size: CGFloat(size), weight: weight.value)
        return monospacedDigits ? base.monospacedDigit() : base
    }
}

/// A run of text: its font and colour.
public struct FieldLabelLook: Codable, Sendable, Equatable {
    public var font: FieldFontLook
    public var colour: LookColour
}

/// A symbol that is always the same, with its size, weight and colour.
public struct FieldSymbolLook: Codable, Sendable, Equatable {
    public var symbol: String
    public var size: Double
    public var weight: PartTextWeight
    public var colour: LookColour

    public var font: Font { .system(size: CGFloat(size), weight: weight.value) }
}

/// A symbol the caller names, with its size, weight and colour.
public struct FieldIconLook: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var colour: LookColour

    public var font: Font { .system(size: CGFloat(size), weight: weight.value) }
}

/// A thin rule (a separator): its colour, width and height.
public struct FieldRuleLook: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var width: Double
    public var height: Double
}

/// The text field's numbers. Row path: `field.text`. A call passes a size, height, radius or padding only where it differs.
public struct FieldTextRows: Codable, Sendable, Equatable {
    public var height: Double
    public var cornerRadius: Double
    public var horizontalPadding: Double
    /// The text when the call does not ask for monospaced text. A call may pass its own size.
    public var font: FieldFontLook
    /// The text when the call asks for monospaced text.
    public var monospaced: FieldFontLook
    public var textColour: LookColour
    /// The still picture's text when the field is empty (the prompt).
    public var placeholderColour: LookColour
    /// The fill: one colour, or rest and hover. Hover is only used where the rows name one.
    public var fill: Stated<LookColour>
    /// The border drawn inside the field, or null for none.
    public var stroke: LookColour?
    public var strokeWidth: Double
    /// The motion of the hover change, or null for none.
    public var hoverMotion: AnimationLook?
}

/// The search field's numbers. Row path: `field.search`.
public struct FieldSearchRows: Codable, Sendable, Equatable {
    public var height: Double
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var spacing: Double
    public var icon: FieldSymbolLook
    public var font: FieldFontLook
    public var textColour: LookColour
    public var placeholderColour: LookColour
    public var fill: LookColour
    public var stroke: LookColour?
    public var strokeWidth: Double
    public var clear: FieldClearRows
}

/// The search field's clear button: what it says, its symbol and tint. The button itself is `IconButton`. Row path: `field.search.clear`.
public struct FieldClearRows: Codable, Sendable, Equatable {
    /// What a screen reader says for the button.
    public var label: String
    public var symbol: String
    public var colour: LookColour
}

/// The number field's numbers. Row path: `field.number`.
public struct FieldNumberRows: Codable, Sendable, Equatable {
    public var height: Double
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var spacing: Double
    public var fieldWidth: Double
    public var font: FieldFontLook
    public var textColour: LookColour
    public var prefix: FieldLabelLook
    public var suffix: FieldLabelLook
    public var separator: FieldRuleLook
    public var fill: LookColour
    public var stroke: LookColour
    public var strokeWidth: Double
    public var disabledOpacity: Double
}

public extension MacLook {
    /// The animation of a motion row, for `.animation(_:value:)`; nil when the row has none. Reduce Motion makes it a short fade.
    func partAnimation(_ motion: AnimationLook?, reduceMotion: Bool) -> Animation? {
        motion?.animation(reduceMotion: reduceMotion, reducedSeconds: rows(MotionRows.self).reducedSeconds)
    }
}
