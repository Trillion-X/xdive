import SwiftUI

/// A text style in the tooltip. Row path: `tooltip.title`, `tooltip.body`. A nil `lineLimit` lets the words run on.
public struct TooltipTextRows: Codable, Sendable, Equatable {
    public var fontSize: Double
    public var fontWeight: String
    public var ink: LookColour
    public var lineLimit: Int?
}

/// The keyboard shortcut inside a tooltip, drawn like a small key. A border width of 0 draws no border.
public struct TooltipShortcutRows: Codable, Sendable, Equatable {
    public var fontSize: Double
    public var fontWeight: String
    public var horizontalPadding: Double
    public var verticalPadding: Double
    public var cornerRadius: Double
    public var fill: LookColour
    public var border: LookColour
    public var borderWidth: Double
    public var ink: LookColour
}

/// One shadow: its colour, blur radius and downward offset.
public struct TooltipShadowRows: Codable, Sendable, Equatable {
    public var color: LookColour
    public var radius: Double
    public var y: Double
}

/// Where the card sits relative to its trigger, and the room the shadow needs around it.
/// The pointer values are the area a pointer cursor covers, relative to its hotspot, and the room kept from it.
public struct TooltipPlacementRows: Codable, Sendable, Equatable {
    public var offset: Double
    public var collisionPadding: Double
    public var shadowHorizontal: Double
    public var shadowTop: Double
    public var shadowBottom: Double
    public var pointerX: Double
    public var pointerY: Double
    public var pointerWidth: Double
    public var pointerHeight: Double
    public var pointerSideGap: Double
    public var pointerClearance: Double
}

/// The hairline across the top edge of a flat card.
public struct TooltipHighlightRows: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var height: Double
    public var inset: Double
}

/// A pointer on one edge of a glass card, and the rules for where the card goes when it has one.
/// `near…` is the smaller corner and arrow used when the arrow sits too close to a corner to keep its full shape.
public struct TooltipArrowRows: Codable, Sendable, Equatable {
    public var height: Double
    public var width: Double
    public var apexRadius: Double
    public var baseFilletRadius: Double
    public var nearEdgeCornerRadius: Double
    public var nearEdgeWidth: Double
    public var nearEdgeFillet: Double
    /// Space between the card and the control it points at.
    public var gap: Double
    /// Room kept from the screen edge when the card goes beside the control, and above it.
    public var sideMargin: Double
    public var aboveMargin: Double
    /// Room kept from the screen edge when the card is clamped.
    public var clampMargin: Double
}

/// One stop of a gradient: where it is (0 top or start, 1 bottom or end) and its colour.
public struct TooltipStopRows: Codable, Sendable, Equatable {
    public var location: Double
    public var colour: LookColour
}

/// The glass face: a wash from the top, a prismatic light, a rim that catches the light and a border.
/// `wash` holds three colours, top to bottom, evenly spaced.
public struct TooltipBubbleRows: Codable, Sendable, Equatable {
    public var wash: [LookColour]
    public var prismBoost: Double
    public var prismHeight: Double
    public var rim: [TooltipStopRows]
    public var rimWidth: Double
    public var borderColour: LookColour
    public var borderWidth: Double
}

/// The tooltip's card, words, delays, widths and motion. Row path: `tooltip`.
/// A card with `arrow` and `bubble` is a glass bubble with a pointer; without them it is a flat card.
public struct TooltipLook: LookRows {
    public static var key: String { "tooltip" }

    /// Hover time before the first tooltip shows.
    public var initialDelayMs: Int
    /// After a tooltip closes, the next one opens at once within this time.
    public var warmWindowMs: Int
    /// Time after the pointer leaves before the card starts to close. Zero closes at once.
    public var hideDelayMs: Int
    /// Time after the card starts to close before its panel is taken away. Zero takes it away at once.
    public var removeAfterMs: Int
    /// True when the card grows and shrinks from its centre; false when it grows from the edge it opens on.
    public var startsFromCentre: Bool
    /// The panel's window level, above the pop-up menu level by this much.
    public var windowLevelOffset: Int
    /// True when the panel takes the window sharing of the control it belongs to; false when it is read-only.
    public var followsWindowSharing: Bool
    public var maxWidth: Double
    /// A card with no picture has this width when set; nil sizes it to its words.
    public var fixedWidth: Double?
    /// A card with a picture has this width when set; nil sizes it to its picture and words.
    public var fixedWidthWithPicture: Double?
    public var title: TooltipTextRows
    public var body: TooltipTextRows
    public var lineSpacing: Double
    public var horizontalPadding: Double
    public var verticalPadding: Double
    /// Space between the picture and the words, and between the words in a column.
    public var gap: Double
    /// Space between the title (or the words) and the shortcut key beside it.
    public var keySpacing: Double
    public var cornerRadius: Double
    public var surface: LookColour
    public var border: LookColour
    public var borderWidth: Double
    /// A hairline across the top edge that catches the light. Nil draws none.
    public var topHighlight: TooltipHighlightRows?
    public var shadowNear: TooltipShadowRows
    public var shadowFar: TooltipShadowRows
    public var shortcut: TooltipShortcutRows
    public var arrow: TooltipArrowRows?
    public var bubble: TooltipBubbleRows?
    public var placement: TooltipPlacementRows
    /// Scale the card starts from before it opens, and the distance it starts from.
    public var startScale: Double
    public var startOffset: Double
    /// Cubic curve (x1, y1, x2, y2) and seconds of the opening and closing motion.
    public var enterCurve: [Double]
    public var enterSeconds: Double
    public var exitCurve: [Double]
    public var exitSeconds: Double
}

/// What a tooltip says. `title`, `shortcut` and `picture` are optional.
/// The controller sets `width`, `height`, `arrowEdge` and `arrowOffset` from the measured card and the placement.
public struct TooltipContent: Equatable {
    public var text: String
    public var title: String?
    public var shortcut: String?
    public var width: CGFloat?
    public var height: CGFloat?
    /// The edge the arrow sits on, when the card has one. The offset runs along that edge from its start.
    public var arrowEdge: Edge?
    public var arrowOffset: CGFloat?
    public var picture: AnyView?

    public init(
        text: String,
        title: String? = nil,
        shortcut: String? = nil,
        width: CGFloat? = nil,
        height: CGFloat? = nil,
        arrowEdge: Edge? = nil,
        arrowOffset: CGFloat? = nil,
        picture: AnyView? = nil
    ) {
        self.text = text
        self.title = title
        self.shortcut = shortcut
        self.width = width
        self.height = height
        self.arrowEdge = arrowEdge
        self.arrowOffset = arrowOffset
        self.picture = picture
    }

    public static func == (lhs: TooltipContent, rhs: TooltipContent) -> Bool {
        lhs.text == rhs.text && lhs.title == rhs.title && lhs.shortcut == rhs.shortcut && lhs.width == rhs.width
            && lhs.height == rhs.height && lhs.arrowEdge == rhs.arrowEdge && lhs.arrowOffset == rhs.arrowOffset
    }
}

/// The tooltip card itself: an optional picture, an optional title with the shortcut key on its line, the words,
/// and, without a title, the shortcut key beside the words. Flat or glass, with or without an arrow, by its rows.
public struct TooltipCard: View {
    public let content: TooltipContent

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ content: TooltipContent) {
        self.content = content
    }

    public var body: some View {
        let rows = look.rows(TooltipLook.self)
        let edge = rows.arrow == nil ? nil : content.arrowEdge
        let arrowHeight = CGFloat(rows.arrow?.height ?? 0)
        let inset = EdgeInsets(
            top: CGFloat(rows.verticalPadding) + (edge == .top ? arrowHeight : 0),
            leading: CGFloat(rows.horizontalPadding) + (edge == .leading ? arrowHeight : 0),
            bottom: CGFloat(rows.verticalPadding) + (edge == .bottom ? arrowHeight : 0),
            trailing: CGFloat(rows.horizontalPadding) + (edge == .trailing ? arrowHeight : 0)
        )
        let wordsWidth = content.width.map { $0 - inset.leading - inset.trailing }

        let words = VStack(alignment: .leading, spacing: CGFloat(rows.gap)) {
            if let picture = content.picture {
                picture
            }
            if let title = content.title {
                HStack(alignment: .center, spacing: CGFloat(rows.keySpacing)) {
                    textLine(title, rows.title)
                    Spacer(minLength: 4)
                    if let shortcut = content.shortcut {
                        shortcutKey(shortcut, rows.shortcut)
                    }
                }
                textLine(content.text, rows.body, spacing: rows.lineSpacing, width: wordsWidth)
            } else {
                HStack(alignment: .center, spacing: CGFloat(rows.keySpacing)) {
                    textLine(content.text, rows.body, spacing: rows.lineSpacing, width: wordsWidth)
                    if let shortcut = content.shortcut {
                        shortcutKey(shortcut, rows.shortcut)
                    }
                }
            }
        }
        .padding(inset)
        .frame(width: content.width, alignment: .leading)
        .fixedSize(horizontal: content.width == nil, vertical: true)

        Group {
            if let bubble = rows.bubble {
                glass(words, rows: rows, bubble: bubble, edge: edge, arrowHeight: arrowHeight)
            } else {
                flat(words, rows: rows)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func flat<Words: View>(_ words: Words, rows: TooltipLook) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        return words
            .background {
                ZStack(alignment: .top) {
                    shape.fill(look.colour(rows.surface, scheme: scheme))
                    if let highlight = rows.topHighlight {
                        LinearGradient(
                            colors: [.clear, look.colour(highlight.colour, scheme: scheme), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(height: CGFloat(highlight.height))
                        .padding(.horizontal, CGFloat(highlight.inset))
                        .allowsHitTesting(false)
                    }
                }
                .clipShape(shape)
            }
            .overlay(shape.strokeBorder(look.colour(rows.border, scheme: scheme), lineWidth: CGFloat(rows.borderWidth)))
            .shadow(
                color: look.colour(rows.shadowNear.color, scheme: scheme),
                radius: CGFloat(rows.shadowNear.radius), y: CGFloat(rows.shadowNear.y)
            )
            .shadow(
                color: look.colour(rows.shadowFar.color, scheme: scheme),
                radius: CGFloat(rows.shadowFar.radius), y: CGFloat(rows.shadowFar.y)
            )
    }

    private func glass<Words: View>(_ words: Words, rows: TooltipLook, bubble: TooltipBubbleRows, edge: Edge?, arrowHeight: CGFloat) -> some View {
        let shape = bubbleShape(rows: rows, edge: edge, arrowHeight: arrowHeight)
        let rim = LinearGradient(
            stops: bubble.rim.map { .init(color: look.colour($0.colour, scheme: scheme), location: CGFloat($0.location)) },
            startPoint: .top,
            endPoint: .bottom
        )
        return words
            .background {
                GeometryReader { geometry in
                    ZStack(alignment: .top) {
                        shape.fill(look.colour(rows.surface, scheme: scheme))
                        LinearGradient(
                            colors: bubble.wash.map { look.colour($0, scheme: scheme) },
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        PrismaticLiquidGlassHorizon(
                            width: max(120, geometry.size.width),
                            boost: bubble.prismBoost,
                            height: min(CGFloat(bubble.prismHeight), geometry.size.height)
                        )
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipShape(shape)
                }
            }
            .overlay(
                shape
                    .inset(by: CGFloat(bubble.rimWidth))
                    .strokeBorder(rim, lineWidth: CGFloat(bubble.rimWidth))
                    .allowsHitTesting(false)
            )
            .overlay(
                shape
                    .strokeBorder(look.colour(bubble.borderColour, scheme: scheme), lineWidth: CGFloat(bubble.borderWidth))
                    .allowsHitTesting(false)
            )
            .compositingGroup()
            .shadow(
                color: look.colour(rows.shadowNear.color, scheme: scheme),
                radius: CGFloat(rows.shadowNear.radius), y: CGFloat(rows.shadowNear.y)
            )
            .shadow(
                color: look.colour(rows.shadowFar.color, scheme: scheme),
                radius: CGFloat(rows.shadowFar.radius), y: CGFloat(rows.shadowFar.y)
            )
            .contentShape(shape)
    }

    /// The bubble's corner and arrow. Near a corner the arrow is drawn smaller, so it stays centred under its control.
    private func bubbleShape(rows: TooltipLook, edge: Edge?, arrowHeight: CGFloat) -> PopoverBubbleShape {
        guard let arrow = rows.arrow else {
            return PopoverBubbleShape(cornerRadius: CGFloat(rows.cornerRadius), arrowHeight: 0)
        }
        var cornerRadius = CGFloat(rows.cornerRadius)
        var arrowWidth = CGFloat(arrow.width)
        var fillet = CGFloat(arrow.baseFilletRadius)
        let span: CGFloat? = (edge == .leading || edge == .trailing) ? content.height : content.width
        if edge != nil, let offset = content.arrowOffset, let span, span > 40 {
            let edgeDistance = min(offset, span - offset)
            let needed = cornerRadius + arrowWidth / 2 + fillet
            if edgeDistance < needed {
                cornerRadius = CGFloat(arrow.nearEdgeCornerRadius)
                arrowWidth = CGFloat(arrow.nearEdgeWidth)
                fillet = CGFloat(arrow.nearEdgeFillet)
            }
        }
        return PopoverBubbleShape(
            cornerRadius: cornerRadius,
            arrowWidth: arrowWidth,
            arrowHeight: edge == nil ? 0 : arrowHeight,
            arrowOffsetX: content.arrowOffset,
            apexRadius: CGFloat(arrow.apexRadius),
            baseFilletRadius: fillet,
            arrowEdge: edge ?? .top
        )
    }

    private func textLine(_ string: String, _ style: TooltipTextRows, spacing: Double = 0, width: CGFloat? = nil) -> some View {
        Text(string)
            .font(.system(size: CGFloat(style.fontSize), weight: .named(style.fontWeight)))
            .foregroundStyle(look.colour(style.ink, scheme: scheme))
            .lineSpacing(CGFloat(spacing))
            .lineLimit(style.lineLimit)
            .multilineTextAlignment(.leading)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func shortcutKey(_ text: String, _ style: TooltipShortcutRows) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(style.cornerRadius), style: .continuous)
        let key = Text(text)
            .font(.system(size: CGFloat(style.fontSize), weight: .named(style.fontWeight)).monospaced())
            .foregroundStyle(look.colour(style.ink, scheme: scheme))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, CGFloat(style.horizontalPadding))
            .padding(.vertical, CGFloat(style.verticalPadding))
            .background(shape.fill(look.colour(style.fill, scheme: scheme)))
        return Group {
            if style.borderWidth > 0 {
                key.overlay(shape.strokeBorder(look.colour(style.border, scheme: scheme), lineWidth: CGFloat(style.borderWidth)))
            } else {
                key
            }
        }
    }
}
