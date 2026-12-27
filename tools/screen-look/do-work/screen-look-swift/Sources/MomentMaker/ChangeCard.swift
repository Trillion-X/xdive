import ScreenLookMacChrome
import SwiftUI

/// A moment, opened up: it plays in a small picture of a desktop, and the sentence under it says what it does. Every word
/// with a line under it can be changed right there.
struct ChangeCard: View {
    @ObservedObject var card: MomentCardModel
    @ObservedObject var model: MomentMakerModel
    /// The room for the card, from edge to edge.
    let wide: CGFloat
    /// Whether the menu is too low to show everything while a word is being changed.
    let isSmall: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rows = look.rows(MomentMakerLook.self)
        VStack(alignment: .leading, spacing: CGFloat(rows.panel.gap)) {
            Button(action: { if let strip = seen { strip.toggle() } else { card.tryIt() } }) {
                Group {
                    // While a part is picked, the big picture is the video itself.
                    if let strip = seen {
                        ClipPicture(model: strip)
                    } else {
                        LittleDesktop {
                            card.host.view(MomentPicture(kind: "moment", value: card.shown, alive: true, size: .desktop))
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minHeight: wide / CGFloat(isLow && !isTight ? rows.desktop.low : rows.desktop.lowest), maxHeight: wide / CGFloat(isTight ? rows.desktop.lowest : isLow ? rows.desktop.low : rows.desktop.tall))
            .layoutPriority(1)
            .accessibilityLabel(rows.words.tryIt)

            if card.sending {
                SendFaces(card: card).layoutPriority(2)
                Spacer(minLength: 0)
            } else {
                if !card.head.isEmpty {
                    MomentHead(card: card).layoutPriority(2)
                    if card.row["id"].words == "clip-the-last", card.stands?.comes != nil {
                        Hint("When you say or type “clip that”, xDive saves the last 30 seconds in ~/.xdive/moments-files on this Mac, including any passwords visible in the recording.")
                            .layoutPriority(2)
                    }
                    if card.opensHead { picker }
                }
                // A clip says it all itself: it plays, and its part is under it.
                if !card.isClip { sentence(rows) }
                if !card.isClip, !card.sentence.isEmpty, !isTight || card.open == MomentCardModel.after { steps(rows) }
                if !card.opensHead { picker }
                Spacer(minLength: 0)
                if card.wrong { Hint(rows.words.changeWrong) }
                if let own = card.ownVideo, case .wrong(let why)? = card.films[own.id] { Hint(why) }
                if !isTight {
                    MakerField(
                        text: $card.said, prompt: rows.words.changePrompt, goName: rows.words.change,
                        canGo: !card.said.trimmingCharacters(in: .whitespaces).isEmpty, isBusy: card.changing,
                        isListening: model.listening, isMain: card.open == nil,
                        listen: model.host.listen == nil ? nil : { model.listen() }, go: card.say
                    )
                }
            }
            buttons(rows)
        }
        .animation(look.partAnimation(rows.grow, reduceMotion: reduceMotion), value: card.open)
        .animation(look.partAnimation(rows.grow, reduceMotion: reduceMotion), value: card.sending)
    }

    private var seen: ClipStripModel? { card.strip.flatMap { $0.isSeen ? $0 : nil } }

    /// What the open word can be changed to, right under the line it stands in.
    @ViewBuilder
    private var picker: some View {
        if let word = card.openWord, let kind = card.openKind {
            WordPicker(card: card, word: word, kind: kind).id(word.at)
                .onChange(of: wide, initial: true) { card.wide = wide }
        }
    }

    /// A picker full of things to choose from needs the room more than the desktop does.
    private var isLow: Bool {
        switch card.openKind?.as {
        case .tiles, .rows, .screen: return !card.sending
        default: return false
        }
    }

    private var isTight: Bool { isSmall && isLow }

    private func sentence(_ rows: MomentMakerLook) -> some View {
        SnugScroll(most: card.open == nil ? .infinity : CGFloat(isTight ? rows.sentence.tightTall : rows.sentence.mostTall), shows: card.open ?? card.word) {
            SentenceView(card: card, words: card.sentence)
                // The line under the last words belongs to them.
                .padding(.bottom, CGFloat(rows.sentence.line.below + rows.sentence.line.tall))
        }
        .layoutPriority(2)
    }

    /// One step more, or the open piece less.
    private func steps(_ rows: MomentMakerLook) -> some View {
        HStack {
            IconButton(
                name: rows.words.then, symbol: "plus", title: rows.words.then, variant: .subtle,
                isOpen: card.open == MomentCardModel.after || card.word == MomentCardModel.after
            ) { card.toggle(MomentCardModel.after) }
            Spacer(minLength: 0)
            if card.openWord?.mayGo == true {
                IconButton(name: rows.words.takeOut, symbol: "trash", title: rows.words.takeOut, variant: .subtle) { card.takeOut() }
            }
        }
    }

    private func back(_ rows: MomentMakerLook, _ action: @escaping () -> Void) -> some View {
        IconButton(name: rows.words.back, symbol: "chevron.left", variant: .subtle, tooltip: rows.words.back, action: action)
    }

    private func buttons(_ rows: MomentMakerLook) -> some View {
        HStack(spacing: CGFloat(rows.field.gap)) {
            back(rows) { card.sending ? card.stopSending() : model.closeCard() }
            if !card.sending, card.canUndo || card.canRedo {
                IconButton(name: rows.words.undo, symbol: "arrow.uturn.backward", variant: .subtle, tooltip: rows.words.undo, tooltipShortcut: "⌘Z") { card.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!card.canUndo)
            }
            if !card.sending, card.canRedo {
                IconButton(name: rows.words.redo, symbol: "arrow.uturn.forward", variant: .subtle, tooltip: rows.words.redo, tooltipShortcut: "⇧⌘Z") { card.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            if isTight, card.openWord?.mayGo == true {
                IconButton(name: rows.words.takeOut, symbol: "trash", variant: .subtle, tooltip: rows.words.takeOut) { card.takeOut() }
            }
            // A clip's strip is open by itself, and it can be thrown away all the same.
            if !card.sending, card.open == nil || card.row.oneVideo != nil, let leaves = card.stands?.leaves {
                let (name, symbol) = leaves == .nothing ? (rows.words.throwAway, "trash") : (rows.words.reset, "arrow.counterclockwise")
                IconButton(name: name, symbol: symbol, variant: .subtle, tooltip: name) { model.throwAway() }
            }
            Spacer(minLength: 0)
            // A clip has Save and Share at hand, so Try it there is its picture alone, to make room.
            IconButton(name: rows.words.tryIt, symbol: "play.fill", title: card.ownVideo == nil ? rows.words.tryIt : nil, variant: .subtle, tooltip: rows.words.tryIt) { card.tryIt() }
            if let own = card.ownVideo {
                let making = if case .making? = card.films[own.id] { true } else { false }
                IconButton(name: rows.words.save, symbol: "square.and.arrow.down", variant: .subtle, isBusy: making && !card.wantsShare, tooltip: rows.words.save) {
                    card.saveOut(share: false)
                }
                IconButton(name: rows.words.share, symbol: "square.and.arrow.up", variant: .subtle, isBusy: making && card.wantsShare, tooltip: rows.words.share) {
                    card.saveOut(share: true)
                }
                .background(ViewSpot { [card] in card.spots.setObject($0, forKey: "share") })
            }
            if card.host.sends {
                IconButton(name: rows.words.send, symbol: "paperplane.fill", title: rows.words.send, variant: .subtle, isOpen: card.sending) {
                    card.sending ? card.stopSending() : card.startSending()
                }
            }
            if card.kept || card.hasToKeep {
                IconButton(
                    name: card.kept ? rows.words.kept : rows.words.keep, symbol: card.kept ? "checkmark" : nil,
                    title: card.kept ? rows.words.kept : rows.words.keep, variant: card.kept ? .subtle : .primary
                ) { card.keep() }
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
    }
}

/// One quiet line of help or bad news.
struct Hint: View {
    private let words: String
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    init(_ words: String) { self.words = words }

    var body: some View {
        let text = look.rows(MomentMakerLook.self).hint
        Text(words)
            .font(.system(size: CGFloat(text.size), weight: text.weight.value))
            .foregroundStyle(look.colour(text.colour, scheme: scheme))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The faces of friends and rooms, and under them the videos. One click sends one or makes one, and one line says beforehand
/// what will happen.
struct SendFaces: View {
    @ObservedObject var card: MomentCardModel

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        let rows = maker.faces
        VStack(alignment: .leading, spacing: CGFloat(maker.panel.gap)) {
            if let line = card.line {
                Text(line)
                    .font(.system(size: CGFloat(rows.says.size), weight: rows.says.weight.value))
                    .foregroundStyle(look.colour(rows.says.colour, scheme: scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if card.friends?.isEmpty == true, let invite = card.host.invite {
                IconButton(name: maker.words.invite, symbol: "person.badge.plus", title: maker.words.invite, variant: .secondary) { Task { await invite() } }
            }
            SnugScroll(bleed: 5, shows: card.pointed) {
                VStack(spacing: CGFloat(rows.lineGap)) {
                    if let friends = card.friends, !friends.isEmpty {
                        grid(rows) {
                            ForEach(friends) { friend in
                                FriendFace(friend: friend, isHere: friend.id == card.pointed, isGoing: card.onTheWay.contains(friend.id), answer: card.answers[friend.id]) { card.send(to: friend) }
                                    .onHover { if $0 { card.rest(on: friend) } }
                                    .id(friend.id)
                            }
                        }
                    }
                    // The faces come a moment later, and nothing may jump then.
                    if card.host.friends == nil || card.friends != nil {
                        grid(rows) {
                            ForEach(card.videos) { video in
                                VideoFrame(card: card, video: video, film: card.films[video.id], isHere: video.id == card.pointed)
                                    .onHover { if $0 { card.rest(on: video) } }
                                    .id(video.id)
                            }
                        }
                    }
                }
            }
        }
    }

    private func grid<Cells: View>(_ rows: MomentMakerLook.Faces, @ViewBuilder _ cells: () -> Cells) -> some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: CGFloat(rows.gap), alignment: .top), count: rows.across),
            spacing: CGFloat(rows.lineGap), content: cells
        )
    }
}

/// Something to click: a picture, its name, and a line for what became of it.
private struct SendCell<Picture: View>: View {
    let name: String
    let says: String
    let said: String?
    let isGood: Bool
    let action: () -> Void
    @ViewBuilder let picture: Picture

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(MomentMakerLook.self).faces
        Button(action: action) {
            VStack(spacing: CGFloat(rows.titleGap)) {
                picture.frame(height: CGFloat(rows.size))
                VStack(spacing: 1) {
                    // A long name gets a little smaller before it is broken in the middle of a word.
                    Text(name)
                        .font(.system(size: CGFloat(rows.title.size), weight: rows.title.weight.value))
                        .foregroundStyle(look.colour(rows.title.colour, scheme: scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.center)
                    // Always there, so nothing jumps when the answer comes.
                    Text(said ?? " ")
                        .font(.system(size: CGFloat(rows.answer.size), weight: rows.answer.weight.value))
                        .foregroundStyle(look.colour(isGood ? rows.landed : rows.answer.colour, scheme: scheme))
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(said ?? "")
        .accessibilityHint(says)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }
}

private struct FriendFace: View {
    let friend: MomentFriend
    let isHere: Bool
    let isGoing: Bool
    let answer: MomentAnswer?
    let action: () -> Void

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        SendCell(name: friend.name, says: friend.says, said: isGoing ? maker.words.sending : answer?.words, isGood: answer?.plays == true && !isGoing, action: action) {
            faces(maker.faces)
        }
    }

    private func faces(_ rows: MomentMakerLook.Faces) -> some View {
        let shown = Array(friend.faces.prefix(3))
        let side = CGFloat(shown.count > 1 ? rows.size * 0.72 : rows.size)
        return HStack(spacing: -side * CGFloat(rows.overlap)) {
            if let picture = friend.picture {
                FaceTile(.picture(picture), doing: isGoing ? rows.going : nil, size: CGFloat(rows.size))
            } else {
                ForEach(shown, id: \.self) {
                    FaceTile(.living(id: $0), doing: isGoing ? rows.going : nil, size: side)
                        // Faces are a little see-through, and the one behind must not look through the one in front.
                        .background(look.colour(rows.under, scheme: scheme), in: Circle())
                }
            }
        }
        .modifier(RingRound(isOn: isHere, shape: Capsule(style: .circular)))
    }
}

/// The moment in the shape of the video it becomes. While it is made it shows how far it is, and a click stops it.
private struct VideoFrame: View {
    let card: MomentCardModel
    let video: MomentVideo
    let film: MomentCardModel.Film?
    let isHere: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        let (words, isThere): (String?, Bool) = switch film {
        case nil: (nil, false)
        case .making: (maker.words.making, false)
        case .made: (maker.words.filmed, true)
        case .wrong: (maker.words.filmWrong, false)
        }
        SendCell(name: video.name, says: maker.words.filmSays, said: words, isGood: isThere, action: { card.film(video) }) {
            frame(maker.videos)
        }
    }

    private func frame(_ rows: MomentMakerLook.Videos) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
        return ZStack {
            if video.ground == .clear { checks(rows) }
            card.host.view(MomentPicture(kind: "moment", value: shown, size: .small))
            if case .making(let done) = film {
                look.colour(rows.veil, scheme: scheme)
                ProgressRing(progress: done, tint: look.colour(rows.ink, scheme: scheme))
                Image(systemName: "stop.fill")
                    .font(.system(size: CGFloat(rows.stopSize)))
                    .foregroundStyle(look.colour(rows.ink, scheme: scheme))
            }
        }
        .aspectRatio(CGFloat(video.width) / CGFloat(max(1, video.height)), contentMode: .fit)
        .clipShape(shape)
        .overlay { shape.strokeBorder(look.colour(rows.edge, scheme: scheme), lineWidth: 1) }
        .background(ViewSpot { [card, id = video.id] in card.spots.setObject($0, forKey: id as NSString) })
        .modifier(RingRound(isOn: isHere, shape: RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius) + RingRound<Rectangle>.gap, style: .continuous)))
    }

    /// See-through: only the things of it, on squares.
    private var shown: MomentValue {
        guard video.ground == .clear, case .fields(var fields) = card.row else { return card.row }
        fields["colour"] = nil
        return .fields(fields)
    }

    private func checks(_ rows: MomentMakerLook.Videos) -> some View {
        let colours = rows.checks.map { look.colour($0, scheme: scheme) }
        let side = CGFloat(max(2, rows.checkSide))
        return Canvas { canvas, size in
            guard !colours.isEmpty else { return }
            for down in 0...Int(size.height / side) {
                for across in 0...Int(size.width / side) {
                    let square = CGRect(x: CGFloat(across) * side, y: CGFloat(down) * side, width: side, height: side)
                    canvas.fill(Path(square), with: .color(colours[(across + down) % colours.count]))
                }
            }
        }
    }
}

/// The ring round the one the pointer or the keyboard is on. It takes no room.
private struct RingRound<Outline: InsettableShape>: ViewModifier {
    static var gap: CGFloat { 3 }

    let isOn: Bool
    let shape: Outline

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let rows = look.rows(MomentMakerLook.self).faces
        content
            .padding(Self.gap)
            .overlay { if isOn { shape.strokeBorder(look.colour(rows.ring, scheme: scheme), lineWidth: CGFloat(rows.ringWidth)) } }
            .padding(-Self.gap)
    }
}

/// Tells which view of AppKit stands here, for what opens from a view.
private struct ViewSpot: NSViewRepresentable {
    let found: (NSView) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { found(view) }
}
