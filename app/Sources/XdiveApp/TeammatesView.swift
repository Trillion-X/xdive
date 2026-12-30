import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

/// Whom a message goes to, by id. Nobody (`[]`) means everybody who is here.
enum TeammatesSelection {
    /// Prunes targeted IDs that are no longer in the live visible strip, preserving order.
    static func prune(_ currentTargets: [String], keeping visibleIDs: Set<String>) -> [String] {
        currentTargets.filter { visibleIDs.contains($0) }
    }

    /// Resolves `@Name` mentions in a typed message directly to connected peer actor IDs
    /// so xdive steers peers over `actor_steer` / `xdive-service mcp` with zero LLM middleman.
    static func resolveMentionedActorIDs(in text: String, actors: [ActorSeen]) -> [String] {
        guard !actors.isEmpty, text.contains("@") else { return [] }
        var matched: [String] = []
        for actor in actors {
            let names = [actor.name, ActiveActors.shortName(for: actor.name)]
            if names.contains(where: { name in
                !name.isEmpty && containsMention(name, in: text) && !actors.contains {
                    $0.id != actor.id && [$0.name, ActiveActors.shortName(for: $0.name)].contains { $0.caseInsensitiveCompare(name) == .orderedSame }
                }
            }), !matched.contains(actor.id) { matched.append(actor.id) }
        }
        return matched
    }

    static func containsMention(_ name: String, in text: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: "@" + name, options: .caseInsensitive, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex || text[text.index(before: range.lowerBound)].isWhitespace
            let after = range.upperBound == text.endIndex || text[range.upperBound].isWhitespace || text[range.upperBound].isPunctuation
            if before && after { return true }
            start = range.upperBound
        }
        return false
    }
}

/// The person's AIs in the menu, in their groups. It keeps three things as one: who was pressed in the list, who the next
/// message goes to, and whose card is open.
typealias TeammatesView = OrganizedActorsView

struct OrganizedActorsView: View {
    /// Filter only the projection. Pins, nested folders and resting actors survive in the list.
    /// `resting`: with those whose program is closed, where the person picks who hears them.
    static func available(_ actors: [ActorSeen], resting: Bool = false) -> [ActorSeen] {
        let visible = ActiveActors.strip(from: actors).visible
        return (resting ? visible : ActiveActors.awake(visible)).filter { actor in
            !["retired", "archived", "dormant"].contains(actor.lifecycle?.lowercased() ?? "") &&
            [actor.name, actor.sessionTitle ?? ""].allSatisfy {
                $0.range(of: #"\(\s*retired\b"#, options: [.regularExpression, .caseInsensitive]) == nil
            }
        }
    }

    var wall: SurfaceViewerController?
    @ViewState private var subscription = UUID()
    @ViewState private var browsing: String?

    let actors: [ActorSeen]
    let audienceActors: [ActorSeen]?
    /// The person's order and groups, and every way to change them.
    @ObservedObject var list: AIList
    /// Everybody who waits for the person, and what they ask, by their ids.
    var needing: Set<String> = []
    var questions: [String: CoordinatorDecisionItem] = [:]
    /// Set while all rooms are shown: each AI says which one it is in.
    var rooms: [String: RoomSummary] = [:]
    /// Only some are shown, so a group without any of them isn't.
    var isFiltered = false
    var width: CGFloat = 424
    var onAnswer: ((CoordinatorDecisionItem, String) -> Void)? = nil
    var onGoToRoom: ((RoomSummary) -> Void)? = nil
    var connectedNames: Set<String> = []
    var speechLevel: Double? = nil
    var attentionActorID: String? = nil
    @Binding var focusedActorID: String?
    @Binding var targetedActorIDs: [String]
    var installedHarnesses: [InstalledHarnessItem] = []
    var loadingHarnesses: Bool = false
    var inviteCopied: Bool = false
    var onLoadHarnesses: ((ActorSeen) -> Void)? = nil
    var onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil
    var onSendMessage: ((ActorSeen, String) async -> Bool)? = nil
    var onInvite: ((ActorSeen) -> Void)? = nil
    var onLeave: ((ActorSeen) -> Void)? = nil
    var onRename: ((ActorSeen) -> Void)? = nil
    var onRenameInline: ((ActorSeen, String) -> Void)? = nil
    var onSetRole: ((ActorSeen) -> Void)? = nil
    var onClearRole: ((ActorSeen) -> Void)? = nil
    var onRequestOpenIn: ((ActorSeen) -> Void)? = nil
    var onRequestMessage: ((ActorSeen) -> Void)? = nil
    /// Somebody pressed, and these hear the next message. Nobody means everybody.
    var onSelectTargets: (([String]) -> Void)? = nil
    /// A press opens the microphone now, so it lets nobody go.
    var opensMicrophone: () -> Bool = { false }
    /// The same without a press: somebody came into the open group, or left it.
    var onFollow: (([String]) -> Void)? = nil
    var onViewSurface: ((ActorSeen) -> Void)? = nil
    var onViewAllSurfaces: (() -> Void)? = nil
    var onDropNote: ((ActorSeen) -> Void)? = nil
    var mutedActorIDs: Set<String> = []
    var isLiveDuplex: Bool = false
    /// The microphone is open for whoever is lit.
    var isHeard: Bool = false
    var onToggleMute: ((ActorSeen) -> Void)? = nil
    /// The faces stand in rows, and a card lies over the rows below. So it waits until you rest on a face, and never opens on your way to another.
    @StateObject private var hoverGlance = ActorHoverGlanceController(hoverDelayMs: 500)
    @ViewState private var memory = ListMemory()
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.peoplePresence) private var presence

    @MainActor init(
        actors: [ActorSeen],
        list: AIList? = nil,
        audienceActors: [ActorSeen]? = nil,
        wall: SurfaceViewerController? = nil,
        needing: Set<String> = [],
        questions: [String: CoordinatorDecisionItem] = [:],
        rooms: [String: RoomSummary] = [:],
        isFiltered: Bool = false,
        width: CGFloat = 424,
        onAnswer: ((CoordinatorDecisionItem, String) -> Void)? = nil,
        onGoToRoom: ((RoomSummary) -> Void)? = nil,
        connectedNames: Set<String> = [],
        speechLevel: Double? = nil,
        attentionActorID: String? = nil,
        focusedActorID: Binding<String?> = .constant(nil),
        targetedActorIDs: Binding<[String]> = .constant([]),
        installedHarnesses: [InstalledHarnessItem] = [],
        loadingHarnesses: Bool = false,
        inviteCopied: Bool = false,
        mutedActorIDs: Set<String> = [],
        isLiveDuplex: Bool = false,
        isHeard: Bool = false,
        onLoadHarnesses: ((ActorSeen) -> Void)? = nil,
        onOpenIn: ((ActorSeen, InstalledHarnessItem) -> Void)? = nil,
        onSendMessage: ((ActorSeen, String) async -> Bool)? = nil,
        onToggleMute: ((ActorSeen) -> Void)? = nil,
        onInvite: ((ActorSeen) -> Void)? = nil,
        onLeave: ((ActorSeen) -> Void)? = nil,
        onRename: ((ActorSeen) -> Void)? = nil,
        onRenameInline: ((ActorSeen, String) -> Void)? = nil,
        onSetRole: ((ActorSeen) -> Void)? = nil,
        onClearRole: ((ActorSeen) -> Void)? = nil,
        onRequestOpenIn: ((ActorSeen) -> Void)? = nil,
        onRequestMessage: ((ActorSeen) -> Void)? = nil,
        onSelectTargets: (([String]) -> Void)? = nil,
        opensMicrophone: @escaping () -> Bool = { false },
        onFollow: (([String]) -> Void)? = nil,
        onViewSurface: ((ActorSeen) -> Void)? = nil,
        onViewAllSurfaces: (() -> Void)? = nil,
        onDropNote: ((ActorSeen) -> Void)? = nil
    ) {
        self.actors = actors
        self.audienceActors = audienceActors
        self.wall = wall
        _list = ObservedObject(wrappedValue: list ?? AIList())
        self.needing = needing
        self.questions = questions
        self.rooms = rooms
        self.isFiltered = isFiltered
        self.width = width
        self.onAnswer = onAnswer
        self.onGoToRoom = onGoToRoom
        self.connectedNames = connectedNames
        self.speechLevel = speechLevel
        self.attentionActorID = attentionActorID
        self._focusedActorID = focusedActorID
        self._targetedActorIDs = targetedActorIDs
        self.installedHarnesses = installedHarnesses
        self.loadingHarnesses = loadingHarnesses
        self.inviteCopied = inviteCopied
        self.mutedActorIDs = mutedActorIDs
        self.isLiveDuplex = isLiveDuplex
        self.isHeard = isHeard
        self.onLoadHarnesses = onLoadHarnesses
        self.onOpenIn = onOpenIn
        self.onSendMessage = onSendMessage
        self.onToggleMute = onToggleMute
        self.onInvite = onInvite
        self.onLeave = onLeave
        self.onRename = onRename
        self.onRenameInline = onRenameInline
        self.onSetRole = onSetRole
        self.onClearRole = onClearRole
        self.onRequestOpenIn = onRequestOpenIn
        self.onRequestMessage = onRequestMessage
        self.onSelectTargets = onSelectTargets
        self.opensMicrophone = opensMicrophone
        self.onFollow = onFollow
        self.onViewSurface = onViewSurface
        self.onViewAllSurfaces = onViewAllSurfaces
        self.onDropNote = onDropNote
    }

    var body: some View {
        let visible = Self.available(actors, resting: true)
        if !visible.isEmpty {
            let ais = memory.keyed(visible)
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                if let wall {
                    AIRooms(list: list, ais: here(ais), width: width, hidesEmpty: true, memory: memory,
                            hands: AIHands(press: { wall.focusActor($0.actor) }, enter: { id in
                                browsing = browsing == id ? list.arrangement.row(id)?.parent : id
                            }, point: { ai, inside, anchor in
                                wall.hoverActor(ai.actor, avatarKey: ai.face, inside: inside, anchor: anchor)
                            }, viewSurface: wall.focusActor), browsing: $browsing)
                } else if let fitting = list.fitting {
                    AIFitting(list: list, fitting: fitting, ais: ais, faces: memory.faces(for: ais.map(\.actor))).transition(.opacity)
                } else {
                    PopoverLookHostView(
                        context: PopoverLookContext(
                            list: list, ais: here(ais), width: width, hidesEmpty: true,
                            memory: memory, hands: hands, mutedActorIDs: mutedActorIDs, onToggleMute: onToggleMute
                        ),
                        forcingStandard: list.search != nil
                    ).transition(.opacity)
                }
                AIListLine(list)
            }
            .onChange(of: wall?.appState?.liveAgents, initial: true) { _, full in
                guard let state = wall?.appState, let full else { return }
                list.watch(subscription, in: state.showsAllRooms ? .allRooms : .room(state.activeRoomID), actors: full)
            }
            .onDisappear { if wall != nil { list.unwatch(subscription) } }
            .onAppear { if wall == nil { list.takeFirst = { if let first = memory.order.first { press(first) } } } }
            .onChange(of: visible, initial: true) { _, next in if wall == nil && !isFiltered { list.know(memory.keyed(next).map(\.actor)) } }
            .onChange(of: Hearers(ids: hearers, isNobody: isNobody), initial: true) { _, next in if wall == nil { follow(next) } }
            .onChange(of: targetedActorIDs) { _, next in if wall == nil { others(chose: next) } }
            // Kept up to date here, not set from a hover: a row that wasn't built again holds what was true when it was.
            .onChange(of: installedHarnesses, initial: true) { _, next in hoverGlance.state.installedHarnesses = next }
            .onChange(of: loadingHarnesses, initial: true) { _, next in hoverGlance.state.loadingHarnesses = next }
            .onChange(of: inviteCopied, initial: true) { _, next in hoverGlance.state.inviteCopied = next }
            .onChange(of: mutedActorIDs, initial: true) { _, next in hoverGlance.state.mutedActorIDs = next }
            .onChange(of: actors) { _, next in
                if let shown = hoverGlance.state.actor?.id, let updated = next.first(where: { $0.id == shown }) {
                    hoverGlance.state.actor = updated
                    hoverGlance.state.needsAttention = needing.contains(shown) || attentionActorID == shown
                }
            }
            .onDisappear { hoverGlance.dismissImmediately() }
        }
    }

    private func here(_ ais: [(key: String, actor: ActorSeen)]) -> [AIInList] {
        let faces = memory.faces(for: ais.map(\.actor))
        let groups = list.groupsOfEach
        return ais.map { key, actor in
            var ai = AIInList(key: key, actor: actor, face: faces[actor.id] ?? PopoverView.avatarIdentityKey(for: actor))
            ai.groups = groups[key] ?? []
            ai.question = questions[actor.id]
            ai.needs = ai.question != nil || needing.contains(actor.id) || attentionActorID == actor.id
            ai.isPicked = list.isLit(key)
            ai.hears = isHeard && ai.isPicked
            ai.isDeaf = isLiveDuplex && !ActorCapabilities.supportsLiveStream(actor)
            ai.isOnCall = ActiveActors.isOnCall(actor, connectedNames: connectedNames)
            // In steps of a twentieth: nobody sees less, and every step is drawn.
            ai.speechLevel = actor.speaking ? speechLevel.map { ($0 * 20).rounded() / 20 } : nil
            ai.room = rooms.isEmpty ? nil : rooms[actor.roomID ?? "main"]
            return ai
        }
    }

    // MARK: Who hears you

    /// As the list says it. Read when it is asked for: a row that wasn't built again still has the hands it was built with.
    private var hearers: [String] {
        if let audienceActors { return list.ids(among: audienceActors) ?? [] }
        return list.hearers(among: Set(memory.here.keys)).compactMap { memory.here[$0]?.id }
    }

    /// It is for somebody, and none of them is here.
    private var isNobody: Bool { list.whoHears != .everybody && hearers.isEmpty }

    private struct Hearers: Equatable {
        let ids: [String]
        let isNobody: Bool
    }

    private func say(_ ids: [String]) {
        (memory.said, memory.saidNobody) = (ids, isNobody)
        targetedActorIDs = ids
        focusedActorID = list.picked.count == 1 ? ids.first : nil
    }

    /// What the person pressed. An empty list is everybody, or a group nobody is in: `AIList.nobodyHears` tells which.
    private func pressed(_ change: () -> Void) {
        hoverGlance.dismissImmediately()
        withAnimation(Theme.Motion.reduce ? nil : Theme.Motion.snappy) {
            change()
            say(hearers)
        }
        onSelectTargets?(hearers)
    }

    private func follow(_ next: Hearers) {
        guard next.ids != targetedActorIDs || next.isNobody != memory.saidNobody else { return }
        say(next.ids)
        onFollow?(next.ids)
    }

    /// The field, a room, or the voice chose somebody.
    private func others(chose ids: [String]) {
        guard ids != memory.said else { return }
        memory.said = ids
        if let audienceActors {
            let chosen = Set(ids)
            list.hears(audienceActors.filter { chosen.contains($0.id) }.map(AIList.key(of:)))
        } else {
            list.hears(ids.compactMap { id in memory.here.first { $0.value.id == id }?.key })
        }
    }

    private func press(_ key: String, with modifiers: NSEvent.ModifierFlags = []) {
        let wasSearching = list.search != nil
        pressed {
            list.press(ai: key, adding: modifiers.contains(.command), through: modifiers.contains(.shift), of: memory.order, opens: opensMicrophone())
            if modifiers.intersection([.command, .shift]).isEmpty { list.search = nil }
        }
        // Found, so the next thing is what to say.
        if wasSearching, list.search == nil, list.picked == [key], let actor = memory.here[key] { onRequestMessage?(actor) }
    }

    // MARK: What can be done

    private var hands: AIHands {
        AIHands(
            press: { press($0.key, with: NSEvent.modifierFlags) }, enter: { id in
                pressed {
                    if presence != nil && list.inside == id { list.letGo() }
                    list.press(group: id)
                }
            }, point: point, answer: onAnswer, goToRoom: onGoToRoom,
            openIn: first(onRequestOpenIn), viewSurface: first(onViewSurface), viewAllSurfaces: onViewAllSurfaces.map { act in { hoverGlance.dismissImmediately(); act() } },
            dropNote: first(onDropNote), invite: first(onInvite), leave: first(onLeave), rename: first(onRename), setRole: first(onSetRole), clearRole: first(onClearRole)
        )
    }

    /// The card closes first.
    private func first(_ act: ((ActorSeen) -> Void)?) -> ((ActorSeen) -> Void)? {
        act.map { act in { actor in hoverGlance.dismissImmediately(); act(actor) } }
    }

    private func point(_ ai: AIInList, _ isInside: Bool, _ anchor: ActorHoverAnchorBox) {
        guard !shotStatic, presence == nil else { return }
        memory.pointer(isInside, on: ai.actor, face: ai.face, at: anchor) { actor, face, isInside, place in
            guard isInside else { return hoverGlance.endHover(actorID: actor.id) }
            hoverGlance.onLoadHarnesses = onLoadHarnesses
            hoverGlance.onOpenIn = onOpenIn
            hoverGlance.onSendMessage = onSendMessage
            hoverGlance.onToggleMute = onToggleMute
            hoverGlance.onInvite = onInvite
            hoverGlance.onLeave = onLeave
            hoverGlance.onRename = onRename
            hoverGlance.onRenameInline = onRenameInline
            hoverGlance.onViewSurface = onViewSurface
            hoverGlance.beginHover(
                actor: actor, avatarKey: face, anchorRect: place, connectedNames: connectedNames, needsAttention: ai.needs, speechLevel: actor.speaking ? speechLevel ?? 0 : 0,
                isStillThere: { anchor.isUnderPointer }
            )
        }
    }
}

/// What the list keeps while it is open: where each AI sits and the face it was given. Nobody changes places or faces under
/// somebody's eyes: a new AI joins at the end, and those nobody placed are put in order again when the menu is next opened.
/// No card opens for somebody who is only passing under the pointer.
@MainActor final class ListMemory {
    /// Everybody by the key the list knows them by.
    private(set) var here: [String: ActorSeen] = [:]
    /// Who can be seen, as it reads.
    private(set) var order: [String] = []
    /// Whom the list said the next message goes to. Anything else was somebody else's choice.
    var said: [String] = []
    var saidNobody = false
    private var seats: [String: Int] = [:]
    private var faces: [String: String] = [:]
    private var isScrolling = false
    /// Who the pointer came to while the list was moving.
    private var passing: (id: String, show: () -> Void)?

    func keyed(_ actors: [ActorSeen]) -> [(key: String, actor: ActorSeen)] {
        for actor in actors where seats[actor.id] == nil { seats[actor.id] = seats.count }
        let all = AIList.keyed(actors.sorted { seats[$0.id, default: 0] < seats[$1.id, default: 0] })
        here = Dictionary(all.map { ($0.key, $0.actor) }, uniquingKeysWith: { first, _ in first })
        return all
    }

    func reads(_ things: [AIThing]) { order = things.flatMap(\.everybody).map(\.key) }

    func faces(for actors: [ActorSeen]) -> [String: String] {
        if actors.contains(where: { faces[$0.id] == nil }) {
            for (id, face) in PopoverView.distinctAvatarKeys(for: actors) where faces[id] == nil { faces[id] = face }
        }
        return faces
    }

    func pointer(
        _ inside: Bool,
        on actor: ActorSeen,
        face: String,
        at anchor: ActorHoverAnchorBox,
        tell: @escaping (ActorSeen, String, Bool, CGRect?) -> Void
    ) {
        guard isScrolling else { return tell(actor, face, inside, inside ? anchor.quartzScreenRect() : nil) }
        if inside {
            passing = (actor.id, { tell(actor, face, true, anchor.quartzScreenRect()) })
        } else if passing?.id == actor.id {
            passing = nil
        }
    }

    /// Nor for one that is dragged, or passed while something is.
    func scrolling(_ isNow: Bool) {
        isScrolling = isNow
        if !isNow {
            passing?.show()
            passing = nil
        }
    }
}

/// How much room words in the app's own type take, as SwiftUI lays them out.
@MainActor enum TextWidth {
    private static var known: [String: CGFloat] = [:]

    static func of(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        remembered("\(size) \(weight.rawValue) \(text)") {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
        }
    }

    /// How tall they are where there is only this much width.
    static func height(of text: String, size: CGFloat, weight: NSFont.Weight = .regular, width: CGFloat) -> CGFloat {
        remembered("\(size) \(weight.rawValue) \(width) \(text)") {
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            let room = NSSize(width: width, height: .greatestFiniteMagnitude)
            let taken = (text as NSString).boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
            let line = NSLayoutManager().defaultLineHeight(for: font)
            return max(1, (taken / line).rounded()) * line.rounded(.up)
        }
    }

    /// Whole points, as a screen that is not Retina draws it.
    private static func remembered(_ key: String, _ measure: () -> CGFloat) -> CGFloat {
        if let size = known[key] { return size }
        if known.count > 4000 { known = [:] }
        let size = measure().rounded(.up)
        known[key] = size
        return size
    }
}
