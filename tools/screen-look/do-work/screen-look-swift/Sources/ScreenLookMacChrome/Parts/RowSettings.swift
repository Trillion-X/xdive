import SwiftUI

/// One line of text: its size, weight and colour. Used by every family that shows words.
public struct PartTextLook: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: PartTextWeight
    public var colour: LookColour

    public init(size: Double, weight: PartTextWeight, colour: LookColour) {
        self.size = size
        self.weight = weight
        self.colour = colour
    }
}

/// The hover well a row draws behind itself. Row path: `hoverWell` (null for none).
public struct HoverWellLook: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var cornerRadius: Double
    public var motion: AnimationLook

    public init(colour: LookColour, cornerRadius: Double, motion: AnimationLook) {
        self.colour = colour
        self.cornerRadius = cornerRadius
        self.motion = motion
    }
}

/// The settings row's numbers. Rows: `read-data/mac-look/row.json`, with an app's own differences in its folder.
public struct RowLook: LookRows {
    public static var key: String { "row" }

    public var title: PartTextLook
    public var subtitle: PartTextLook
    /// Space between the title line and the subtitle.
    public var titleGap: Double
    /// Space between the title and its help button.
    public var helpGap: Double
    /// Space between the text and the control at the end, and the least space it keeps.
    public var trailingGap: Double
    public var horizontalPadding: Double
    public var verticalPadding: Double
    public var minHeight: Double
    /// The well a switch row draws on hover. Null: a switch row never changes on hover.
    public var hoverWell: HoverWellLook?
    /// True: the switch presses like a button (scales and dims). False: it only toggles.
    public var switchPressFeedback: Bool
    /// What a switch says to a screen reader as its value.
    public var onWord: String
    public var offWord: String

    public init(
        title: PartTextLook, subtitle: PartTextLook, titleGap: Double, helpGap: Double, trailingGap: Double,
        horizontalPadding: Double, verticalPadding: Double, minHeight: Double,
        hoverWell: HoverWellLook?, switchPressFeedback: Bool, onWord: String, offWord: String
    ) {
        self.onWord = onWord
        self.offWord = offWord
        self.title = title
        self.subtitle = subtitle
        self.titleGap = titleGap
        self.helpGap = helpGap
        self.trailingGap = trailingGap
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.minHeight = minHeight
        self.hoverWell = hoverWell
        self.switchPressFeedback = switchPressFeedback
    }
}

/// A settings row: a title with an optional second line and an optional help button, and any control at the end.
/// It has no hover of its own. The switch row adds the hover and the press.
public struct MacSettingsRow<Trailing: View>: View {
    public var title: String
    public var subtitle: String?
    /// Nil uses the row's subtitle colour.
    public var subtitleColour: Color?
    /// The help button, as the app draws it. Nil for no help.
    public var help: AnyView?
    /// What stands before the words, such as a face. Nil for nothing.
    public var leading: AnyView?
    @ViewBuilder public var trailing: () -> Trailing

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(
        title: String,
        subtitle: String? = nil,
        subtitleColour: Color? = nil,
        help: AnyView? = nil,
        leading: AnyView? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColour = subtitleColour
        self.help = help
        self.leading = leading
        self.trailing = trailing
    }

    public var body: some View {
        let rows = look.rows(RowLook.self)
        HStack(alignment: .center, spacing: CGFloat(rows.trailingGap)) {
            leading
            VStack(alignment: .leading, spacing: CGFloat(rows.titleGap)) {
                HStack(spacing: CGFloat(rows.helpGap)) {
                    Text(title)
                        .font(.system(size: CGFloat(rows.title.size), weight: rows.title.weight.value))
                        .foregroundStyle(look.colour(rows.title.colour, scheme: scheme))
                        .lineLimit(1)
                    if let help {
                        help
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: CGFloat(rows.subtitle.size), weight: rows.subtitle.weight.value))
                        .foregroundStyle(subtitleColour ?? look.colour(rows.subtitle.colour, scheme: scheme))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: CGFloat(rows.trailingGap))
            trailing()
        }
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .padding(.vertical, CGFloat(rows.verticalPadding))
        .frame(minHeight: rows.minHeight > 0 ? CGFloat(rows.minHeight) : nil)
    }
}
