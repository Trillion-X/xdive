import Foundation
import ScreenLookMacChrome
import SwiftUI

/// What the panel shows: the tiles, what was typed, what is being made, what is running, and the card that is open.
@MainActor
public final class MomentMakerModel: ObservableObject {
    public enum Making: Equatable {
        case nothing
        case busy(String)
        case made(MomentItem)
        /// The words that gave nothing.
        case wrong(String)
    }

    enum Tile: Identifiable, Equatable {
        /// "Make it", with the words it would make.
        case make(String)
        case making(String)
        case made(MomentItem)
        /// The group is in the id, as one moment may stand in two of them.
        case moment(String, MomentItem)

        var id: String {
            switch self {
            case .make: return "make"
            case .making: return "making"
            case .made(let item): return "made/\(item.id)"
            case .moment(let group, let item): return "\(group)/\(item.id)"
            }
        }

        var item: MomentItem? {
            switch self {
            case .made(let item), .moment(_, let item): return item
            case .make, .making: return nil
            }
        }
    }

    struct Section: Identifiable, Equatable {
        var id: String
        var name: String
        var folded: Bool
        var tiles: [Tile]
    }

    /// What was thrown away last, and the line that says so.
    public struct Thrown: Equatable {
        var row: MomentValue
        var says: String
    }

    @Published public var typed = "" {
        didSet {
            guard typed != oldValue else { return }
            here = nil
            thrown = nil
            // Other words, another try.
            if case .wrong = making { making = .nothing }
            look()
        }
    }
    @Published public private(set) var groups: [MomentGroup] = []
    /// False until the first answer, so an empty panel isn't mistaken for "there is nothing".
    @Published public private(set) var looked = false
    /// What is running now. The app keeps this up to date.
    @Published public var running: [MomentItem] = [] { didSet { sayEscapeOnce(before: oldValue) } }
    @Published public private(set) var making = Making.nothing
    @Published public private(set) var listening = false
    /// The tile the keyboard is on.
    @Published public private(set) var here: String?
    @Published public private(set) var card: MomentCardModel?
    @Published public private(set) var saysEscape = false
    /// It can be brought back until they go on to something else.
    @Published public private(set) var thrown: Thrown?
    @Published private var folds: [String: Bool] = [:]
    @Published private var hearts: [String: Bool] = [:]
    /// Switched a moment ago, until the list says the same.
    @Published private var turned: [String: Bool] = [:]
    /// The ready-made ones that were on when the panel opened. They stand together at the top, and nothing moves there under
    /// the pointer of somebody who switches one.
    private var switchedOn: [String] = []
    private var isNew = true

    /// Where the tile stood that the card grew out of, in the panel. Not published: it only matters in the moment of the click.
    var tilePlaces: [String: CGRect] = [:]
    private(set) var grewFrom: CGRect?

    public let host: MomentMakerHost
    let rows: MomentMakerLook
    private let macLook: MacLook
    private let across: Int
    private let remember: UserDefaults
    private var finding: Task<Void, Never>?
    private var makingTask: Task<Void, Never>?
    private var going: Task<Void, Never>?
    private var turning: Task<Void, Never>?
    /// Cards that were changed and closed without Keep. Opening the same moment again goes on where it was.
    private var drafts: [String: MomentCardModel] = [:]

    private static let escapeWasSaid = "moment-maker.escape-was-said"

    public init(host: MomentMakerHost, look: MacLook = .current, remember: UserDefaults = .standard) {
        self.host = host
        self.macLook = look
        self.rows = look.rows(MomentMakerLook.self)
        self.across = look.rows(PictureTileLook.self).sizes.regular.across
        self.remember = remember
    }

    func settled() async {
        await turning?.value
        await going?.value
        await makingTask?.value
        await finding?.value
        await card?.settled()
    }

    // MARK: Finding

    private var words: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The panel is there again.
    func opened() {
        (isNew, thrown) = (true, nil)
        look()
    }

    /// Looks again. The app calls it when something was changed somewhere else; typing calls it by itself.
    public func look() {
        finding?.cancel()
        let asked = words
        finding = Task { @MainActor [weak self] in
            guard let found = await self?.host.find(.moments(asked)), let self, !Task.isCancelled else { return }
            groups = found
            foundFor = asked
            looked = true
            let items = found.flatMap(\.items)
            turned = turned.filter { id, on in items.contains { $0.id == id && $0.on != on } }
            guard isNew, asked.isEmpty else { return }
            isNew = false
            switchedOn = found.filter(\.isReadyMade).flatMap(\.items).filter { $0.on && $0.comes != nil }.map(\.id)
        }
    }

    /// What was typed, unless it is being made or was. It can always be made.
    private var makeable: String? {
        let words = self.words
        if words.isEmpty || making == .busy(words) { return nil }
        if case .made = making, madeFrom == words { return nil }
        return words
    }

    /// Making comes first when three words say what should happen, or when we have nothing for them: that must not be the end
    /// of the road. Otherwise it stands behind what was found, and Return plays the first of those.
    var mayMake: String? {
        guard let words = makeable, words.split(whereSeparator: \.isWhitespace).count >= 3 || (foundFor == words && groups.allSatisfy(\.items.isEmpty)) else { return nil }
        return words
    }

    private var madeFrom: String?
    /// The words the tiles are an answer to. While somebody types they are a moment behind.
    private var foundFor = ""

    var sections: [Section] {
        var first: [Tile] = []
        if let mayMake { first.append(.make(mayMake)) }
        switch making {
        case .busy(let words): first.append(.making(words))
        // Once nothing is typed any more, one that is kept stands where it belongs.
        case .made(let item): if !words.isEmpty || !groups.contains(where: { $0.items.contains { $0.id == item.id } }) { first.append(.made(item)) }
        case .nothing, .wrong: break
        }
        if !words.isEmpty {
            // What was found stands in one grid, each moment once, the best first.
            var seen = Set(first.compactMap(\.item?.id))
            let found = groups.flatMap { group in group.items.filter { seen.insert($0.id).inserted }.map { Tile.moment(group.id, $0) } }
            let last = mayMake == nil && foundFor == words ? makeable.map { [Tile.make($0)] } ?? [] : []
            return [Section(id: "found", name: "", folded: false, tiles: first + found + last)]
        }
        let on = MomentGroup(id: "on", name: rows.words.switchedOn, items: switchedOn.compactMap { id in groups.lazy.flatMap(\.items).first { $0.id == id } })
        let all = ([on] + groups).filter { !$0.items.isEmpty }.map { group in
            Section(id: group.id, name: group.name, folded: folds[group.id] ?? group.folded, tiles: group.items.map { .moment(group.id, $0) })
        }
        return first.isEmpty ? all : [Section(id: "first", name: "", folded: false, tiles: first)] + all
    }

    func fold(_ section: Section) { folds[section.id] = !section.folded }

    /// One quiet line under the field.
    var hint: String? {
        if saysEscape { return rows.words.escape }
        if case .wrong = making { return rows.words.madeWrong }
        return looked && sections.isEmpty ? rows.words.nothing : nil
    }

    /// How tall the panel has to be for the tiles of a search. Nil: nobody searches, or a card is open.
    func foundTall(_ wide: CGFloat, _ look: MacLook) -> CGFloat? {
        guard card == nil, !words.isEmpty, let tiles = sections.first?.tiles.count else { return nil }
        let tile = look.rows(PictureTileLook.self).sizes.regular, across = Double(tile.across)
        let picture = (Double(wide) - 2 * rows.panel.padding - (across - 1) * tile.gap) / across / tile.wideByTall
        let line = picture + tile.titleGap + Double(tile.titleLines) * (tile.title.size * 1.25).rounded() + tile.lineGap
        let says = thrown == nil && hint == nil ? 0 : rows.panel.gap + 2 * (rows.hint.size * 1.3).rounded()
        return CGFloat(2 * rows.panel.padding + rows.field.height + 2 * rows.panel.gap + says + (Double(tiles) / across).rounded(.up) * line)
    }

    // MARK: Playing, making, stopping

    func click(_ tile: Tile) {
        switch tile {
        case .make: make()
        case .making: break
        case .made(let item), .moment(_, let item):
            if item.id == "clip-the-last" { return change(tile) }
            guard let asks = item.asks else { return host.play(item.value, .now) }
            change(tile)
            card?.ask(asks)
        }
    }

    public func make() {
        guard let words = makeable else { return }
        makingTask?.cancel()
        making = .busy(words)
        makingTask = Task { @MainActor [weak self] in
            do {
                guard let row = try await self?.host.make(words, nil), let self, !Task.isCancelled else { return }
                let item = await keptIfItWaits(row)
                guard !Task.isCancelled else { return }
                madeFrom = words
                making = .made(item)
                // They asked for it to happen. If they went on to something else, it waits in its tile.
                if self.words == words, card == nil { host.play(item.value, .automatic) }
            } catch {
                guard !Task.isCancelled else { return }
                self?.making = .wrong(words)
            }
        }
    }

    /// "When I make a sale, make it rain money": they said when it should come, so it is kept, and from now on it does. The
    /// switch on its tile takes that back. One that has to know something more waits for that.
    private func keptIfItWaits(_ row: MomentValue) async -> MomentItem {
        var item = MomentItem(moment: row)
        guard let stands = await host.stands?(row), stands.comes != nil else { return item }
        (item.comes, item.asks) = (stands.comes, stands.asks)
        guard stands.asks == nil, let kept = try? await host.keep(.moment(row)) else { return item }
        look()
        return kept
    }

    /// The arrow, and Return in the field: makes what was typed, or plays the first thing that was found.
    public func go() {
        if mayMake != nil { return make() }
        guard foundFor == words else {
            // Return came before the answer. The first tile is still one of the words before.
            let asked = words
            going = Task { @MainActor [weak self] in
                await self?.finding?.value
                if let self, self.words == asked, foundFor == asked { go() }
            }
            return
        }
        if !words.isEmpty, let first = sections.first?.tiles.first { click(first) }
    }

    var canGo: Bool { mayMake != nil || (!words.isEmpty && sections.first?.tiles.first?.item != nil) }

    /// What is typed is being made right now.
    var isMaking: Bool { making == .busy(words) }

    public func stop(_ item: MomentItem? = nil) { host.stop(item?.id) }

    public func listen() {
        guard let hear = host.listen, !listening else { return }
        listening = true
        Task { @MainActor [weak self] in
            let heard = await hear()
            guard let self else { return }
            listening = false
            guard let heard, !heard.isEmpty else { return }
            if let card, !card.sending { card.said = heard } else { typed = heard }
        }
    }

    private func sayEscapeOnce(before: [MomentItem]) {
        if running.isEmpty {
            saysEscape = false
        } else if before.isEmpty, !remember.bool(forKey: Self.escapeWasSaid) {
            remember.set(true, forKey: Self.escapeWasSaid)
            saysEscape = true
        }
    }

    // MARK: Heart, change, send

    func isLoved(_ item: MomentItem) -> Bool { hearts[item.id] ?? item.loved }

    func love(_ item: MomentItem) {
        let loved = !isLoved(item)
        hearts[item.id] = loved
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The heart goes back when it could not be kept.
            if (try? await host.keep(.love(item.value, loved))) == nil { hearts[item.id] = !loved } else { look() }
        }
    }

    func isOn(_ item: MomentItem) -> Bool { turned[item.id] ?? item.on }

    /// From now on it comes by itself, or no longer.
    func turn(_ tile: Tile, _ on: Bool) {
        guard let item = tile.item else { return }
        if item.id == "clip-the-last" { return change(tile) }
        turned[item.id] = on
        turning = Task { @MainActor [weak self] in
            guard let self else { return }
            let now = try? await host.keep(.on(item.value, on))
            if let now, now.asks == nil {
                if case .made = tile, case .made = making { making = .made(now) }
                return look()
            }
            // The switch goes back: it couldn't be, or it has to know something first, such as whose birthday. Its card asks that.
            turned[item.id] = nil
            guard now != nil else { return }
            change(tile)
            card?.turn(true)
        }
    }

    /// Throws away what is theirs of the open one, and closes it. One line offers it back.
    public func throwAway() {
        guard let card, let leaves = card.stands?.leaves, let forget = host.forget else { return }
        let row = card.row
        let says = (leaves == .nothing ? rows.words.gone : rows.words.isReset).replacingOccurrences(of: "{name}", with: row["name"].words ?? "")
        turning = Task { @MainActor [weak self] in
            guard let canUndo = try? await forget(row, false), let self else { return }
            if self.card === card { closeCard() }
            drafts = drafts.filter { $0.value !== card }
            thrown = canUndo ? Thrown(row: row, says: says) : nil
            if case .made(let item) = making, item.id == row["id"].words { making = .nothing }
            look()
        }
    }

    public func bringBack() {
        guard let thrown, let forget = host.forget else { return }
        self.thrown = nil
        turning = Task { @MainActor [weak self] in
            _ = try? await forget(thrown.row, true)
            self?.look()
        }
    }

    func change(_ tile: Tile) {
        if let item = tile.item { change(item, from: tilePlaces[tile.id]) }
    }

    /// Opens the card of one. The app calls it when somebody wants to change one they saw somewhere else.
    public func change(_ item: MomentItem) { change(item, from: nil) }

    private func change(_ item: MomentItem, from place: CGRect?) {
        grewFrom = place
        thrown = nil
        // One that was left only for its videos is of no use once the moment is another.
        let draft = drafts[item.id].flatMap { ($0.isChanged && !$0.kept) || $0.row == item.value ? $0 : nil }
        card = draft ?? MomentCardModel(row: item.value, host: host, look: macLook) { [weak self] kept in
            self?.wasKept(item.id, kept)
        }
        drafts[item.id] = card
    }

    func send(_ tile: Tile) {
        change(tile)
        card?.startSending()
    }

    /// Opens a moment at the faces, for an app that has it from somewhere else.
    public func send(_ item: MomentItem) {
        change(item)
        card?.startSending()
    }

    public func closeCard() {
        guard let card else { return }
        card.close()
        card.stopSending()
        if !card.isChanged || card.kept, card.films.isEmpty { drafts = drafts.filter { $0.value !== card } }
        self.card = nil
    }

    private func wasKept(_ id: String, _ kept: MomentItem) {
        if case .made(let item) = making, item.id == id { making = .nothing }
        look()
    }

    // MARK: Keys

    /// Whether the panel used the key. Escape first stops what runs, then closes one thing after the other.
    @discardableResult
    public func press(_ key: MomentKey) -> Bool {
        if key == .escape, !running.isEmpty {
            stop()
            return true
        }
        if let card {
            if card.press(key) { return true }
            if key == .escape { closeCard() }
            return key == .escape
        }
        let tiles = sections.filter { !$0.folded }.flatMap(\.tiles)
        switch key {
        case .escape:
            if here != nil { here = nil } else if !typed.isEmpty { typed = "" } else { return false }
        case .take:
            if let tile = tiles.first(where: { $0.id == here }) { click(tile) } else { go() }
        case .up, .down, .left, .right:
            if here == nil, key != .down { return false }
            here = MomentWalk.next(key, from: here, lines: sections.filter { !$0.folded }.flatMap { MomentWalk.lines(of: $0.tiles.map(\.id), across: across) })
        case .tab: return false
        }
        return true
    }
}

/// The wheel round the pointer. The app opens it while its shortcut is held, tells it where the pointer is, and says when
/// the shortcut is let go. Nothing here watches the mouse or the keyboard.
@MainActor
public final class MomentWheelModel: ObservableObject {
    public let items: [MomentItem]
    @Published public private(set) var pointed: Int?
    /// Whom the next one goes to. Nil: it plays here.
    public let friend: MomentFriend?
    private let host: MomentMakerHost
    private let rows: MomentMakerLook.Wheel

    private let start: CGSize
    private var stirred = false

    /// `start`: how far the pointer is from the wheel's middle when it opens, down is more. Zero, unless an edge was near.
    public init(items: [MomentItem], host: MomentMakerHost, start: CGSize = .zero, to friend: MomentFriend? = nil, look: MacLook = .current) {
        let rows = look.rows(MomentMakerLook.self).wheel
        self.friend = friend
        self.rows = rows
        self.items = Array(items.prefix(rows.most))
        self.start = start
        self.host = host
    }

    public var item: MomentItem? { pointed.map { items[$0] } }

    /// How far the pointer is from the wheel's middle, down is more. Nothing is chosen until the pointer has moved.
    public func move(to offset: CGSize) {
        stirred = stirred || hypot(offset.width - start.width, offset.height - start.height) > rows.stir
        guard stirred else { return }
        let next = MomentWheelMath.pointed(offset, count: items.count, middle: rows.middle)
        if next != pointed { pointed = next }
    }

    /// Plays what the pointer is on, where the pointer is. In the middle nothing happens. Says whether something plays.
    @discardableResult
    public func letGo(at pointer: CGPoint) -> Bool {
        guard let item else { return false }
        host.play(item.value, .at(pointer))
        return true
    }

    /// The numbers 1 to 8.
    @discardableResult
    public func number(_ number: Int, at pointer: CGPoint) -> Bool {
        guard items.indices.contains(number - 1) else { return false }
        pointed = number - 1
        return letGo(at: pointer)
    }
}
