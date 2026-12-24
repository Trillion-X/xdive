import SwiftUI

/// The numbers and words of one pop-up message card and its stack. Rows: `read-data/mac-look/message-card.json`.
public struct MessageCardLook: LookRows {
    public static var key: String { "message-card" }

    public var width: Double
    public var cornerRadius: Double
    public var padding: CardPadding
    public var accent: CardAccent
    public var surface: CardSurface
    /// Drawn in order, under the card. A look sets its own list.
    public var shadows: [CardShadow]
    /// The shadows of a card folded behind the front one are drawn at this share of their strength.
    public var backCardShadowFactor: Double
    /// Space between the rows of one card: its header, its title line, its words, its buttons.
    public var gap: Double
    /// Space between the name in the header and whatever the app puts after it.
    public var nameSpacing: Double
    public var peek: CardPeek
    public var stackSpacing: Double
    public var stackMotion: AnimationLook
    /// The fade of the text of a card folded behind the front one.
    public var foldMotion: AnimationLook
    public var enter: CardEnter
    public var swipe: CardSwipe
    /// The name or title in the card's header.
    public var header: PartTextLook
    /// The line under the header (the notice's title).
    public var titleLine: PartTextLook
    /// The words of the notice.
    public var body: PartTextLook
    public var bodyLines: CardBodyLines
    /// Chips and the repeat count: text, corner and fill opacity of the tone colour.
    public var chip: CardChip
    public var picture: CardPicture
    public var button: CardButton
    public var iconButton: CardIconButton
    public var reply: CardReply
    public var ring: CardRing
    public var compact: CardCompact
    public var words: CardWords

    public init(
        width: Double, cornerRadius: Double, padding: CardPadding, accent: CardAccent, surface: CardSurface,
        shadows: [CardShadow], backCardShadowFactor: Double, gap: Double, nameSpacing: Double, peek: CardPeek, stackSpacing: Double,
        stackMotion: AnimationLook, foldMotion: AnimationLook, enter: CardEnter, swipe: CardSwipe, header: PartTextLook,
        titleLine: PartTextLook, body: PartTextLook, bodyLines: CardBodyLines, chip: CardChip,
        picture: CardPicture, button: CardButton, iconButton: CardIconButton, reply: CardReply,
        ring: CardRing, compact: CardCompact, words: CardWords
    ) {
        self.compact = compact
        self.nameSpacing = nameSpacing
        self.foldMotion = foldMotion
        self.width = width
        self.cornerRadius = cornerRadius
        self.padding = padding
        self.accent = accent
        self.surface = surface
        self.shadows = shadows
        self.backCardShadowFactor = backCardShadowFactor
        self.gap = gap
        self.peek = peek
        self.stackSpacing = stackSpacing
        self.stackMotion = stackMotion
        self.enter = enter
        self.swipe = swipe
        self.header = header
        self.titleLine = titleLine
        self.body = body
        self.bodyLines = bodyLines
        self.chip = chip
        self.picture = picture
        self.button = button
        self.iconButton = iconButton
        self.reply = reply
        self.ring = ring
        self.words = words
    }
}

public struct CardPadding: Codable, Sendable, Equatable {
    public var leading: Double
    public var trailing: Double
    public var vertical: Double
}

/// The strip at the leading edge that shows a notice's tone. A width of 0 draws none.
public struct CardAccent: Codable, Sendable, Equatable {
    public var width: Double
    public var leading: Double
    public var vertical: Double
    /// Tone word (info, good, bad, attention, quiet) to colour. Unknown tones use `info`.
    public var tones: [String: LookColour]
}

public struct CardSurface: Codable, Sendable, Equatable {
    /// The fill under the card, drawn at `glassOpacity`.
    public var glass: LookColour
    public var glassOpacity: Double
    /// A light sheen that fades from the top edge down to the middle.
    public var sheen: LookColour
    /// True: the system's thin material is drawn under the fill.
    public var material: Bool
    /// True: the shadows fall from the background only (the voice toast). False: from the whole card, its words included (the livestream).
    public var shadowsOnBackground: Bool
    /// True: the fills are clipped to the card's rounded shape (the livestream). False: they are drawn as they are (the voice toast).
    public var clipsFill: Bool
}

public struct CardShadow: Codable, Sendable, Equatable {
    public var radius: Double
    public var y: Double
    public var colour: LookColour
}

public struct CardPeek: Codable, Sendable, Equatable {
    /// How many notices are shown on the stack before the rest are only counted.
    public var maxVisible: Int
    /// Distance each older card sits behind the one in front.
    public var offset: Double
    public var scaleStep: Double
    public var minScale: Double
    /// Opacity of the front card, then the next, then the rest (the last value repeats).
    public var opacities: [Double]
}

public struct CardEnter: Codable, Sendable, Equatable {
    /// Where a new card starts, sideways, in points, before it slides into its place.
    public var offsetX: Double
    public var scale: Double
    public var motion: AnimationLook
}

public struct CardSwipe: Codable, Sendable, Equatable {
    /// False: the card does not dismiss by swiping.
    public var enabled: Bool
    public var minimumDistance: Double
    /// A swipe counts as sideways when its width is this many times its height.
    public var axisRatio: Double
    /// Share of the card's width that a swipe must pass to dismiss, up to `commitCap` points.
    public var commitFraction: Double
    public var commitCap: Double
    /// A flick that would carry the card this far dismisses it, even if it did not pass the commit point.
    public var projectedCommit: Double
    public var exitExtra: Double
    public var exitSeconds: Double
    public var exitMotion: AnimationLook
    /// The rubber band against the swipe: at most `rubberCap` points, with a softness of `rubberScale`.
    public var rubberCap: Double
    public var rubberScale: Double
    public var springBack: AnimationLook
    /// The card starts to fade after this many points of travel, and is at `fadeFloor` after `fadeTravel`.
    public var fadeStart: Double
    public var fadeTravel: Double
    public var fadeFloor: Double
}

public struct CardBodyLines: Codable, Sendable, Equatable {
    public var collapsed: Int
    public var expanded: Int
}

public struct CardChip: Codable, Sendable, Equatable {
    public var text: PartTextLook
    public var height: Double
    public var horizontalPadding: Double
    public var cornerRadius: Double
    /// The chip's fill is its tone colour at this opacity.
    public var fillOpacity: Double
}

/// The round picture of a notice's face. A notice without a picture shows none; the app adds its own mark in the slots.
public struct CardPicture: Codable, Sendable, Equatable {
    public var size: Double
}

public struct CardButtonInk: Codable, Sendable, Equatable {
    public var primary: LookColour
    public var secondary: LookColour
    public var danger: LookColour
}

public struct CardButton: Codable, Sendable, Equatable {
    public var height: Double
    public var horizontalPadding: Double
    public var cornerRadius: Double
    /// Space between the buttons of one action row.
    public var spacing: Double
    /// Space above the action row.
    public var topInset: Double
    public var label: PartTextLook
    public var ink: CardButtonInk
}

public struct CardIconButton: Codable, Sendable, Equatable {
    public var size: Double
    public var symbolSize: Double
    public var symbolWeight: PartTextWeight
    public var cornerRadius: Double
    public var rest: LookColour
    public var hover: LookColour
    public var ink: LookColour
    public var inkHover: LookColour
    public var danger: LookColour
}

public struct CardReply: Codable, Sendable, Equatable {
    /// The box the notice's words are typed in.
    public var wellCornerRadius: Double
    public var wellFill: LookColour
    public var wellPadding: Double
    public var wellSpacing: Double
    /// Space between the field and its send button.
    public var fieldSpacing: Double
    public var fieldHeight: Double
    public var fieldCornerRadius: Double
    public var fieldFill: LookColour
    public var fieldPadding: Double
    public var text: PartTextLook
    public var placeholder: PartTextLook
    /// The name in the box's top line, beside the hint.
    public var name: PartTextLook
    /// The hint at the top right of the box: how to cancel.
    public var hint: PartTextLook
    public var statusHeight: Double
    /// The sending line: a spinner, then its words.
    public var sending: CardStatusRow
    /// The sent line: a tick, then its words.
    public var sent: CardStatusRow
    /// The failed line: a warning, its message, then a retry and a cancel.
    public var failed: CardStatusRow
    public var sentFill: LookColour
    public var failedFill: LookColour
    /// Wait this long after the box opens before it takes the keyboard, so the panel has become key first.
    public var focusDelaySeconds: Double
    /// True: the box fades in while it moves down from the action row. False: it appears.
    public var fadesIn: Bool
}

/// One line of the reply box's status: the space in it, its side padding, an optional symbol, and its words.
public struct CardStatusRow: Codable, Sendable, Equatable {
    public var spacing: Double
    public var padding: Double
    /// An SF Symbol drawn before the words, in the words' colour.
    public var symbol: String?
    public var symbolSize: Double
    public var text: PartTextLook
}

/// A timed notice with an action (an undo): its ring, its title and detail, and its buttons on one line.
public struct CardCompact: Codable, Sendable, Equatable {
    public var spacing: Double
    /// Space between the title and the detail under it.
    public var gap: Double
    public var buttonSpacing: Double
    public var title: PartTextLook
    public var detail: PartTextLook
}

public struct CardRing: Codable, Sendable, Equatable {
    public var size: Double
    /// The circle's distance in from the edge of the ring's frame.
    public var inset: Double
    public var lineWidth: Double
    public var track: LookColour
    public var tint: LookColour
    public var number: PartTextLook
}

/// Every word the card shows that the app did not put in a notice. Words are rows, so each app says its own.
public struct CardWords: Codable, Sendable, Equatable {
    public var dismiss: String
    /// The dismiss button of a timed row (an undo), which the apps word differently from a card's.
    public var dismissTimed: String
    /// The mark in front of a repeat count, such as "×3".
    public var repeatMark: String
    public var send: String
    public var retry: String
    public var cancelReply: String
    public var escapeHint: String
    public var sending: String
    public var sent: String
}
