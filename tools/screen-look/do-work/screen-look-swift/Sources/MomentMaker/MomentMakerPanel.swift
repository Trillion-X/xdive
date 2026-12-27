import ScreenLookMacChrome
import SwiftUI

/// The place for fun: one field, and moments under it. A click plays one, three words make one, and a tile opens up into
/// the card that changes it. The app puts it in its own panel and may give it a size; nothing is drawn behind it. With words
/// typed it is only as tall as what was found.
public struct MomentMakerPanel: View {
    @ObservedObject private var model: MomentMakerModel

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let space = "moment-maker"

    private let given: CGSize?

    /// Without a size it takes the one in the rows.
    public init(model: MomentMakerModel, size: CGSize? = nil) {
        self.model = model
        given = size
    }

    public var body: some View {
        let rows = look.rows(MomentMakerLook.self)
        let room = given ?? CGSize(width: rows.panel.width, height: rows.panel.height)
        let size = CGSize(width: room.width, height: min(room.height, model.foundTall(room.width, look) ?? room.height))
        ZStack(alignment: .top) {
            if let card = model.card {
                ChangeCard(card: card, model: model, wide: size.width - 2 * CGFloat(rows.panel.padding), isSmall: size.height < CGFloat(rows.panel.tight))
                    .padding(CGFloat(rows.panel.padding))
                    .transition(grow(size))
            } else {
                finder(rows).transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .coordinateSpace(name: Self.space)
        .animation(look.partAnimation(rows.grow, reduceMotion: reduceMotion), value: model.card != nil)
        .momentKeys(model.press)
        .onAppear { model.opened() }
    }

    private func finder(_ rows: MomentMakerLook) -> some View {
        VStack(alignment: .leading, spacing: CGFloat(rows.panel.gap)) {
            HStack(spacing: CGFloat(rows.chip.gap)) {
                MakerField(
                    text: $model.typed, prompt: rows.words.prompt, goName: model.mayMake == nil ? rows.words.find : rows.words.go,
                    canGo: model.canGo, isBusy: model.isMaking, isListening: model.listening,
                    listen: model.host.listen == nil ? nil : { model.listen() }, go: model.go
                )
                if !model.running.isEmpty { RunningChip(model: model) }
            }
            .padding(.horizontal, CGFloat(rows.panel.padding))
            if let thrown = model.thrown {
                HStack(spacing: CGFloat(rows.chip.gap)) {
                    Hint(thrown.says)
                    IconButton(name: rows.words.undo, title: rows.words.undo, variant: .subtle) { model.bringBack() }
                        .keyboardShortcut("z", modifiers: .command)
                }
                .padding(.horizontal, CGFloat(rows.panel.padding + rows.field.leading))
            } else if let hint = model.hint {
                Hint(hint).padding(.horizontal, CGFloat(rows.panel.padding + rows.field.leading))
            }
            tiles(rows)
        }
        .padding(.top, CGFloat(rows.panel.padding))
    }

    private func tiles(_ rows: MomentMakerLook) -> some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: CGFloat(rows.panel.groupGap)) {
                    ForEach(model.sections) { section in
                        VStack(alignment: .leading, spacing: CGFloat(rows.panel.headerGap)) {
                            if !section.name.isEmpty {
                                FoldingHeader(text: section.name, isFolded: section.folded) { model.fold(section) }
                            }
                            if !section.folded {
                                PictureTileGrid { ForEach(section.tiles) { tile($0, rows).id($0.id) } }
                            }
                        }
                    }
                }
                .padding(.horizontal, CGFloat(rows.panel.padding))
                .padding(.top, 5)
                .padding(.bottom, CGFloat(rows.panel.padding))
            }
            .scrollIndicators(.never)
            .modifier(ChatStreamScrollFadeModifier())
            .onChange(of: model.here) { _, here in
                if let here { withAnimation(look.partAnimation(rows.grow, reduceMotion: reduceMotion)) { scroll.scrollTo(here) } }
            }
        }
    }

    @ViewBuilder
    private func tile(_ tile: MomentMakerModel.Tile, _ rows: MomentMakerLook) -> some View {
        let isHere = model.here == tile.id
        switch tile {
        case .make(let words):
            PictureTile(title: rows.words.make, spoken: words, isHere: isHere, action: { model.click(tile) }) { _ in MakePicture(words: words, isBusy: false) }
        case .making(let words):
            PictureTile(title: rows.words.making, spoken: words, isHere: isHere, action: {}) { _ in MakePicture(words: words, isBusy: true) }
        case .made(let item), .moment(_, let item):
            let isMade = { if case .made = tile { return true } else { return false } }()
            PictureTile(
                title: item.name, spoken: item.words, isHere: isHere, keepsActions: isMade, actions: actions(tile, item, rows.words, isHere: isHere),
                toggle: item.id == "clip-the-last" ? nil : item.comes.map { comes in PictureTileSwitch(name: comes, isOn: model.isOn(item), shortcut: isHere ? KeyboardShortcut("o") : nil) { model.turn(tile, $0) } },
                action: { model.click(tile) }
            ) { alive in
                model.host.view(MomentPicture(kind: "moment", value: item.value, alive: alive || (isMade && model.here == nil)))
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }, action: { model.tilePlaces[tile.id] = $0 })
        }
    }

    /// Only the tile the keyboard is on answers to the shortcuts, or a hundred of them would.
    private func actions(_ tile: MomentMakerModel.Tile, _ item: MomentItem, _ words: MomentMakerLook.Words, isHere: Bool) -> [PictureTileAction] {
        let loved = model.isLoved(item)
        let send = PictureTileAction(name: words.send, symbol: "paperplane.fill", shortcut: isHere ? KeyboardShortcut("s") : nil) { model.send(tile) }
        return [PictureTileAction(name: loved ? words.loved : words.love, symbol: loved ? "heart.fill" : "heart", isActive: loved, shortcut: isHere ? KeyboardShortcut("d") : nil) { model.love(item) }]
            + (model.host.sends ? [send] : [])
            + [PictureTileAction(name: words.change, symbol: "pencil", shortcut: isHere ? KeyboardShortcut(.return) : nil) { model.change(tile) }]
    }

    /// The card grows out of the tile it was, and goes back into it.
    private func grow(_ size: CGSize) -> AnyTransition {
        guard !reduceMotion, let from = model.grewFrom, size.width > from.width, size.height > from.height else { return .opacity }
        let anchor = UnitPoint(x: from.minX / (size.width - from.width), y: from.minY / (size.height - from.height))
        return .scale(scale: from.width / size.width, anchor: anchor).combined(with: .opacity)
    }
}

/// What is running, beside the field, with a cross that stops it. A click on it opens its card, where it is switched off for good.
private struct RunningChip: View {
    @ObservedObject var model: MomentMakerModel

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        let rows = maker.chip
        let one = model.running.count == 1 ? model.running.first : nil
        let words = one?.name ?? maker.words.running.replacingOccurrences(of: "{many}", with: "\(model.running.count)")
        let inset = CGFloat((maker.field.height - rows.picture) / 2)
        HStack(spacing: CGFloat(rows.gap)) {
            Button { model.running.first.map { model.change($0) } } label: {
                HStack(spacing: CGFloat(rows.gap)) {
                    if let first = model.running.first {
                        model.host.view(MomentPicture(kind: "moment", value: first.value, size: .small))
                            .frame(width: CGFloat(rows.picture), height: CGFloat(rows.picture))
                            .clipShape(RoundedRectangle(cornerRadius: CGFloat(rows.pictureRadius), style: .continuous))
                    }
                    Text(words)
                        .font(.system(size: CGFloat(rows.text.size), weight: rows.text.weight.value))
                        .foregroundStyle(look.colour(rows.text.colour, scheme: scheme))
                        .lineLimit(1)
                        // A cut name is narrower than its room. What is left over belongs before the cross.
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressStyle())
            .accessibilityHint(maker.words.change)
            IconButton(name: one == nil ? maker.words.stopAll : maker.words.stop, symbol: "xmark", variant: .subtle, cornerRadius: maker.field.cornerRadius - Double(inset)) { model.stop(one) }
        }
        .padding(inset)
        .frame(height: CGFloat(maker.field.height))
        .frame(maxWidth: CGFloat(rows.mostWide), alignment: .trailing)
        .background { BorderlessTonalGlassWell(cornerRadius: CGFloat(maker.field.cornerRadius)) }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
    }
}

/// The words that were typed, on a ground that turns while they become a moment.
private struct MakePicture: View {
    let words: String
    let isBusy: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).make
        ZStack {
            // The clock only runs while something is being made.
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !isBusy || reduceMotion)) { time in
                let turn = isBusy && !reduceMotion ? time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: rows.turnSeconds) / rows.turnSeconds : 0
                let colours = rows.ground.map { look.colour($0, scheme: scheme) }
                AngularGradient(colors: colours + colours.prefix(1), center: .center, angle: .degrees(360 * turn - 60))
            }
            VStack(spacing: 5) {
                Image(systemName: rows.symbol).font(.system(size: CGFloat(rows.symbolSize), weight: .semibold))
                Text(words)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(look.colour(rows.ink, scheme: scheme))
            .padding(.horizontal, 8)
        }
    }
}
