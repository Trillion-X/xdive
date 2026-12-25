import SwiftUI

/// One size of the icon button. Row path: `icon-button.sizes.regular` or `icon-button.sizes.compact`.
public struct IconButtonSize: Codable, Sendable, Equatable {
    public var height: Double
    public var minWidth: Double
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var gap: Double
    public var fontSize: Double
    public var fontWeight: String
    public var iconSize: Double
    public var iconWeight: String
}

/// The icon button's sizes and colours. Row path: `icon-button`.
public struct IconButtonLook: LookRows {
    public static var key: String { "icon-button" }

    public var sizes: IconButtonSizes
    /// Opacity while disabled. 1 means a disabled button is not dimmed.
    public var disabledOpacity: Double
    /// Scale while hovered. Nil means no hover lift.
    public var hoverScale: Double?
    /// Whether symbols move: on pointer entry, on a press and on news, as `icon-motion` says.
    public var symbolsMove: Bool
    public var hoverMotion: AnimationLook
    public var shortcutFontSize: Double
    /// The chevron of a button that opens a menu.
    public var chevronSize: Double
    public var chevronWeight: String
    public var ink: IconButtonInk
    public var well: IconButtonWell
}

public struct IconButtonSizes: Codable, Sendable, Equatable {
    public var regular: IconButtonSize
    public var compact: IconButtonSize
    public var small: IconButtonSize
    public var large: IconButtonSize
    public var big: IconButtonSize
}

public struct IconButtonInk: Codable, Sendable, Equatable {
    public var rest: LookColour
    public var hover: LookColour
    /// Text on the primary face.
    public var primary: LookColour
    /// A button that takes something away, its words and its symbol.
    public var destructive: LookColour
    public var shortcut: LookColour
}

public struct IconButtonWell: Codable, Sendable, Equatable {
    public var rest: LookColour
    /// Behind a symbol without words: nothing, until the pointer comes.
    public var alone: LookColour
    public var hover: LookColour
    public var destructive: LookColour
    public var destructiveHover: LookColour
}

/// One button that holds a symbol, words or both. Its spoken name is always given; `title` is the visible words.
/// `variant` picks the face, `size` the row size. `isActive`, `isOpen` and `isBusy` are its states.
public struct IconButton: View {
    public enum Variant: Sendable {
        /// The one main action of a surface.
        case primary
        /// A standalone action in a sheet, a form or a settings pane (raised).
        case secondary
        /// Toolbars, rows and close buttons: flat, raised only while on or open.
        case subtle
        /// Takes something away: flat and quietly red, so it never stands out more than the answer beside it.
        case destructive
    }

    public enum Size: Sendable {
        case regular
        case compact
        /// 20 points square, for a button in a dense row.
        case small
        /// 24 points square, the largest of the icon-only buttons.
        case large
        /// The answers of a big question.
        case big
    }

    public var name: String
    public var symbol: String?
    public var title: String?
    public var shortcut: String?
    public var variant: Variant
    public var size: Size
    public var isActive: Bool
    public var isOpen: Bool
    public var opensMenu: Bool
    public var isBusy: Bool
    public var tint: Color?
    /// The symbol colour while hovered. Nil keeps `tint`.
    public var hoverTint: Color?
    public var fillsWidth: Bool
    public var truncates: Bool
    public var tooltip: String?
    public var tooltipShortcut: String?
    public var tooltipPicture: AnyView?
    /// Native help text shown by the system on hover. Nil for none.
    public var help: String?
    /// Something it counts, such as unread notices: the symbol moves as if pressed each time this grows.
    public var news: Int
    /// The symbol's point size. Nil uses the size's row.
    public var iconSize: Double?
    /// The minimum width. Nil uses the size's row.
    public var minWidth: Double?
    /// The corner radius, for a button that sits in the corner of a rounded box. Nil uses the size's row.
    public var cornerRadius: Double?
    public let action: () -> Void

    @State private var hovered = false
    @State private var presses = 0
    @Environment(\.isEnabled) private var isEnabled

    /// - Parameters:
    ///   - name: What a screen reader says. Always given.
    ///   - title: Words shown beside the symbol. Empty counts as none.
    ///   - isActive: The thing it controls is on or chosen.
    ///   - isOpen: The panel or menu it opens is showing.
    ///   - opensMenu: Draws the trailing chevron.
    ///   - isBusy: Its work is running: a spinner takes the symbol's place and presses are ignored.
    ///   - tint: Overrides the symbol colour for live status only.
    ///   - tooltip: Shown on hover after the tooltip delay. Its words are not repeated when the title already says them.
    ///   - news: A count that makes the symbol move when it grows.
    ///   - iconSize: The symbol's point size. Nil uses the size's row.
    public init(
        name: String,
        symbol: String? = nil,
        title: String? = nil,
        shortcut: String? = nil,
        variant: Variant = .secondary,
        size: Size = .regular,
        isActive: Bool = false,
        isOpen: Bool = false,
        opensMenu: Bool = false,
        isBusy: Bool = false,
        tint: Color? = nil,
        hoverTint: Color? = nil,
        fillsWidth: Bool = false,
        truncates: Bool = false,
        tooltip: String? = nil,
        tooltipShortcut: String? = nil,
        tooltipPicture: AnyView? = nil,
        help: String? = nil,
        news: Int = 0,
        iconSize: Double? = nil,
        minWidth: Double? = nil,
        cornerRadius: Double? = nil,
        action: @escaping () -> Void
    ) {
        self.name = name
        self.symbol = symbol
        self.title = title.flatMap { $0.isEmpty ? nil : $0 }
        self.shortcut = shortcut.flatMap { $0.isEmpty ? nil : $0 }
        self.variant = variant
        self.size = size
        self.isActive = isActive
        self.isOpen = isOpen
        self.opensMenu = opensMenu
        self.isBusy = isBusy
        self.tint = tint
        self.hoverTint = hoverTint
        self.fillsWidth = fillsWidth
        self.truncates = truncates
        self.tooltip = tooltip
        self.tooltipShortcut = tooltipShortcut
        self.tooltipPicture = tooltipPicture
        self.help = help
        self.news = news
        self.iconSize = iconSize
        self.minWidth = minWidth
        self.cornerRadius = cornerRadius
        self.action = action
    }

    public var body: some View {
        let drawing = IconButtonDrawing(
            symbol: symbol, title: title, shortcut: shortcut, variant: variant, size: size,
            isActive: isActive, isOpen: isOpen, opensMenu: opensMenu, isBusy: isBusy, tint: tint, hoverTint: hoverTint,
            fillsWidth: fillsWidth, truncates: truncates,
            enabled: isEnabled, hovered: hovered, pokes: presses + news,
            iconSize: iconSize, minWidth: minWidth, cornerRadius: cornerRadius
        )
        Button {
            presses += 1
            action()
        } label: {
            drawing
        }
        .buttonStyle(IconButtonPressStyle(drawing: drawing))
        .disabled(isBusy)
        .onHover { hovered = $0 }
        .tooltip(tooltip, shortcut: tooltipShortcut, visibleLabel: title, name: name, picture: tooltipPicture)
        .help(help ?? "")
        .accessibilityLabel(name)
        .accessibilityAddTraits(isActive ? AccessibilityTraits.isSelected : AccessibilityTraits())
    }
}

/// What an icon button draws from its inputs: the symbol, words, shortcut and chevron on its face, in its look.
/// The live button sets the pointer and the pokes, and the button style sets the press. A picture sets all of them.
public struct IconButtonDrawing: View {
    public var symbol: String?
    public var title: String?
    public var shortcut: String?
    public var variant: IconButton.Variant
    public var size: IconButton.Size
    public var isActive: Bool
    public var isOpen: Bool
    public var opensMenu: Bool
    public var isBusy: Bool
    public var tint: Color?
    public var hoverTint: Color?
    public var fillsWidth: Bool
    public var truncates: Bool
    /// The button is enabled. A disabled one is dimmed, and shows no press or hover lift.
    public var enabled: Bool
    /// The pointer is over it.
    public var hovered: Bool
    /// The press is down.
    public var pressed: Bool
    /// Its presses and its news, counted. The symbol moves when this grows, if the look says so.
    public var pokes: Int
    public var iconSize: Double?
    public var minWidth: Double?
    public var cornerRadius: Double?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        symbol: String? = nil,
        title: String? = nil,
        shortcut: String? = nil,
        variant: IconButton.Variant = .secondary,
        size: IconButton.Size = .regular,
        isActive: Bool = false,
        isOpen: Bool = false,
        opensMenu: Bool = false,
        isBusy: Bool = false,
        tint: Color? = nil,
        hoverTint: Color? = nil,
        fillsWidth: Bool = false,
        truncates: Bool = false,
        enabled: Bool = true,
        hovered: Bool = false,
        pressed: Bool = false,
        pokes: Int = 0,
        iconSize: Double? = nil,
        minWidth: Double? = nil,
        cornerRadius: Double? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.shortcut = shortcut
        self.variant = variant
        self.size = size
        self.isActive = isActive
        self.isOpen = isOpen
        self.opensMenu = opensMenu
        self.isBusy = isBusy
        self.tint = tint
        self.hoverTint = hoverTint
        self.fillsWidth = fillsWidth
        self.truncates = truncates
        self.enabled = enabled
        self.hovered = hovered
        self.pressed = pressed
        self.pokes = pokes
        self.iconSize = iconSize
        self.minWidth = minWidth
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let rows = look.rows(IconButtonLook.self)
        let sizes = sizeRow(rows.sizes)
        let radius = CGFloat(cornerRadius ?? sizes.cornerRadius)
        let lift = hovered && !reduceMotion ? (rows.hoverScale ?? 1) : 1

        TactilePressFace(
            label: content(rows: rows, sizes: sizes, radius: radius, lift: lift),
            isPressed: pressed,
            hovered: hovered,
            isIcon: title == nil
        )
        .environment(\.isEnabled, enabled && !isBusy)
        .fixedSize(horizontal: !truncates && !fillsWidth, vertical: false)
        .opacity(enabled ? 1 : rows.disabledOpacity)
        .animation(rows.hoverMotion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds), value: hovered)
    }

    /// The same drawing with its press set. The button style returns this, so the press comes from the button.
    func withPress(_ isPressed: Bool) -> IconButtonDrawing {
        var copy = self
        copy.pressed = isPressed
        return copy
    }

    private func sizeRow(_ sizes: IconButtonSizes) -> IconButtonSize {
        switch size {
        case .regular: return sizes.regular
        case .compact: return sizes.compact
        case .small: return sizes.small
        case .large: return sizes.large
        case .big: return sizes.big
        }
    }

    private func content(rows: IconButtonLook, sizes: IconButtonSize, radius: CGFloat, lift: Double) -> some View {
        let ink = inkColour(rows.ink)
        return HStack(spacing: CGFloat(sizes.gap)) {
            if isBusy {
                ProgressView().controlSize(.mini)
            } else if let symbol {
                let drawn = Image(systemName: symbol)
                    .font(.system(size: CGFloat(iconSize ?? sizes.iconSize), weight: .named(sizes.iconWeight)))
                    .foregroundStyle(symbolStyle(ink, lit: rows.symbolsMove ? lit(symbol) : nil))
                if rows.symbolsMove {
                    drawn
                        .litEdges(lit(symbol), look, scheme)
                        .iconMotion(symbol, hovered: hovered && enabled, pokes: pokes)
                } else {
                    drawn
                }
            }
            if let title {
                Text(title)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: !truncates && !fillsWidth, vertical: false)
            }
            if let shortcut {
                Text(shortcut)
                    .font(.system(size: CGFloat(rows.shortcutFontSize)))
                    .monospacedDigit()
                    .foregroundStyle(look.colour(rows.ink.shortcut, scheme: scheme))
                    .lineLimit(1)
                    .fixedSize()
            }
            if opensMenu {
                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                    .font(.system(size: CGFloat(rows.chevronSize), weight: .named(rows.chevronWeight)))
                    .foregroundStyle(look.colour(rows.ink.shortcut, scheme: scheme))
            }
        }
        .font(.system(size: CGFloat(sizes.fontSize), weight: .named(sizes.fontWeight)))
        .foregroundStyle(ink)
        .padding(.horizontal, title == nil ? 0 : CGFloat(sizes.horizontalPadding))
        .frame(minWidth: CGFloat(minWidth ?? sizes.minWidth))
        .frame(maxWidth: fillsWidth ? .infinity : nil)
        .frame(height: CGFloat(sizes.height))
        .background { face(rows: rows, radius: radius) }
        .scaleEffect(lift)
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// The symbol's lit colours, while the pointer is on it or what it opens is open. Nil: it has none, or is at rest.
    private func lit(_ symbol: String) -> IconMotionLook.Lit? {
        (hovered && enabled) || isOpen ? look.rows(IconMotionLook.self).moves(of: symbol).lit : nil
    }

    private func symbolStyle(_ ink: Color, lit: IconMotionLook.Lit?) -> AnyShapeStyle {
        if let lit { return AnyShapeStyle(lit.gradient(look, scheme)) }
        return AnyShapeStyle((hovered ? hoverTint : nil) ?? tint ?? ink)
    }

    /// Ink for the symbol and words. Hover counts even when the button is disabled, as the voice app's copy always did.
    private func inkColour(_ ink: IconButtonInk) -> Color {
        if variant == .primary { return look.colour(ink.primary, scheme: scheme) }
        if variant == .destructive { return look.colour(ink.destructive, scheme: scheme) }
        let bright = variant != .subtle || hovered || isActive || isOpen
        return look.colour(bright ? ink.hover : ink.rest, scheme: scheme)
    }

    @ViewBuilder
    private func face(rows: IconButtonLook, radius: CGFloat) -> some View {
        let raised = isActive || isOpen
        let pointerOver = hovered && enabled
        switch variant {
        case .primary:
            TactileButtonFace(primary: true, cornerRadius: radius)
        case .secondary:
            TactileButtonFace(cornerRadius: radius)
        case .subtle where raised:
            TactileButtonFace(cornerRadius: radius)
        case .subtle:
            flat(pointerOver ? rows.well.hover : title == nil ? rows.well.alone : rows.well.rest, radius)
        case .destructive:
            flat(pointerOver ? rows.well.destructiveHover : rows.well.destructive, radius)
        }
    }

    private func flat(_ fill: LookColour, _ radius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous).fill(look.colour(fill, scheme: scheme))
    }
}

/// The button style that hands the button's press to its drawing.
struct IconButtonPressStyle: ButtonStyle {
    let drawing: IconButtonDrawing

    func makeBody(configuration: Configuration) -> some View {
        drawing.withPress(configuration.isPressed)
    }
}
