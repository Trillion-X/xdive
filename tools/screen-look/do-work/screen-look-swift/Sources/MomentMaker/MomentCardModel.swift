import AppKit
import ScreenLookMacChrome
import SwiftUI

/// One moment being changed: its row, the sentence that says what it does, the word that is open, what is tried on right
/// now, and every step back. Nothing is kept until the person says Keep.
@MainActor
public final class MomentCardModel: ObservableObject {
    /// The place of a step that isn't there yet: "And then…".
    public static let after = "do.+"

    @Published public private(set) var row: MomentValue
    @Published public private(set) var sentence: [MomentWord] = []
    /// Its icon, name, group and colour. Empty when the host has none.
    @Published public private(set) var head: [MomentWord] = []
    /// What it waits for, whether it is on, and whether it is kept as it is here. Nil: the host doesn't say, or not yet.
    @Published public private(set) var stands: MomentStanding?
    /// The row with the choice under the pointer in it. It is as it was when the pointer leaves.
    @Published public private(set) var trying: MomentValue?
    /// The `at` of the word whose picker is open.
    @Published public private(set) var open: String?
    /// The strip of the open word, when it is a part of a video or a sound.
    @Published var strip: ClipStripModel?
    /// The `at` of the word the keyboard is on.
    @Published public private(set) var word: String?
    @Published public private(set) var choices: [MomentGroup] = [] { didSet { across = howManyAcross() } }
    /// How many choices stand beside each other.
    @Published private(set) var across = 1
    /// The room for the card, from edge to edge.
    var wide: CGFloat = 0 { didSet { if wide != oldValue { across = howManyAcross() } } }
    /// The choice the keyboard is on.
    @Published public private(set) var here: String?
    @Published public var search = "" { didSet { if search != oldValue { find() } } }
    /// The plain words in the field: "slower, and with my dog".
    @Published public var said = ""
    @Published public private(set) var changing = false
    @Published public private(set) var wrong = false
    @Published public private(set) var exact = false
    @Published public private(set) var kept = false
    @Published public private(set) var sending = false
    @Published public private(set) var friends: [MomentFriend]?
    /// The face or the video the pointer or the keyboard is on.
    @Published public private(set) var pointed: String?
    @Published public private(set) var onTheWay: Set<String> = []
    @Published public private(set) var answers: [String: MomentAnswer] = [:]
    /// What became of each video of this very row: how far it is, its file, or why there is none.
    @Published public private(set) var films: [String: Film] = [:]

    public enum Film: Equatable, Sendable { case making(Double), made(URL), wrong(String) }

    let host: MomentMakerHost
    /// What the person has copied. Only looked at when a picker that takes pictures opens.
    var clipboard = MomentClipboard.system
    let look: MomentMakerLook
    private let menuRow: MenuRowLook
    private let colours: [MomentItem]
    private let symbols: [MomentItem]
    private var back: [MomentValue] = []
    private var forth: [MomentValue] = []
    /// Changes wait for each other, so two quick clicks are two changes and none is lost.
    private var work: Task<Void, Never>?
    private var tryingOn: Task<Void, Never>?
    private var finding: Task<Void, Never>?
    private let whenKept: (MomentItem) -> Void
    /// The word it has to know before it can come. Whatever is put there switches it on.
    private var asked: String?
    private var filming: [String: (number: Int, began: Date, work: Task<Void, Never>)] = [:]
    private var lastFilm: (number: Int, work: Task<Void, Never>)?
    /// Share was pressed, and the video for it is being made.
    var wantsShare = false
    /// Where each video stands, for the share list to open from.
    let spots = NSMapTable<NSString, NSView>.strongToWeakObjects()
    /// Opens the share list for a file. False: nobody can see the view.
    var share: (URL, NSView) -> Bool

    public init(row: MomentValue, host: MomentMakerHost, look: MacLook = .current, whenKept: @escaping (MomentItem) -> Void = { _ in }) {
        self.row = row
        self.host = host
        let maker = look.rows(MomentMakerLook.self)
        self.look = maker
        menuRow = look.rows()
        colours = look.rows(SymbolColourLook.self).colours.map { MomentItem(id: $0.value, name: $0.name, value: .words($0.value)) }
        symbols = look.rows(SymbolColourLook.self).symbols.map { MomentItem(id: $0.value, name: $0.name, value: .words("symbol:" + $0.value)) }
        self.whenKept = whenKept
        share = { [inFinder = maker.words.inFinder] in ShareList.open([$0], from: $1, inFinder: inFinder) != nil }
        queue { card in
            await card.read()
            // A clip opens on its first frame. Sound waits for a press.
            if card.open == nil, card.host.part != nil, card.row.oneVideo != nil { card.show(Self.cutAt) }
        }
    }

    private func read() async {
        sentence = await host.read(row)
        if let look = host.head { head = await look(row) }
        await lookHowItStands()
    }

    private func lookHowItStands() async {
        if let ask = host.stands { stands = await ask(row) }
    }

    /// The symbol's name when an icon is one: `symbol:star.fill`.
    static func symbol(in icon: String?) -> String? { icon.flatMap { $0.hasPrefix("symbol:") ? String($0.dropFirst(7)) : nil } }

    /// What the big picture shows now.
    public var shown: MomentValue { trying ?? row }
    public var canUndo: Bool { !back.isEmpty }
    public var canRedo: Bool { !forth.isEmpty }
    public var isChanged: Bool { !back.isEmpty }
    /// Whether Keep has anything to do.
    var hasToKeep: Bool { host.stands == nil || stands.map { !$0.isKept } ?? isChanged }
    /// What the button under the sentence adds: one more step.
    var thenWord: MomentWord { MomentWord(look.words.then, at: Self.after, kind: "step") }
    var openWord: MomentWord? {
        open == Self.after ? thenWord : (head + sentence).first { $0.at != nil && $0.at == open } ?? (open == Self.cutAt ? cutWord : nil)
    }
    /// Whether the word that is open stands above the sentence.
    var opensHead: Bool { open != nil && head.contains { $0.at == open } }
    var openKind: MomentMakerLook.Picker.Kind? { openWord.map(look.picker.kind(of:)) }
    /// Waits until every change so far is done.
    func settled() async {
        await work?.value
        await tryingOn?.value
        await finding?.value
    }

    private func queue(_ step: @escaping @MainActor (MomentCardModel) async -> Void) {
        let before = work
        work = Task { @MainActor [weak self] in
            await before?.value
            guard let self else { return }
            await step(self)
        }
    }

    // MARK: A word and its picker

    public func toggle(_ at: String) {
        open == at ? close() : show(at)
    }

    public func close() {
        leave()
        open = nil
        choices = []
        here = nil
        exact = false
        strip?.stop()
        strip = nil
    }

    /// Opens the word that has to be filled in first, unless it is.
    public func ask(_ at: String) {
        queue { card in
            guard card.open == nil, let word = card.sentence.first(where: { $0.at == at }), (word.value.words ?? "").isEmpty else { return }
            card.show(at)
        }
    }

    private func show(_ at: String) {
        close()
        open = at
        word = at
        if search.isEmpty { find() } else { search = "" }
        if openKind?.as == .part { openStrip() }
    }

    private func find() {
        finding?.cancel()
        guard let word = openWord, let at = word.at else { return }
        // A piece that brings its own choices needs nobody to look for them.
        if !word.choices.isEmpty {
            choices = [MomentGroup(id: "", name: "", items: word.choices.map { MomentItem(id: $0.name, name: $0.name, value: $0.value, box: $0.box) })]
            return
        }
        guard let shape = openKind?.as, shape != .slider, shape != .words, shape != .part else { return }
        if shape == .colours {
            choices = [MomentGroup(id: "", name: "", items: colours)]
            return
        }
        let asked = MomentSearch.choices(kind: word.kind ?? "", words: search, row: row, at: at)
        finding = Task { @MainActor [weak self] in
            guard let found = await self?.host.find(asked), let self, !Task.isCancelled else { return }
            var groups = found
            if openKind?.symbols == true {
                let words = search.lowercased()
                let fitting = words.isEmpty ? symbols : symbols.filter { $0.name.lowercased().contains(words) }
                if !fitting.isEmpty { groups.insert(MomentGroup(id: "symbols", name: look.words.symbols, items: fitting), at: 0) }
            }
            if openKind?.emoji == true {
                let emoji = MomentEmoji.items(search)
                if !emoji.isEmpty { groups.append(MomentGroup(id: "emoji", name: look.words.emoji, items: emoji)) }
            }
            choices = groups
        }
    }

    /// Names keep their room: as many as fit without cutting one short, and never more than the kind's row says.
    private func howManyAcross() -> Int {
        guard let kind = openKind else { return 1 }
        guard kind.as == .rows, wide > 0 else { return kind.across }
        let font = NSFont.systemFont(ofSize: CGFloat(menuRow.label.size), weight: .semibold)
        let longest = choices.flatMap(\.items).map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let sign = (kind.symbol == nil ? 0 : menuRow.symbol.frame + menuRow.spacing) + (menuRow.checkmark == nil ? 0 : 14 + menuRow.spacing)
        let one = longest + CGFloat(2 * menuRow.horizontalPadding + menuRow.trailingGap + menuRow.spacing + sign)
        return min(kind.across, max(1, Int((wide + CGFloat(look.picker.columnGap)) / (one + CGFloat(look.picker.columnGap)))))
    }

    // MARK: Trying on, and taking

    /// The pointer or the keyboard rests on a choice: the big picture shows the moment with it. Nil: it left.
    public func rest(on item: MomentItem?) {
        leave()
        guard let item else { return }
        if openKind?.softly != true { tryOn(item.value) }
    }

    private var soft: MomentItem?

    private func leave() {
        tryingOn?.cancel()
        trying = nil
        if let soft { host.stop(soft.id) }
        soft = nil
    }

    /// Shows the row with this value in the open place, without taking it.
    public func tryOn(_ value: MomentValue) {
        guard let at = open else { return }
        tryingOn?.cancel()
        tryingOn = Task { @MainActor [weak self] in
            guard let self else { return }
            let next = try? await self.host.put(self.row, at, value)
            if let next, !Task.isCancelled { self.trying = next }
        }
    }

    public func take(_ item: MomentItem) {
        if openKind?.softly == true, host.isTheirs() {
            soft = item
            host.play(item.value, .softly)
        }
        take(item.value)
    }

    /// Puts this value in the open place, for good. The picker stays, so a person can go on trying.
    public func take(_ value: MomentValue) {
        guard let at = open else { return }
        change(from: at) { card in try await card.host.put(card.row, at, value) }
        if at == Self.after { close() }
    }

    public func takeOut() {
        take(.none)
        close()
    }

    /// Their own file or a picture they copied, kept and then taken.
    public func bring(_ own: MomentKeep) {
        guard let at = open else { return }
        change(from: at) { card in
            let item = try await card.host.keep(own)
            return try await card.host.put(card.row, at, item.value)
        }
    }

    /// Plain words: "slower, and with my dog".
    public func say() {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !changing else { return }
        close()
        changing = true
        change(from: nil) { card in
            defer { card.changing = false }
            let next = try await card.host.make(words, card.row)
            card.said = ""
            return next
        }
    }

    private func change(from at: String?, _ make: @escaping @MainActor (MomentCardModel) async throws -> MomentValue) {
        wrong = false
        queue { card in
            do {
                let next = try await make(card)
                guard next != card.row else { return card.settle() }
                card.back.append(card.row)
                card.forth = []
                await card.show(next, from: at)
            } catch {
                card.wrong = true
                card.settle()
            }
        }
    }

    /// The choice that was tried on is now the row itself, or it never came to be.
    private func settle() {
        tryingOn?.cancel()
        trying = nil
    }

    private func show(_ next: MomentValue, from at: String?) async {
        let before = Set(sentence.compactMap(\.at))
        filming.keys.forEach(stopFilm)
        films = [:]
        wantsShare = false
        row = next
        kept = false
        settle()
        await read()
        if at != nil, at == asked { switchIt(true) }
        if let strip, let word = openWord {
            let cut = Self.cut(word.value)
            strip.set(from: cut.from, to: cut.to)
        }
        // "I say …" brings a word of its own to fill in. It opens by itself, as it is what comes next.
        if let at, at != Self.after, open == at,
           let new = sentence.first(where: { word in word.at.map { $0.hasPrefix(at + ".") && !before.contains($0) } ?? false })?.at {
            show(new)
        } else if let open, open != Self.after, openWord == nil {
            // The word that was open is gone from the sentence.
            close()
        }
    }

    // MARK: Back and forth

    public func undo() { turn(\.back, \.forth) }
    public func redo() { turn(\.forth, \.back) }

    private func turn(_ from: ReferenceWritableKeyPath<MomentCardModel, [MomentValue]>, _ to: ReferenceWritableKeyPath<MomentCardModel, [MomentValue]>) {
        queue { card in
            guard let next = card[keyPath: from].popLast() else { return }
            card[keyPath: to].append(card.row)
            card.wrong = false
            await card.show(next, from: nil)
        }
    }

    // MARK: Keep, try, send

    public func tryIt() { host.play(shown, .now) }

    public func keep() {
        wrong = false
        queue { card in
            do {
                let item = try await card.host.keep(.moment(card.row))
                // It may come back with an id of its own.
                card.row = item.value
                card.kept = true
                card.whenKept(item)
                await card.lookHowItStands()
            } catch { card.wrong = true }
        }
    }

    /// From now on it comes by itself, or no longer. One that has to know something before that asks it, and the answer
    /// switches it on.
    public func turn(_ on: Bool) {
        asked = nil
        switchIt(on)
    }

    private func switchIt(_ on: Bool) {
        guard !on || row["id"].words != "clip-the-last" || isTheirs() else { return }
        wrong = false
        if !on || stands?.asks == nil { stands?.on = on }
        queue { card in
            do {
                let item = try await card.host.keep(.on(card.row, on))
                if let asks = item.asks {
                    card.asked = asks
                    if card.open != asks { card.show(asks) }
                } else {
                    // What was changed was kept with it.
                    if on { (card.row, card.kept) = (item.value, card.isChanged) }
                    card.whenKept(item)
                }
            } catch { card.wrong = true }
            // They may have pressed it again meanwhile. Then that one's answer counts.
            if card.stands?.on == on || card.wrong || card.asked != nil { await card.lookHowItStands() }
        }
    }

    public func startSending() {
        close()
        sending = true
        lookForFriends()
    }

    /// Somebody came or left.
    public func lookForFriends() {
        guard sending else { return }
        guard let find = host.friends else { return pointed = pointed ?? videos.first?.id }
        queue { card in
            let friends = await find()
            card.friends = friends
            if !(friends.map(\.id) + card.videos.map(\.id)).contains(where: { $0 == card.pointed }) { card.pointed = friends.first?.id }
        }
    }

    public func stopSending() { sending = false }

    public func rest(on friend: MomentFriend) { pointed = friend.id }
    public func rest(on video: MomentVideo) { pointed = video.id }

    /// The line over the faces: what a click does, what it has done, or why there is no video.
    var line: String? {
        if let friend = friends?.first(where: { $0.id == pointed }) { return friend.says }
        if videos.contains(where: { $0.id == pointed }) {
            return switch pointed.flatMap({ films[$0] }) {
            case .wrong(let why)?: why
            case .making?: look.words.making
            case .made?: look.words.filmReady
            case nil: look.words.filmSays
            }
        }
        return friends.map { $0.isEmpty ? look.words.nobody : look.words.sendTo }
    }

    /// One click sends. Somebody who has it on the way isn't sent it twice.
    public func send(to friend: MomentFriend) {
        guard isTheirs() else { return }
        guard onTheWay.insert(friend.id).inserted else { return }
        pointed = friend.id
        answers[friend.id] = nil
        let row = self.row
        Task { @MainActor [weak self] in
            if await self?.host.send(row, friend) == false { self?.heard(friend.id, nil) }
        }
    }

    /// An answer, now or an hour later. Nil: there is nothing to say any more.
    public func heard(_ friend: String, _ answer: MomentAnswer?) {
        onTheWay.remove(friend)
        answers[friend] = answer
    }

    /// What leaves the maker leaves it by the person's own press. An AI that clicks here hears why nothing happens.
    func isTheirs() -> Bool {
        if host.isTheirs() { return true }
        host.note?(look.words.notAnAI)
        return false
    }

    // MARK: Videos

    var videos: [MomentVideo] { host.film == nil ? [] : ownVideo.map { [$0] } ?? look.videos.kinds }

    func filmIs(_ video: MomentVideo) -> String { look.words.filmIs.replacingOccurrences(of: "{name}", with: row["name"].words ?? video.name) }

    /// Opens the system's list at the Share button. False: nobody can see it.
    @discardableResult func shareHere(_ file: URL) -> Bool { spots.object(forKey: "share").map { share(file, $0) } ?? false }

    /// A click makes it, a click while it is made stops it, and a click on one that is there shares it.
    public func film(_ video: MomentVideo) {
        guard let film = host.film, isTheirs() else { return }
        let id = video.id
        pointed = id
        switch films[id] {
        case .making:
            // The second half of a double click stops nothing.
            if let began = filming[id]?.began, began.timeIntervalSinceNow < -0.6 { stopFilm(id) }
            return
        case .made(let file) where FileManager.default.fileExists(atPath: file.path):
            _ = spots.object(forKey: id as NSString).map { share(file, $0) }
            return
        default: break
        }
        let (row, note, number, before) = (row, host.note, (lastFilm?.number ?? 0) + 1, lastFilm?.work)
        let quiet = filmIs(video)
        films[id] = .making(0)
        let work = Task { @MainActor [weak self] in
            // One after the other: each of them takes all the Mac can give.
            await before?.value
            guard !Task.isCancelled else { return }
            let end: Film
            do {
                end = .made(try await film(row, video) { [weak self] in self?.went(id, number, $0) })
            } catch { end = .wrong(error.localizedDescription) }
            guard !Task.isCancelled else { return }
            if case .wrong = end { self?.wantsShare = false }
            if self?.filming[id]?.number == number {
                self?.filming[id] = nil
                self?.films[id] = end
            }
            // Whoever waited here gets the share list at once. Anybody else finds one line, and the file where it says.
            if case .made(let file) = end, self?.hand(file, id) != true { note?(quiet) }
        }
        filming[id] = (number, Date(), work)
        lastFilm = (number, work)
    }

    private func stopFilm(_ id: String) {
        filming.removeValue(forKey: id)?.work.cancel()
        films[id] = nil
    }

    private func went(_ id: String, _ number: Int, _ done: Double) {
        guard filming[id]?.number == number, case .making(let was) = films[id], done >= was + 0.01 else { return }
        films[id] = .making(min(1, done))
    }

    private func hand(_ file: URL, _ id: String) -> Bool {
        if wantsShare, id == look.videos.own.id {
            wantsShare = false
            return shareHere(file)
        }
        guard sending, let view = spots.object(forKey: id as NSString) else { return false }
        // Somebody is picking for another video. This one says that it is there.
        return ShareList.isOpen.value || share(file, view)
    }

    // MARK: Keys

    /// Whether the card used the key.
    func press(_ key: MomentKey) -> Bool {
        if sending { return pressSending(key) }
        if open != nil { return pressPicking(key) }
        let words = (head + sentence).compactMap(\.at) + [Self.after]
        switch key {
        case .left where said.isEmpty, .right where said.isEmpty, .tab:
            let at = word.flatMap(words.firstIndex(of:))
            word = words[at.map { ($0 + (key == .left ? words.count - 1 : 1)) % words.count } ?? (key == .left ? words.count - 1 : 0)]
        case .down where word == nil: word = words.first
        case .take where !said.isEmpty: say()
        case .take, .down:
            guard let word else { return false }
            show(word)
        default: return false
        }
        return true
    }

    private func pressPicking(_ key: MomentKey) -> Bool {
        guard let kind = openKind else { return false }
        if key == .escape {
            close()
            return true
        }
        // The strip's handles take their own keys.
        if kind.as == .part {
            if key == .take { close() }
            return key == .take
        }
        if kind.as == .slider {
            switch key {
            case .left, .right: nudge(key == .left ? -1 : 1)
            case .tab: exact.toggle()
            case .take: close()
            default: return false
            }
            return true
        }
        let items = choices.flatMap(\.items)
        if key == .take {
            guard let item = items.first(where: { $0.id == here }) else { return false }
            take(item)
            return true
        }
        // Left and right belong to the text while somebody types.
        if here == nil, key != .down { return false }
        // The first key starts at what is chosen now, as a menu does.
        let chosen = here == nil ? items.first { $0.value == openWord?.value }?.id : nil
        here = chosen ?? MomentWalk.next(key, from: here, lines: choices.flatMap { MomentWalk.lines(of: $0.items.map(\.id), across: across) })
        rest(on: items.first { $0.id == here })
        return true
    }

    private func pressSending(_ key: MomentKey) -> Bool {
        let friends = friends ?? []
        switch key {
        case .escape: stopSending()
        case .take:
            friends.first { $0.id == pointed }.map(send(to:))
            videos.first { $0.id == pointed }.map(film)
        default:
            let lines = [friends.map(\.id), videos.map(\.id)].flatMap { MomentWalk.lines(of: $0, across: look.faces.across) }
            pointed = MomentWalk.next(key, from: pointed, lines: lines) ?? pointed
        }
        return true
    }

    // MARK: The slider

    /// The slider of the open word, or nil when it has none.
    var scale: MomentScale? {
        guard let word = openWord, let least = word.least, let most = word.most else { return nil }
        return MomentScale(least: least, most: most)
    }

    private func nudge(_ direction: Double) {
        guard let scale else { return }
        // "One for every dollar" and "until it ends" are no numbers. The slider then starts at its low end.
        let now = openWord?.value.number ?? scale.least
        var next = scale.value(at: scale.place(of: now) + direction / 20)
        // At the low end a twentieth of the way can be less than one whole coin.
        if next == now { next = min(scale.most, max(scale.least, now + direction * (scale.whole ? 1 : 0.01))) }
        take(.number(next))
    }
}
