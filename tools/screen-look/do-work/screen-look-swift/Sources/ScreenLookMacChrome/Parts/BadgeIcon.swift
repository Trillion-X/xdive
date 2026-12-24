import SwiftUI

/// Three colour stops of a tile's base: top, middle and bottom.
public struct BadgeToneRows: Codable, Sendable, Equatable {
    public var top: LookColour
    public var mid: LookColour
    public var bottom: LookColour
}

/// The tile's look. Row path: `badge`.
public struct BadgeIconLook: LookRows {
    public static var key: String { "badge" }

    /// Corner radius is `max(minimumCorner, size * cornerRatio)`.
    public var cornerRatio: Double
    public var minimumCorner: Double
    public var symbolRatio: Double
    public var symbolWeight: String
    public var letters: BadgeLettersRows
    /// Named tones, for a tile that takes a tone name.
    public var tones: [String: BadgeToneRows]
    /// How a hex colour makes its three stops: the top is lifted, the bottom is darkened, and a very dark colour is lifted first.
    public var fromHex: BadgeFromHexRows
    public var contact: TooltipShadowRows
    public var sheenTop: LookColour
    public var sheenMiddle: LookColour
    public var sheenMiddleAt: Double
    public var sheenBottom: LookColour
    public var bevel: LookColour
    public var bevelOffset: Double
    public var bevelWidth: Double
    /// The fill when a tone name is not in `tones`. A hex value.
    public var fallbackFill: String
    public var rim: LookColour
    public var rimWidth: Double
    public var glyphTop: LookColour
    public var glyphBottom: LookColour
    public var glyphShadow: LookColour
    public var glyphShadowRadius: Double
    public var glyphShadowY: Double
}

public struct BadgeLettersRows: Codable, Sendable, Equatable {
    public var fontSize: Double
    public var fontWeight: String
}

public struct BadgeFromHexRows: Codable, Sendable, Equatable {
    public var topLift: Double
    public var bottomFactor: Double
    public var darkLuminance: Double
    public var darkLift: Double
}

/// What the tile shows: an SF Symbol, letters, or a picture the caller gives.
public enum BadgeGlyph {
    case symbol(String)
    case letters(String)
    case picture(AnyView)
}

/// What colour the tile is: a tone name from the rows, or one `#RRGGBB` value.
public enum BadgeFill: Equatable {
    case tone(String)
    case hex(String)
}

/// A tile for an app, a place or a person: a glyph on a bevelled, glossy colour. `name` is what a screen reader says;
/// without it the tile is hidden from assistive technology.
public struct BadgeIcon: View {
    public var glyph: BadgeGlyph
    public var fill: BadgeFill
    public var size: CGFloat
    public var name: String?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ glyph: BadgeGlyph, fill: BadgeFill, size: CGFloat = 22, name: String? = nil) {
        self.glyph = glyph
        self.fill = fill
        self.size = size
        self.name = name
    }

    public var body: some View {
        let rows = look.rows(BadgeIconLook.self)
        let corner = max(CGFloat(rows.minimumCorner), round(size * CGFloat(rows.cornerRatio)))
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let stops = self.stops(rows)
        ZStack {
            shape
                .fill(LinearGradient(colors: [stops.top, stops.mid, stops.bottom], startPoint: .top, endPoint: .bottom))
                .shadow(
                    color: look.colour(rows.contact.color, scheme: scheme),
                    radius: CGFloat(rows.contact.radius), y: CGFloat(rows.contact.y)
                )
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: look.colour(rows.sheenTop, scheme: scheme), location: 0),
                        .init(color: look.colour(rows.sheenMiddle, scheme: scheme), location: rows.sheenMiddleAt),
                        .init(color: look.colour(rows.sheenBottom, scheme: scheme), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            shape.inset(by: 0.5)
                .stroke(look.colour(rows.bevel, scheme: scheme), lineWidth: CGFloat(rows.bevelWidth))
                .offset(y: CGFloat(rows.bevelOffset))
                .mask(shape)
            shape.strokeBorder(look.colour(rows.rim, scheme: scheme), lineWidth: CGFloat(rows.rimWidth))
            glyphView(rows)
        }
        .frame(width: size, height: size)
        .modifier(BadgeAccessibility(name: name))
    }

    @ViewBuilder
    private func glyphView(_ rows: BadgeIconLook) -> some View {
        switch glyph {
        case .symbol(let symbol):
            Image(systemName: symbol)
                .font(.system(size: round(size * CGFloat(rows.symbolRatio)), weight: .named(rows.symbolWeight)))
                .foregroundStyle(
                    LinearGradient(
                        colors: [look.colour(rows.glyphTop, scheme: scheme), look.colour(rows.glyphBottom, scheme: scheme)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(
                    color: look.colour(rows.glyphShadow, scheme: scheme),
                    radius: CGFloat(rows.glyphShadowRadius), y: CGFloat(rows.glyphShadowY)
                )
        case .letters(let letters):
            Text(letters)
                .font(.system(size: CGFloat(rows.letters.fontSize), weight: .named(rows.letters.fontWeight), design: .monospaced))
                .foregroundStyle(look.colour(rows.glyphTop, scheme: scheme))
                .shadow(
                    color: look.colour(rows.glyphShadow, scheme: scheme),
                    radius: CGFloat(rows.glyphShadowRadius), y: CGFloat(rows.glyphShadowY)
                )
        case .picture(let picture):
            picture
        }
    }

    /// The three stops of the base for this fill.
    private func stops(_ rows: BadgeIconLook) -> (top: Color, mid: Color, bottom: Color) {
        switch fill {
        case .tone(let name):
            guard let tone = rows.tones[name] else { return stops(hex: rows.fallbackFill, rows: rows) }
            return (look.colour(tone.top, scheme: scheme), look.colour(tone.mid, scheme: scheme), look.colour(tone.bottom, scheme: scheme))
        case .hex(let hex):
            return stops(hex: hex, rows: rows)
        }
    }

    /// `#RRGGBB` as the livestream's copy reads it (spaces trimmed). Anything else, an empty string included, is the fallback fill.
    static func validHex(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("#"), text.count == 7, UInt32(text.dropFirst(), radix: 16) != nil else { return nil }
        return text
    }

    private func stops(hex: String, rows: BadgeIconLook) -> (top: Color, mid: Color, bottom: Color) {
        let base = SmallHex.rgb(Self.validHex(hex) ?? rows.fallbackFill)
        let luminance = 0.2126 * base.red + 0.7152 * base.green + 0.0722 * base.blue
        let lift = luminance < rows.fromHex.darkLuminance ? rows.fromHex.darkLift : 0
        let red = min(1, base.red + lift), green = min(1, base.green + lift), blue = min(1, base.blue + lift)
        let top = rows.fromHex.topLift
        return (
            Color(.sRGB, red: min(1, red + top), green: min(1, green + top), blue: min(1, blue + top)),
            Color(.sRGB, red: red, green: green, blue: blue),
            Color(.sRGB, red: max(0, red * rows.fromHex.bottomFactor), green: max(0, green * rows.fromHex.bottomFactor), blue: max(0, blue * rows.fromHex.bottomFactor))
        )
    }
}

private struct BadgeAccessibility: ViewModifier {
    let name: String?

    func body(content: Content) -> some View {
        if let name {
            content.accessibilityLabel(name)
        } else {
            content.accessibilityHidden(true)
        }
    }
}
