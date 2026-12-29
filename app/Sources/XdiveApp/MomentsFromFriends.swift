import AppKit
import MomentMaker
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient

/// Moments to and from the people in the room. The service knows the rules: who may, for how long, what waits. Here the rooms
/// are listened to, and a person sees who asks, whose moment plays, and how to stop it.
@MainActor final class MomentFriends: ObservableObject {
    /// One friend asks. Nothing of the moment is seen or heard before the yes.
    struct Card: Equatable {
        struct Choice: Equatable, Identifiable { var id, words: String; var isMain, isNo: Bool }
        var from, by, words: String
        /// The game it asks to, when it asks to one. A friend's moment and their game are two cards.
        var game: String?
        /// What the card said when it was pressed: a yes is only for that.
        var shown: Int
        /// What a yes lets in, in words.
        var covers: [String]
        var choices: [Choice]
    }
    struct Playing: Equatable { var key, from, by, stop, stopAll: String }
    struct Back: Equatable { var from, name, words: String; var items: [MomentItem] }

    @Published private(set) var cards: [Card] = [] { didSet { if cards != oldValue { panel.show(self) } } }
    @Published private(set) var playing: [Playing] = [] { didSet { if playing != oldValue { panel.show(self) } } }
    @Published private(set) var back: Back? { didSet { if back != oldValue { panel.show(self) } } }
    let panel = FriendPanel()
    /// It owns this. Whatever runs later holds on to `moments`, never only to this.
    /// Also read by what a game says (`MomentGames.swift`).
    unowned let moments: Moments
    private var rooms: [RoomVideoSender] = []
    @Published private(set) var people: [RoomFriend] = []
    /// The game with friends that is on (MomentGames.swift).
    var game: Game?
    /// What a game says to one connection (`room/id`). A test writes it down.
    lazy var tellRoom: (String, [String: Any], String) -> Void = { [unowned self] in tell($0, $1, lane: $2) }
    private var looking: Task<Void, Never>?
    private var leaving: Task<Void, Never>?
    private var told: NSObject?
    /// What was sent from where, so that its answers show there: the friend, or everybody. It goes with the last answer.
    private(set) var sent: [String: (whom: String, left: Int)] = [:]
    /// Who is in a room, with a connection that was checked. A test says it itself.
    var here: (RoomVideoSender) -> [RoomVideoSender.Friend] = { $0.friends }
    /// Whether this person is in that room. A test says it itself.
    var isIn: (RoomVideoSender) -> Bool = { $0.openRoomID != nil }

    init(_ moments: Moments) { self.moments = moments }

    // MARK: - The rooms

    /// Listens to these rooms. An id is good in one room only, so the service gets the room with it.
    func meet(_ rooms: [RoomVideoSender]) {
        self.rooms = rooms
        for room in rooms {
            room.onMoment = { [weak moments] in
                // A game talks many times a second, and only its players are heard.
                if $2["say"] as? String == "game" {
                    moments?.friends.heard(game: $2, on: "\($0)/\($1)")
                    return
                }
                // Whoever sent it may have been checked just now. Somebody the service doesn't know is nobody to it.
                moments?.friends.tellWhoIsHere(again: false)
                moments?.tell("moment:heard", ["from": "\($0)/\($1)", "message": $2])
            }
            room.onFriends { [weak moments] in moments?.friends.look() }
        }
        look()
    }

    /// Many come at once when a room opens. They are told once, when their connections were checked.
    private func look() {
        looking?.cancel()
        looking = Task { [weak moments] in
            for wait in [300, 1500, 5000] {
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled, let moments else { return }
                moments.friends.tellWhoIsHere(again: false)
            }
        }
    }

    /// In no room is another thing than alone in one: only from there on is somebody who comes, or goes, news.
    func tellWhoIsHere(again: Bool = true) {
        let open = rooms.filter { isIn($0) || !here($0).isEmpty }
        let friends = open.flatMap { room in here(room).map { RoomFriend(id: $0.id, name: $0.name.isEmpty ? "Guest" : $0.name, watches: room === rooms.first) } }
        if friends != self.people { self.people = friends }
        let list = open.flatMap { room in
            // Only who is in this person's own room, the first of the two, sees what is shared there.
            here(room).map { ["id": "\(room.openRoomID ?? "")/\($0.id)", "name": $0.name, "key": $0.key ?? NSNull(), "may": $0.may, "watches": room === rooms.first] as [String: Any] }
        }
        let people: NSObject = open.isEmpty ? NSNull() : list as NSArray
        guard !rooms.isEmpty, again || told != people else { return }
        told = people
        let maySend = rooms.contains { $0.openRoomID != nil && !here($0).isEmpty && $0.maySendMoments }
        moments.tell("moment:people", ["people": people, "may_send": maySend])
        moments.madeMaker?.card?.lookForFriends()
    }

    // MARK: - From the service

    func hear(_ type: String, _ message: [String: Any]) {
        let word = { (name: String) in message[name] as? String ?? "" }
        switch type {
        case "moment:tell":
            guard let to = message["to"] as? String, let letter = message["message"] as? [String: Any] else { return }
            tell(to, letter, lane: "control")
        case "moment:game": moments.begin(game: message)
        case "moment:game-left": moments.stage?.left(id: word("id"), name: word("name"))
        case "moment:game-stop": moments.take(away: [word("id")])
        case "moment:card":
            let covers = (message["covers"] as? [[String: Any]] ?? []).compactMap { $0["words"] as? String }
            let choices = (message["choices"] as? [[String: Any]] ?? []).map {
                Card.Choice(id: $0["id"] as? String ?? "", words: $0["words"] as? String ?? "", isMain: $0["main"] as? Bool == true, isNo: $0["no"] as? Bool == true)
            }
            let card = Card(from: word("from"), by: word("by"), words: word("words"), game: message["game"] as? String, shown: message["shown"] as? Int ?? 0, covers: covers, choices: choices)
            if let at = cards.firstIndex(where: { $0.from == card.from && $0.game == card.game }) { cards[at] = card } else { cards.append(card) }
        case "moment:card-gone": cards.removeAll { $0.from == word("from") && $0.game == message["game"] as? String }
        case "moment:answer": answered(message)
        case "moment:back":
            let rows = message["rows"] as? [Any] ?? []
            let one = Back(from: word("from"), name: word("name"), words: word("words"), items: rows.map { MomentItem(moment: MomentValue(any: $0)) })
            back = one
            leaving?.cancel()
            leaving = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(message["ms"] as? Int ?? 0))
                if !Task.isCancelled, self?.back == one { self?.back = nil }
            }
        default: break
        }
    }

    /// Only here, where it was sent from, and in the menu's line when that isn't open any more.
    private func answered(_ message: [String: Any]) {
        let (id, words) = (message["id"] as? String ?? "", message["words"] as? String ?? "")
        guard let (whom, left) = sent[id] else { return }
        if message["last"] as? Bool == true { sent[id] = left > 1 ? (whom, left - 1) : nil }
        if moments.makerOpen, let card = moments.madeMaker?.card, card.sending {
            card.heard(whom, words.isEmpty ? nil : MomentAnswer(words, plays: message["answer"] as? String == "playing"))
        } else if !words.isEmpty {
            moments.app.note(words)
        }
    }

    private func tell(_ connection: String, _ letter: [String: Any], lane: String) {
        guard let cut = connection.lastIndex(of: "/") else { return }
        rooms.first { $0.openRoomID == String(connection[..<cut]) }?.tell(letter, to: String(connection[connection.index(after: cut)...]), lane: lane)
    }

    // MARK: - Asked, playing, stopped

    func answer(_ card: Card, _ choice: Card.Choice) {
        cards.removeAll { $0.from == card.from && $0.game == card.game }
        moments.tell("moment:answer", ["from": card.from, "shown": card.shown, "choice": choice.id])
    }

    func began(_ key: String, _ from: [String: Any]?) {
        guard let from, !playing.contains(where: { $0.key == key }) else { return }
        let word = { (name: String) in from[name] as? String ?? "" }
        back = nil
        playing.append(Playing(key: key, from: word("id"), by: word("by"), stop: word("stop"), stopAll: word("stop_all")))
    }

    /// What still runs.
    func runs(_ keys: [String]) {
        if playing.contains(where: { !keys.contains($0.key) }) { playing.removeAll { !keys.contains($0.key) } }
    }

    func stop() { moments.stop() }

    /// It goes at once, and their next one asks again.
    func stopEverything(from friend: String) {
        moments.take(away: playing.filter { $0.from == friend }.map(\.key))
        cards.removeAll { $0.from == friend }
        moments.tell("moment:stop-from", ["from": friend])
    }

    // MARK: - Sending

    static let everybody = "everybody"

    /// Whoever is in the room, and everybody at once when there is more than one.
    func faces() async -> [MomentFriend] {
        let moments = moments
        guard let answer = try? await moments.app.ask(["op": "moments_people"], 4), let people = answer["people"] as? [[String: Any]] else { return [] }
        let friends = people.compactMap { one -> MomentFriend? in
            guard let id = one["id"] as? String, let name = one["name"] as? String else { return nil }
            return MomentFriend(id: id, name: name, faces: [id], says: one["says"] as? String ?? "")
        }
        guard friends.count > 1 else { return friends }
        return friends + [MomentFriend(id: Self.everybody, name: "Everybody here", faces: friends.map(\.id), says: "Everybody is asked first")]
    }

    func send(_ value: MomentValue, to friend: MomentFriend) async -> Bool {
        let moments = moments
        // A game calls everybody by a name, the person who starts it too.
        var question: [String: Any] = ["op": "moments_send", "row": value.any, "me": moments.app.facts()["my_name"] ?? ""]
        if friend.id != Self.everybody { question["to"] = [friend.id] }
        do {
            let answer = try await moments.app.ask(question, 8)
            if let id = answer["id"] as? String { sent[id] = (friend.id, (answer["to"] as? [Any])?.count ?? 1) }
            return true
        } catch BrainControlSocketError.serverError(let why) {
            moments.app.note(why)
        } catch {
            moments.app.note("xdive can’t reach its service right now")
        }
        return false
    }

    /// From the wheel: to the one friend who is here, or the faces to choose from.
    func send(_ item: MomentItem) {
        Task { [moments] in
            let here = await faces()
            if here.count == 1 {
                if await send(item.value, to: here[0]) { moments.app.note("On its way to \(here[0].name)") }
                return
            }
            moments.makerOpen = true
            moments.maker.send(item)
            moments.app.openMenu()
        }
    }

    /// The wheel, with the friend chosen: a click sends.
    func sendOneBack() {
        guard let whom = back else { return }
        back = nil
        let friend = MomentFriend(id: whom.from, name: whom.name, faces: [whom.from], says: "")
        var host = moments.host
        host.play = { [weak moments] row, _ in Task { _ = await moments?.friends.send(row, to: friend) } }
        moments.wheel.open(whom.items, host: host, to: friend) { [weak moments] in moments?.settle() }
        moments.settle()
    }
}

/// Where a friend's card stands: a small panel under xDive's icon, over everything that plays. It never takes the keys,
/// so whoever types goes on typing, and it goes to a corner when the words they write are under it.
@MainActor final class FriendPanel {
    private(set) var panel: NSPanel?
    /// A test leaves it where nobody sees it.
    var show: (NSPanel) -> Void = { $0.orderFrontRegardless() }
    var screen: () -> CGRect? = {
        let pointer = NSEvent.mouseLocation
        return (NSScreen.screens.first { $0.frame.contains(pointer) } ?? .main)?.visibleFrame
    }
    /// The field somebody types in now, in AppKit's points.
    var typing: () -> CGRect? = {
        guard let front = NSWorkspace.shared.frontmostApplication, let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let app = AXNode.application(pid: front.processIdentifier)
        // A program that hangs is not waited for.
        AXUIElementSetMessagingTimeout(app.element, 0.1)
        guard let node = app.focused, AXNode.textRoles.contains(node.role ?? ""), let frame = node.frame else { return nil }
        return CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
    }
    /// xDive's icon in the menu bar.
    var icon: () -> CGRect? = { RoomMessageToastController.shared.icon() }
    private var spot = 0

    static let edge: CGFloat = 12
    /// The room for the shadow around the cards.
    static let shade: CGFloat = 20

    /// The first spot with nothing under it that is being written: under the icon, above on the left, then the two below. A page
    /// as big as the screen has words in all of them, so it counts for none.
    static func spot(for size: CGSize, on screen: CGRect, icon: CGRect?, typing: CGRect?) -> Int {
        guard let typing, typing.width * typing.height < screen.width * screen.height / 2 else { return 0 }
        return (0..<4).first { !place($0, size, screen, icon: icon).intersects(typing) } ?? 0
    }

    /// A game's score hangs in the middle third of the top, so while one is on the way to stop it stands to the right of that.
    static func place(_ spot: Int, _ size: CGSize, _ screen: CGRect, icon: CGRect?, game: Bool = false) -> CGRect {
        if spot == 0 {
            let under = RoomMessageToastController.place(size, icon: icon, on: screen)
            return game ? CGRect(origin: CGPoint(x: min(max(under.minX, screen.minX + screen.width * 2 / 3 - shade), screen.maxX - size.width), y: under.minY), size: size) : under
        }
        return CGRect(x: spot == 2 ? screen.maxX - size.width - edge : screen.minX + edge,
                      y: spot == 1 ? screen.maxY - size.height - edge : screen.minY + edge, width: size.width, height: size.height)
    }

    func show(_ friends: MomentFriends) {
        guard !friends.cards.isEmpty || !friends.playing.isEmpty || friends.back != nil else {
            panel?.close()
            panel = nil
            RoomMessageToastController.shared.above = nil
            return
        }
        guard let screen = screen() else { return }
        let view = ScreenOpener.open("screen:xdive/moment-from-a-friend") { FriendCards(friends: friends) }
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let icon = icon()
        if panel == nil { spot = Self.spot(for: size, on: screen, icon: icon, typing: typing()) }
        let panel = panel ?? RoomMessageToastPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Over the stage, also when that covers the whole screen: the way to stop it is always there.
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = host
        panel.setFrame(Self.place(spot, size, screen, icon: icon, game: friends.game != nil && !friends.playing.isEmpty), display: true)
        self.panel = panel
        RoomMessageToastController.shared.above = spot == 0 ? panel.frame : nil
        show(panel)
    }
}

/// What plays and how to stop it, and under it the one thing that is asked.
struct FriendCards: View {
    @ObservedObject var friends: MomentFriends

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let last = friends.playing.last { FriendPlays(one: last, friends: friends) }
            if let card = friends.cards.first {
                FriendAsks(card: card) { friends.answer(card, $0) }
            } else if let back = friends.back {
                FriendBar(id: back.from, name: back.name) { ScreenLookTactileButton(title: back.words, action: friends.sendOneBack) }
            }
        }
        .padding(FriendPanel.shade)
    }
}

private struct FriendGround: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.regularMaterial)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(scheme == .dark ? Color.black.opacity(0.4) : .white.opacity(0.7)))
                .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 16, y: 8)
        }
    }
}

private struct FriendAsks: View {
    let card: MomentFriends.Card
    let answer: (MomentFriends.Card.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                FaceTile(.living(id: card.from), size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.by).font(.system(size: 13, weight: .semibold)).foregroundStyle(P.ink)
                    Text(card.words).font(.system(size: 15)).foregroundStyle(P.ink).lineLimit(4)
                    ForEach(card.covers, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(P.ink2) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 8) {
                HStack(spacing: 8) { ForEach(card.choices.filter { $0.isNo } + card.choices.filter(\.isMain)) { button($0) } }
                let longer = card.choices.filter { !$0.isMain && !$0.isNo }
                if !longer.isEmpty { HStack(spacing: 8) { ForEach(longer) { button($0) } } }
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .modifier(FriendGround())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.by). \(card.words)")
    }

    private func button(_ choice: MomentFriends.Card.Choice) -> some View {
        ScreenLookTactileButton(title: choice.words, variant: choice.isMain ? .primary : choice.isNo ? .secondary : .subtle, fillsWidth: true) { answer(choice) }
    }
}

/// One line with a face, a name, and what can be done.
private struct FriendBar<Buttons: View>: View {
    let id, name: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(spacing: 8) {
            FaceTile(.living(id: id), size: 28)
            Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(P.ink).lineLimit(1).frame(maxWidth: 180, alignment: .leading).fixedSize()
            buttons
        }
        .padding(8)
        .modifier(FriendGround())
    }
}

private struct FriendPlays: View {
    let one: MomentFriends.Playing
    let friends: MomentFriends

    var body: some View {
        FriendBar(id: one.from, name: one.by) {
            ScreenLookTactileButton(title: one.stop, shortcut: "esc", action: friends.stop)
            ScreenLookTactileButton(title: one.stopAll, variant: .subtle) { friends.stopEverything(from: one.from) }
        }
    }
}
