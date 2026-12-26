import SwiftUI

/// The symbols and colours to pick from. Family `symbol-colour`: `read-data/mac-look/symbol-colour.json`.
public struct SymbolColourLook: LookRows {
    public static var key: String { "symbol-colour" }

    /// One thing to pick: what a screen reader calls it, and the symbol's name or the colour as #RRGGBB.
    public struct Choice: Codable, Sendable, Equatable {
        public var name: String
        public var value: String
    }

    public struct Swatch: Codable, Sendable, Equatable {
        public var size: Double
        public var edge: LookColour
        public var edgeWidth: Double
        public var ringGap: Double
        public var hoverScale: Double
    }

    public var gap: Double
    public var swatch: Swatch
    public var chosen: PictureTileRing
    public var motion: AnimationLook
    public var colours: [Choice]
    public var symbols: [Choice]
}

/// Colours to pick from, as round swatches. `onRest` says which one the pointer rests on, so the thing can show it already.
public struct ColourPicker: View {
    public var chosen: String?
    public var onRest: ((String?) -> Void)?
    public var pick: (String) -> Void

    @Environment(\.macLook) private var look

    public init(chosen: String?, onRest: ((String?) -> Void)? = nil, pick: @escaping (String) -> Void) {
        self.chosen = chosen
        self.onRest = onRest
        self.pick = pick
    }

    public var body: some View {
        let rows = look.rows(SymbolColourLook.self)
        WrapLayout(look: look, spacing: rows.gap + rows.swatch.ringGap) {
            ForEach(rows.colours, id: \.value) { one in
                ColourSwatch(name: one.name, colour: one.value, isChosen: chosen?.caseInsensitiveCompare(one.value) == .orderedSame) { pick(one.value) }
                    .onRest(after: look.rows(PictureTileLook.self).restSeconds) { onRest?($0 ? one.value : nil) }
            }
        }
    }
}

/// One colour as a round swatch. `name` is what a screen reader says, `colour` is #RRGGBB.
public struct ColourSwatch: View {
    private let name: String
    private let colour: String
    private let isChosen: Bool
    private let action: () -> Void

    @State private var hovered = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(name: String, colour: String, isChosen: Bool, action: @escaping () -> Void) {
        self.name = name
        self.colour = colour
        self.isChosen = isChosen
        self.action = action
    }

    public var body: some View {
        let rows = look.rows(SymbolColourLook.self)
        let out = CGFloat(rows.swatch.ringGap + rows.chosen.width)
        Button(action: action) {
            Circle()
                .fill(look.colour(LookColour(both: colour), scheme: scheme))
                .overlay { Circle().strokeBorder(look.colour(rows.swatch.edge, scheme: scheme), lineWidth: CGFloat(rows.swatch.edgeWidth)) }
                .overlay {
                    if isChosen {
                        Circle().strokeBorder(look.colour(rows.chosen.colour, scheme: scheme), lineWidth: CGFloat(rows.chosen.width)).padding(-out)
                    }
                }
                .frame(width: CGFloat(rows.swatch.size), height: CGFloat(rows.swatch.size))
                .scaleEffect(hovered && !reduceMotion ? CGFloat(rows.swatch.hoverScale) : 1)
                .contentShape(Circle())
        }
        .buttonStyle(TactilePressStyle(isIcon: true))
        .onHover { hovered = $0 }
        .animation(look.partAnimation(rows.motion, reduceMotion: reduceMotion), value: hovered)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// Symbols to pick from, drawn in the colour that is chosen for them.
public struct SymbolPicker: View {
    public var chosen: String?
    public var tint: Color?
    public var onRest: ((String?) -> Void)?
    public var pick: (String) -> Void

    @Environment(\.macLook) private var look

    public init(chosen: String?, tint: Color? = nil, onRest: ((String?) -> Void)? = nil, pick: @escaping (String) -> Void) {
        self.chosen = chosen
        self.tint = tint
        self.onRest = onRest
        self.pick = pick
    }

    public var body: some View {
        let rows = look.rows(SymbolColourLook.self)
        WrapLayout(look: look, spacing: rows.gap) {
            ForEach(rows.symbols, id: \.value) { one in
                IconButton(name: one.name, symbol: one.value, variant: .subtle, isActive: chosen == one.value, tint: tint, iconSize: 14) { pick(one.value) }
                    .onRest(after: look.rows(PictureTileLook.self).restSeconds) { onRest?($0 ? one.value : nil) }
            }
        }
    }
}
