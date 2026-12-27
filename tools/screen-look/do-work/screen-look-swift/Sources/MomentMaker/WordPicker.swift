import AppKit
import ScreenLookMacChrome
import SwiftUI
import UniformTypeIdentifiers

/// What a word can be changed to, right under the sentence. Which shape it has is a row; resting on a choice tries it on
/// in the big picture, and a click takes it.
struct WordPicker: View {
    @ObservedObject var card: MomentCardModel
    let word: MomentWord
    let kind: MomentMakerLook.Picker.Kind

    @State private var canPaste = false
    @Environment(\.macLook) private var look

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        VStack(alignment: .leading, spacing: CGFloat(maker.picker.gap)) {
            if kind.search == true {
                HStack(spacing: CGFloat(maker.field.gap)) {
                    ScreenLookSearchField(prompt: maker.words.search, text: $card.search, height: 28).startsFocused()
                    if canPaste {
                        IconButton(name: maker.words.paste, symbol: "doc.on.clipboard", variant: .subtle, tooltip: maker.words.paste) {
                            if let copied = card.clipboard.read() { card.bring(copied) }
                        }
                    }
                    if kind.own != nil {
                        IconButton(name: maker.words.own, symbol: "plus", title: maker.words.own, variant: .subtle, action: choose)
                    }
                }
            }
            shape(maker)
        }
        .dropDestination(for: URL.self) { files, _ in
            guard kind.own != nil, let file = files.first(where: \.isFileURL) else { return false }
            card.bring(.file(file))
            return true
        }
        .onAppear { canPaste = kind.own?.contains(UTType.image.identifier) == true && card.clipboard.holds() }
    }

    @ViewBuilder
    private func shape(_ maker: MomentMakerLook) -> some View {
        switch kind.as {
        case .tiles, .rows: grid(maker)
        case .slider: HowMuch(card: card, word: word, kind: kind)
        case .screen: ScreenPointer(card: card, word: word)
        case .colours:
            ColourPicker(chosen: card.here ?? word.value.words, onRest: { value in card.rest(on: value.map { MomentItem(id: $0, name: $0, value: .words($0)) }) }) { card.take(.words($0)) }
        case .words: WordTyper(card: card, word: word)
        case .part: if let strip = card.strip { ClipStrip(model: strip).id(ObjectIdentifier(strip)) }
        }
    }

    private func grid(_ maker: MomentMakerLook) -> some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: CGFloat(maker.picker.gap)) {
                    ForEach(card.choices) { group in
                        if !group.name.isEmpty { SectionHeader(text: group.name) }
                        lines {
                            ForEach(group.items) { item in choice(item).id(item.id) }
                        }
                    }
                }
                // Room for the ring and the lift of what stands at the edge.
                .padding(5)
            }
            .scrollIndicators(.never)
            .modifier(ChatStreamScrollFadeModifier())
            .padding(-5)
            .onChange(of: card.here) { _, here in
                if let here { scroll.scrollTo(here) }
            }
            .showsChosen(card.search.isEmpty ? card.choices.flatMap(\.items).first { $0.value == word.value }?.id : nil, scroll)
        }
    }

    @ViewBuilder
    private func lines<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if kind.as == .rows {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: CGFloat(look.rows(MomentMakerLook.self).picker.columnGap)), count: card.across), alignment: .leading, spacing: 2, content: content)
        } else {
            PictureTileGrid(size: .small, across: kind.across, content: content)
        }
    }

    @ViewBuilder
    private func choice(_ item: MomentItem) -> some View {
        let isChosen = item.value == word.value
        if kind.as == .rows {
            ScreenLookMenuRow(label: item.name, symbol: item.symbol ?? kind.symbol, isSelected: isChosen, isHighlighted: card.here == item.id) { card.take(item) }
                .onRest(after: look.rows(PictureTileLook.self).restSeconds) { card.rest(on: $0 ? item : nil) }
        } else {
            PictureTile(
                title: item.name, spoken: item.words, size: .small, showsTitle: kind.titles == true, isHere: card.here == item.id, isChosen: isChosen,
                onRest: { card.rest(on: $0 ? item : nil) }, action: { card.take(item) }
            ) { _ in
                if let symbol = MomentCardModel.symbol(in: item.value.words) {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                } else {
                    card.host.view(MomentPicture(kind: word.kind ?? "", value: item.value))
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = (kind.own ?? []).compactMap { UTType($0) }
        panel.begin { answer in
            if answer == .OK, let file = panel.url { card.bring(.file(file)) }
        }
    }
}

/// From the least to the most on one slider, with a word at each end. The number itself only shows after Tab.
private struct HowMuch: View {
    @ObservedObject var card: MomentCardModel
    let word: MomentWord
    let kind: MomentMakerLook.Picker.Kind

    /// Where the pointer holds the slider. The row follows once it is let go.
    @State private var held: Double?
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let scale = card.scale {
            let text = look.rows(MomentMakerLook.self).picker.sliderText
            let now = word.value.number ?? scale.least
            HStack(spacing: 10) {
                end(kind.low, text)
                ScreenLookTactileSlider(
                    value: Binding(get: { held ?? scale.place(of: now) }, set: { place in
                        held = place
                        card.tryOn(.number(scale.value(at: place)))
                    }),
                    accessibilityLabel: word.words,
                    onEditingChanged: { editing in
                        guard !editing, let place = held else { return }
                        card.take(.number(scale.value(at: place)))
                        held = nil
                    }
                )
                end(kind.high, text)
                if card.exact {
                    ScreenLookNumericField(
                        title: word.words,
                        value: Binding(get: { held.map(scale.value(at:)) ?? now }, set: { card.take(.number(min(scale.most, max(scale.least, $0)))) })
                    )
                }
            }
            .frame(height: 32)
        }
    }

    @ViewBuilder
    private func end(_ words: String?, _ text: PartTextLook) -> some View {
        if let words {
            Text(words)
                .font(.system(size: CGFloat(text.size), weight: text.weight.value))
                .foregroundStyle(look.colour(text.colour, scheme: scheme))
                .fixedSize()
        }
    }
}

/// Words a person types themselves. The big picture follows every letter, and Return takes them.
private struct WordTyper: View {
    @ObservedObject var card: MomentCardModel
    let word: MomentWord
    @State private var text = ""
    @Environment(\.macLook) private var look

    var body: some View {
        ScreenLookTextField(placeholder: look.rows(MomentMakerLook.self).words.typeHere, text: $text, fontSize: 13.5, height: 36) {
            card.take(.words(text))
            card.close()
        }
        .startsFocused()
        .onAppear { text = start }
        .onChange(of: text) { _, now in
            if now != start { card.tryOn(.words(now)) }
        }
    }

    private var start: String { word.shows ?? word.value.words ?? "" }
}

/// A small screen to point at, with the name of every place beside it. Each shows the other: the part under the pointer
/// lights up its name, and a name lights up its part.
struct ScreenPointer: View {
    @ObservedObject var card: MomentCardModel
    let word: MomentWord

    @State private var pointed: MomentItem?
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).picker
        let items = card.choices.flatMap(\.items)
        let parts = Self.parts(of: items)
        let lit = pointed ?? items.first { $0.id == card.here } ?? items.first { $0.value == word.value }
        ScrollViewReader { scroll in
            HStack(alignment: .top, spacing: 14) {
                screen(rows, parts, lit) { part in
                    guard part?.id != pointed?.id else { return }
                    rest(on: part)
                    if let part { scroll.scrollTo(part.id) }
                }
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(items) { item in
                            ScreenLookMenuRow(label: item.name, symbol: item.symbol, isSelected: item.value == word.value, isHighlighted: item.id == (pointed?.id ?? card.here)) { card.take(item) }
                                .onRest(after: look.rows(PictureTileLook.self).restSeconds) { rest(on: $0 ? item : nil) }
                                .id(item.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .modifier(ChatStreamScrollFadeModifier())
            }
            .onChange(of: card.here) { _, here in
                if let here { scroll.scrollTo(here) }
            }
            .showsChosen(items.first { $0.value == word.value }?.id, scroll)
        }
    }

    private func screen(_ rows: MomentMakerLook.Picker, _ parts: [MomentItem], _ lit: MomentItem?, point: @escaping (MomentItem?) -> Void) -> some View {
        LittleDesktop {
            GeometryReader { space in
                ZStack(alignment: .topLeading) {
                    if let box = lit?.box, box.count == 4 {
                        let area = RoundedRectangle(cornerRadius: 7, style: .continuous)
                        area.fill(look.colour(rows.area, scheme: scheme))
                            .overlay { area.strokeBorder(look.colour(rows.areaEdge, scheme: scheme), lineWidth: 1.5) }
                            .padding(2)
                            .inBox(box, of: space.size)
                    }
                }
                .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let at): point(Self.part(at: CGPoint(x: at.x / space.size.width, y: at.y / space.size.height), in: parts))
                    case .ended: point(nil)
                    }
                }
                .gesture(SpatialTapGesture().onEnded { tap in
                    Self.part(at: CGPoint(x: tap.location.x / space.size.width, y: tap.location.y / space.size.height), in: parts).map(card.take(_:))
                })
            }
        }
        .frame(width: CGFloat(rows.screenWide), height: CGFloat(rows.screenWide / look.rows(MomentMakerLook.self).desktop.tall))
        // Every place is a button in the list beside it.
        .accessibilityHidden(true)
    }

    private func rest(on item: MomentItem?) {
        pointed = item
        card.rest(on: item)
    }

    /// The places that are a part of a screen of their own. Of two with the same box only the first can be pointed at.
    static func parts(of items: [MomentItem]) -> [MomentItem] {
        var parts: [MomentItem] = []
        for item in items where item.box?.count == 4 && !parts.contains(where: { $0.box == item.box }) { parts.append(item) }
        return parts
    }

    /// The smallest part that holds the point, so an edge wins over the whole screen behind it.
    static func part(at point: CGPoint, in parts: [MomentItem]) -> MomentItem? {
        parts
            .filter { part in
                guard let box = part.box else { return false }
                return CGRect(x: box[0], y: box[1], width: box[2], height: box[3]).contains(point)
            }
            .min { ($0.box![2] * $0.box![3]) < ($1.box![2] * $1.box![3]) }
    }
}

private extension View {
    /// Brings what is chosen now into sight once the choices are there.
    func showsChosen(_ chosen: String?, _ scroll: ScrollViewProxy) -> some View {
        task(id: chosen) {
            guard let chosen else { return }
            // The list has to be laid out before it can be moved.
            await Task.yield()
            scroll.scrollTo(chosen, anchor: .center)
        }
    }
}

private struct StartsFocused: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused).onAppear { focused = true }
    }
}

private extension View {
    /// Whoever opens this wants to type at once.
    func startsFocused() -> some View { modifier(StartsFocused()) }
}
