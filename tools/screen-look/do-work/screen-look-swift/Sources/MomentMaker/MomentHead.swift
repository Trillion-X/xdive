import ScreenLookMacChrome
import SwiftUI

/// A moment's icon on its colour, the same on a button, in a menu and on its card. It moves as its symbol does everywhere
/// else, when the pointer comes (`hovered`) and with each press (`pokes`). `picture` draws an icon that is a picture
/// (`picture:gold-coin`, or an emoji). Without one its name is written, which draws an emoji.
public struct MomentIcon: View {
    private let icon: String
    private let colour: String?
    private let size: CGFloat
    private let hovered: Bool
    private let pokes: Int
    private let picture: ((MomentValue) -> AnyView)?

    public init(_ icon: String?, colour: String?, size: CGFloat, hovered: Bool = false, pokes: Int = 0, picture: ((MomentValue) -> AnyView)? = nil) {
        self.icon = icon ?? "symbol:sparkles"
        self.colour = colour
        self.size = size
        self.hovered = hovered
        self.pokes = pokes
        self.picture = picture
    }

    public var body: some View {
        BadgeIcon(glyph, fill: .hex(colour ?? ""), size: size)
            .iconMotion(MomentCardModel.symbol(in: icon) ?? "", hovered: hovered, pokes: pokes)
    }

    private var glyph: BadgeGlyph {
        if let symbol = MomentCardModel.symbol(in: icon) { return .symbol(symbol) }
        let drawn = picture?(.words(icon)) ?? AnyView(Text(icon.replacingOccurrences(of: "picture:", with: "")).font(.system(size: size * 0.6)))
        return .picture(AnyView(drawn.frame(width: size * 0.7, height: size * 0.7)))
    }
}

/// Above the sentence: how the moment looks on its button and in a list. Its icon on its colour, its name, the group it
/// stands in, and the colour. Each is changed like a word of the sentence. At the end is the switch, when it can come by itself.
struct MomentHead: View {
    @ObservedObject var card: MomentCardModel

    @State private var hovered = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).head
        let (icon, colour) = (word("icon"), word("colour"))
        HStack(spacing: CGFloat(rows.gap)) {
            if let icon {
                Button { card.toggle("icon") } label: {
                    MomentIcon(icon.value.words, colour: colour?.value.words, size: CGFloat(rows.icon), hovered: hovered) { card.host.view(MomentPicture(kind: "picture", value: $0)) }
                        .overlay { ring(rows, at: "icon") }
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .onHover { hovered = $0 }
                .accessibilityLabel(icon.words)
            }
            SentenceView(card: card, words: names)
            if let colour {
                ColourSwatch(name: colour.words, colour: colour.value.words ?? "", isChosen: card.open == "colour" || card.word == "colour") { card.toggle("colour") }
            }
            if let stands = card.stands, let comes = stands.comes {
                SwitchButton(comes, isOn: stands.on, around: 4) { card.turn($0) }
                    .tooltip(comes, name: comes)
                    .padding(-4)
            }
        }
    }

    private func word(_ at: String) -> MomentWord? { card.head.first { $0.at == at } }

    /// From the name to the group, with the words between them. The icon and the colour are pictures.
    private var names: [MomentWord] {
        let words = card.head
        guard let first = words.firstIndex(where: { $0.at == "name" }) else { return [] }
        return Array(words[first...(words.lastIndex { $0.at == "group" } ?? first)])
    }

    @ViewBuilder
    private func ring(_ rows: MomentMakerLook.Head, at: String) -> some View {
        if card.open == at || card.word == at {
            let out = CGFloat(rows.ringGap + rows.ringWidth)
            RoundedRectangle(cornerRadius: CGFloat(rows.icon) * 0.28 + out, style: .continuous)
                .strokeBorder(look.colour(rows.ring, scheme: scheme), lineWidth: CGFloat(rows.ringWidth))
                .padding(-out)
        }
    }
}
