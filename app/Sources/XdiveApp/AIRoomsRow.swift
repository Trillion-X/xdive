import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// One row of the list, how long it is, and everything it shows. It is built again only when this changes.
struct AIRoomsRow: Identifiable, Equatable {
    enum Side: Equatable {
        /// Who, or which group, and what is there.
        case whole
        /// Only who, or which group: the other side shows the open one.
        case name
        /// Somebody in the open group, or a group in it.
        case line
        /// The open group's own name, on top of its lines.
        case head
        /// Somebody a search found.
        case found
    }

    enum Stands: Equatable {
        case free
        /// It is open, and somebody in it was picked, or a group in it is open.
        case open
        /// It hears you.
        case chosen
    }

    let thing: AIThing
    var side: Side
    let measure: AIRoomsMeasure
    /// The air above it, where another kind begins.
    let gap: CGFloat
    var length: CGFloat = 0
    var stands = Stands.free
    /// Somebody in there waits for the person, and that can't be seen from here.
    var hasNews = false
    var isNaming = false
    /// Every group there is, for the menus.
    var choices: [GroupChoice] = []
    /// Something is held over it and would go in, or make a group with it.
    var isLit = false
    /// Only its place: it is in the air.
    var isHeld = false
    /// The faces of it that are in the air.
    var away: Set<String> = []

    var id: String { thing.id }

    @MainActor init(thing: AIThing, side: Side, measure: AIRoomsMeasure, gap: CGFloat = 0) {
        (self.thing, self.side, self.measure, self.gap) = (thing, side, measure, gap)
        let questions = asked.reduce(0) { $0 + AIQuestion.height($1, width: wide, showsWho: showsWho, isUnder: isUnder) }
        length = gap + 2 * AIRoomsMeasure.air + (startsWithAsking ? max(plate, questions) : plate + questions) + CGFloat(helpersUnder.count) * Self.helperLine
    }

    /// More helpers than fit beside a title stand under it, in as many lines as they need.
    @MainActor var helpersUnder: [[AIInList]] {
        guard case .ai(let ai) = thing, side != .head, ai.helpers.count > (startsWithAsking ? 0 : Self.helpersBeside) else { return [] }
        let perLine = max(1, Int((wide - (isUnder ? AIRoomsMeasure.words : 0) + Theme.Space.s4) / (Self.helper + Theme.Space.s4)))
        return stride(from: 0, to: ai.helpers.count, by: perLine).map { Array(ai.helpers[$0..<min($0 + perLine, ai.helpers.count)]) }
    }

    /// Nobody stands beside the name, so what is asked begins there.
    @MainActor var startsWithAsking: Bool {
        guard side == .whole || side == .name, !asked.isEmpty else { return false }
        return crowd.map { $0.count == 0 } ?? true
    }

    /// Whose question it is stands beside it: several can ask in a group.
    private var showsWho: Bool { if case .group = thing { return true } else { return false } }
    private var isUnder: Bool { !showsWho && (side == .line || side == .found) }

    /// How wide the side is on which it stands.
    var wide: CGFloat { side == .found ? measure.width : measure.right }

    /// How tall the lifted part is. Most are the same.
    @MainActor var plate: CGFloat {
        switch (thing, side) {
        case (.ai(let ai), .line), (.ai(let ai), .found):
            guard let title = ai.title, TextWidth.of(title, size: 12, weight: .regular) > wide - beside(ai) else { return AIRoomsMeasure.plate }
            return AIRoomsMeasure.plate + 15
        case (.group, .whole), (.group, .name), (.group, .line): return max(AIRoomsMeasure.plate, (crowd?.height ?? 0) + 2)
        default: return AIRoomsMeasure.plate
        }
    }

    /// What a line needs beside its title.
    @MainActor private func beside(_ ai: AIInList) -> CGFloat {
        let helpers: CGFloat = ai.helpers.count > Self.helpersBeside ? 0 : CGFloat(ai.helpers.count) * (Self.helper + Theme.Space.s4)
        let marks: CGFloat = CGFloat(ai.marks.count) * (Self.mark + Theme.Space.s4)
        let room: CGFloat = ai.room.map { min(90, TextWidth.of($0.name, size: 11, weight: .medium)) } ?? 0
        let ends: [CGFloat] = [helpers, marks, room].filter { $0 > 0 }
        return AIRoomsMeasure.words + Theme.Space.s4 + ends.reduce(0) { $0 + $1 + Theme.Space.s8 }
    }

    static let helper: CGFloat = 24, mark: CGFloat = 14
    /// So many helpers stand at the end of a line. More would push its title together.
    static let helpersBeside = 3
    static let helperLine = helper + Theme.Space.s4

    /// Who in it asked something, each with the whole question on a place of its own.
    var asked: [AIInList] { side == .head ? [] : thing.everybody.filter { $0.question != nil } }

    @MainActor private var crowd: AICrowd? {
        guard case .group(let group) = thing else { return nil }
        return AICrowd(group.everybody.count { $0.question == nil }, width: side == .line ? measure.right - besideName(group) : measure.right)
    }

    /// Where the faces of a group in the open one begin: after its name.
    @MainActor private func besideName(_ group: AIGroupHere) -> CGFloat {
        AIRoomsMeasure.words + min(measure.right * 0.45, TextWidth.of(group.name, size: 13, weight: .semibold)) + Theme.Space.s12
    }

    /// The faces that stand in it, how, and where the first one begins.
    @MainActor var faces: (ais: [AIInList], crowd: AICrowd, corner: CGPoint)? {
        guard side == .whole || side == .line, case .group(let group) = thing, let crowd, crowd.count > 0 else { return nil }
        let x = side == .line ? besideName(group) : measure.left + Theme.Space.s12
        return (group.everybody.filter { $0.question == nil }, crowd, CGPoint(x: x, y: gap + AIRoomsMeasure.air + 1))
    }

    /// The same as the drag knows it.
    var forDragging: ReorderRow<String> {
        var isPinned = false, kind = ReorderRow<String>.Kind.thing
        switch thing {
        case .ai(let ai): isPinned = ai.isPinned
        case .group(let group): (isPinned, kind) = (group.row.isPinned, .group)
        }
        return ReorderRow(id: id, kind: kind, isPinned: isPinned, length: length, lengthInTheAir: AIRoomsMeasure.row)
    }
}

struct AIRoomsRowView: View {
    let row: AIRoomsRow
    let list: AIList
    let hands: AIHands
    /// The open group and the space in which its faces walk from its row to their lines.
    let walk: Namespace.ID
    var into: String?
    var isInTheAir = false
    @Environment(\.peoplePresence) private var presence
    @Environment(\.peopleCascade) private var peopleCascade
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        Group {
            if row.isHeld { KeptPlace(cornerRadius: Theme.Radius.button).frame(width: row.side == .whole ? row.measure.left : nil, height: AIRoomsMeasure.plate) } else if let presence, !row.isNaming {
                presenceRow(presence)
            } else {
                switch (row.thing, row.side) {
                case (.ai(let ai), .whole), (.ai(let ai), .name):
                    sides { name(of: ai) } there: { there(ai) }
                        .modifier(LinePlate(ground: ground(ai.isPicked ? .chosen : .free, false)))
                case (.group(let group), .whole), (.group(let group), .name): sides { name(of: group) } there: { there(group) }
                case (.ai(let ai), _): line(ai)
                case (.group(let group), .head): name(of: group).fixedSize(horizontal: true, vertical: false).frame(maxWidth: .infinity, alignment: .leading)
                case (.group(let group), _): line(group)
                }
            }
        }
        .padding(.vertical, AIRoomsMeasure.air)
        .padding(.top, isInTheAir || row.isHeld ? 0 : row.gap)
    }

    @ViewBuilder
    private func presenceRow(_ presence: PeoplePresenceActions) -> some View {
        switch row.thing {
        case .ai(let ai):
            VStack(alignment: .leading, spacing: 0) {
                PresenceActionRow(
                    isSelected: ai.isPicked,
                    actions: [("Talk", { hands.press(ai) }), ("Bring in", { presence.bring([ai.actor]) })]
                        + presence.screenActions(for: [ai.actor])
                ) {
                    AIButton(ai: ai, list: list, hands: hands, choices: row.choices) { _ in
                        PresenceRowLabel(name: ai.name, activity: ai.activityLine ?? ai.room?.name) { AIFace(ai: ai) }
                    }
                    .draggable(ai.actor.id)
                }
                if let question = ai.question {
                    AIQuestion(ai: ai, question: question, width: row.wide, showsWho: false, isUnder: true, answer: hands.answer)
                }
            }
        case .group(let group):
            let members = group.everybody.map(\.actor)
            let groupRow = PresenceActionRow(
                isSelected: row.stands == .chosen,
                actions: [("Talk", { hands.enter(group.id) }), ("Bring in", { presence.bring(members) })]
                    + presence.screenActions(for: members)
            ) {
                AIGroupButton(group: group, list: list, hands: hands, choices: row.choices, isChosen: row.stands == .chosen, cascade: false) { _ in
                    PresenceRowLabel(name: group.name, activity: nil) { AISign(group: group) }
                }
            }
            .dropDestination(for: String.self) { ids, _ in
                let keys = presence.keysForDrop(ids)
                guard !keys.isEmpty else { return false }
                list.put(keys, in: group.id, true)
                return true
            }
            if let peopleCascade, !group.things.isEmpty {
                groupRow.screenLookHoverPopover(id: group.id, group: peopleCascade, arrowEdge: .leading,
                                                enabled: !shotStatic, handlesTap: false, contentStamp: group.everybody.map(\.id)) {
                    GroupPreview(group: group, list: list, hands: hands, level: peopleCascade)
                        .environment(\.peoplePresence, presence)
                }
            } else {
                groupRow
            }
        }
    }

    private func sides(@ViewBuilder _ name: () -> some View, @ViewBuilder there: () -> some View) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.s12) {
            name().frame(width: row.measure.left, height: AIRoomsMeasure.plate)
            if row.side == .whole { there().frame(maxWidth: .infinity, alignment: .topLeading).transition(.opacity) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Who, or which group

    private func name(of ai: AIInList) -> some View {
        AIButton(ai: ai, list: list, hands: hands, choices: row.choices) { hovered in
            HStack(spacing: Theme.Space.s8) {
                AIFace(ai: ai).frame(width: AIRoomsMeasure.post)
                AIName(ai.name)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onPlate(AIGround())
            .preference(key: IsUnderPointer.self, value: hovered)
        }
    }

    @ViewBuilder
    private func name(of group: AIGroupHere) -> some View {
        let isEmpty = group.everybody.isEmpty
        let words = HStack(spacing: Theme.Space.s8) {
            AISign(group: group).frame(width: AIRoomsMeasure.post)
            if row.isNaming { GroupNameField(list, id: group.id, name: group.name).font(Theme.Typography.headline).foregroundStyle(P.ink) } else { AIName(group.name, isFaint: isEmpty) }
            if row.hasNews { Text("Waiting for you").font(Theme.Typography.caption.weight(.semibold)).foregroundStyle(P.ink).lineLimit(2) }
        }
        // On top of its lines the plate is only as wide as the name, with the same air at both ends.
        .padding(.trailing, row.side == .head ? Theme.Space.s8 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A field in a button would press it with every space that is typed.
        if row.isNaming { words.onPlate(ground(.open, false)) } else {
            AIGroupButton(group: group, list: list, hands: hands, choices: row.choices, isChosen: row.stands == .chosen) { hovered in
                words.onPlate(ground(row.stands, hovered, tint: group.tint))
            }
        }
    }

    private func ground(_ stands: AIRoomsRow.Stands, _ hovered: Bool, tint: Color? = nil) -> AIGround {
        AIGround(stands: isInTheAir ? .chosen : stands, hovered: hovered, isLit: row.isLit, tint: tint ?? list.nextColour.map { Theme.color(hex: $0) })
    }

    // MARK: What is there

    /// Beside somebody in no group: what the chat is called, or what it asks.
    @ViewBuilder
    private func there(_ ai: AIInList) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let question = ai.question { AIQuestion(ai: ai, question: question, width: row.measure.right, showsWho: false, answer: hands.answer) } else {
                HStack(spacing: Theme.Space.s8) {
                    if let title = ai.title {
                        Text(title).font(Theme.Typography.callout.weight(.regular)).foregroundStyle(ai.actor.speaking ? P.ink : P.ink2).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    ends(of: ai)
                }
                .frame(height: AIRoomsMeasure.plate)
                .contentShape(Rectangle())
                .onTapGesture { hands.press(ai) }
            }
            helpersUnder
        }
    }

    private func there(_ group: AIGroupHere) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !row.startsWithAsking {
                faces(of: group)
                    .frame(maxWidth: .infinity, minHeight: row.plate, alignment: .leading)
                    .background { Color.clear.contentShape(Rectangle()).onTapGesture { hands.enter(group.id) } }
            }
            questions
        }
    }

    @ViewBuilder
    private func faces(of group: AIGroupHere) -> some View {
        if let faces = row.faces {
            AICrowdLayout(crowd: faces.crowd) {
                ForEach(Array(faces.ais.enumerated()), id: \.element.id) { index, ai in
                    AIButton(ai: ai, list: list, hands: hands, choices: row.choices) { hovered in
                        AIFace(ai: ai, isClose: faces.crowd.isClose)
                            .walks(isInTheAir ? nil : group.id + "/" + ai.key, in: walk)
                            .frame(width: AIRoomsMeasure.face, height: AICrowd.line)
                            .background { AIGround(stands: ai.isPicked ? .chosen : .free, hovered: hovered).padding(.horizontal, -Theme.Space.s4 / 2) }
                            .contentShape(Rectangle().inset(by: -Theme.Space.s6 / 2))
                    }
                    .opacity(row.away.contains(ai.id) ? 0 : 1)
                    // An adjacent face must never cover the question to its left.
                    .zIndex(ai.needs ? Double(faces.ais.count - index + 1) : ai.isPicked ? 1 : 0)
                }
            }
        }
    }

    /// Who asks something stands under the others, bigger, with the whole question.
    private var questions: some View {
        ForEach(row.asked) { ai in
            if let question = ai.question { AIQuestion(ai: ai, question: question, width: row.measure.right, showsWho: row.thing.id != ai.id, press: { hands.press(ai) }, answer: hands.answer) }
        }
    }

    // MARK: Lines

    private func line(_ ai: AIInList) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.s8) {
                AIButton(ai: ai, list: list, hands: hands, choices: row.choices) { hovered in
                    HStack(spacing: Theme.Space.s8) {
                        AIFace(ai: ai).walks(isInTheAir ? nil : into.map { $0 + "/" + ai.key }, in: walk).frame(width: AIRoomsMeasure.post)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ai.name).font(Theme.Typography.headline).foregroundStyle(P.ink).lineLimit(1)
                            if let title = ai.title { Text(title).font(Theme.Typography.callout.weight(.regular)).foregroundStyle(ai.actor.speaking ? P.ink : P.ink2).lineLimit(2).multilineTextAlignment(.leading) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: row.plate)
                    .contentShape(Rectangle())
                    .preference(key: IsUnderPointer.self, value: hovered)
                }
                ends(of: ai)
            }
            .padding(.horizontal, Theme.Space.s4)
            .frame(height: row.plate)
            .modifier(LinePlate(ground: ground(ai.isPicked ? .chosen : .free, false)))
            helpersUnder.padding(.leading, AIRoomsMeasure.words)
            if let question = ai.question {
                AIQuestion(ai: ai, question: question, width: row.wide, showsWho: false, isUnder: true, answer: hands.answer)
            }
        }
    }

    private func line(_ group: AIGroupHere) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                name(of: group)
                    .frame(width: max(0, (row.faces?.corner.x ?? row.measure.right) - Theme.Space.s8), height: AIRoomsMeasure.plate)
                    .padding(.trailing, Theme.Space.s8)
                faces(of: group).frame(minHeight: row.plate)
                Spacer(minLength: 0)
            }
            .background { Color.clear.contentShape(Rectangle()).onTapGesture { hands.enter(group.id) } }
            questions
        }
    }

    private func helpers(_ some: [AIInList]) -> some View {
        HStack(spacing: Theme.Space.s4) {
            ForEach(some) { helper in
                AIButton(ai: helper, list: list, hands: hands, choices: row.choices) { hovered in
                    AIFace(ai: helper, size: AIRoomsRow.helper - 4)
                        .frame(width: AIRoomsRow.helper, height: AIRoomsRow.helper)
                        .background { AIGround(stands: helper.isPicked ? .chosen : .free, hovered: hovered) }
                }
            }
        }
    }

    private var helpersUnder: some View {
        ForEach(Array(row.helpersUnder.enumerated()), id: \.offset) { _, some in helpers(some).frame(height: AIRoomsRow.helperLine, alignment: .top) }
    }

    /// At the end of a line: the room, the helpers it started, and its program and model where they tell two apart.
    @ViewBuilder
    private func ends(of ai: AIInList) -> some View {
        if let room = ai.room { RoomLink(name: room.name) { hands.goToRoom?(room) }.font(Theme.Typography.caption).frame(maxWidth: 90) }
        if !ai.helpers.isEmpty, row.helpersUnder.isEmpty { helpers(ai.helpers) }
        if !ai.marks.isEmpty {
            HStack(spacing: Theme.Space.s4) { ForEach(ai.marks, id: \.self) { ProviderLogoView(provider: $0, size: AIRoomsRow.mark) } }
        }
    }
}

// MARK: Parts

private struct IsUnderPointer: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// The plate of a whole line lights up with the button in it.
private struct LinePlate: ViewModifier {
    let ground: AIGround
    @ViewState private var hovered = false

    func body(content: Content) -> some View {
        content
            .background { AIGround(stands: ground.stands, hovered: hovered, isLit: ground.isLit, tint: ground.tint) }
            .onPreferenceChange(IsUnderPointer.self) { hovered = $0 }
    }
}

private extension View {
    /// Face or sign first, on the plate every name stands on.
    func onPlate(_ ground: AIGround) -> some View {
        padding(.horizontal, Theme.Space.s4)
            .frame(height: AIRoomsMeasure.plate)
            .background { ground }
            .contentShape(Rectangle())
    }

    /// The same face stands in the row of its group and in a line of its own: it walks from one to the other.
    @ViewBuilder
    func walks(_ id: String?, in space: Namespace.ID) -> some View {
        if let id, !Theme.Motion.reduce { matchedGeometryEffect(id: id, in: space) } else { self }
    }
}

/// What lies under a name, a line or a face: nothing, a quiet well while it is open or the pointer is there, and the one
/// lifted plate under who hears you.
struct AIGround: View {
    var stands = AIRoomsRow.Stands.free
    var hovered = false
    var isLit = false
    var tint: Color?

    var body: some View {
        if isLit { GroupGround(tint: tint, isLit: true, cornerRadius: Theme.Radius.button) } else if stands == .chosen {
            GlassSurfaceBackground(elevated: true, cornerRadius: Theme.Radius.button)
        } else if hovered || stands == .open { GlassSurfaceBackground(hovered: hovered, cornerRadius: Theme.Radius.button) }
    }
}

/// A name takes a second line before it is cut.
private struct AIName: View {
    let name: String
    let isFaint: Bool

    init(_ name: String, isFaint: Bool = false) { (self.name, self.isFaint) = (name, isFaint) }

    var body: some View {
        Text(name)
            .font(Theme.Typography.headline)
            .foregroundStyle(isFaint ? P.ink3 : P.ink)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
    }
}

/// A group's own sign in its colour. While nobody is in there, it has none.
private struct AISign: View {
    let group: AIGroupHere

    var body: some View {
        let tint = group.everybody.isEmpty ? P.ink3 : group.tint
        if let icon = group.row.icon { GroupSign(icon: icon, tint: tint, size: 18) } else { Circle().fill(tint ?? P.ink3).frame(width: 10, height: 10) }
    }
}

/// An AI's face, standing on its own. Who is at work is awake. Who rests is still and pale. An edge in colour says that it
/// speaks, or needs you.
struct AIFace: View {
    let ai: AIInList
    var size = AIRoomsMeasure.face
    /// The next one stands so near that an edge has to keep the two apart.
    var isClose = false
    @Environment(\.livingAvatarStatic) private var isStill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let status = ActiveActors.status(for: ai.actor, needsAttention: ai.needs)
        let calls = status == .needsYou || status == .speaking
        ActorIdentityStack(
            actorId: ai.face, size: size, status: status, speechLevel: ai.speechLevel, showsLogos: false,
            cutOut: FaceCutOut(longest: size, edge: calls ? 2.5 : isClose ? 1.5 : 0, colour: calls ? status.ringColor : P.popoverGlassBacking)
        )
        // A mounted face moves on a change of question. A newly mounted face starts at rest.
        .plays(status == .needsYou && !isStill && !reduceMotion ? QuestionMotion.call(id: ai.question?.id ?? ai.actor.questionID, work: ai.actor.activity) : nil)
        .environment(\.livingAvatarStatic, isStill || ai.rests)
        .saturation(ai.rests ? 0.4 : 1)
        .opacity(ai.isDeaf ? 0.42 : ai.rests ? 0.62 : 1)
        // Whoever sleeps wakes up in front of them, and falls asleep the same way.
        .animation(isStill || reduceMotion ? nil : Theme.Motion.soft, value: ai.rests)
    }
}

/// Puts the faces where `AICrowd` says.
private struct AICrowdLayout: Layout {
    let crowd: AICrowd

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: subviews.indices.map { crowd.place($0).x + AIRoomsMeasure.face }.max() ?? 0, height: crowd.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for index in subviews.indices {
            let place = crowd.place(index)
            subviews[index].place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: ProposedViewSize(width: AIRoomsMeasure.face, height: AICrowd.line))
        }
    }
}

/// An AI, wherever it stands: a press says that it hears you, the pointer brings its card, a right click its menu.
private struct AIButton<Label: View>: View {
    let ai: AIInList
    let list: AIList
    let hands: AIHands
    let choices: [GroupChoice]
    @ViewBuilder let label: (Bool) -> Label
    @ViewState private var hovered = false
    @ViewState private var anchor = ActorHoverAnchorBox()
    @Environment(\.popoverShotStatic) private var shotStatic
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    var body: some View {
        #if DEBUG
        probe?.built.append(ai.actor.id)
        probe?.places[ai.actor.id] = { [anchor] in anchor.quartzScreenRect() }
        #endif
        return Button { hands.press(ai) } label: {
            label(hovered).background { if !shotStatic { ActorHoverAnchorRepresentable(box: anchor).allowsHitTesting(false) } }
        }
        .buttonStyle(TactilePressStyle())
        .onHover { isInside in
            hovered = isInside
            hands.point(ai, isInside, anchor)
        }
        .contextMenu { AIMenu(list: list, ai: ai, groups: choices, hands: hands) }
        .accessibilityLabel(ai.name)
        .accessibilityValue(ai.question?.displayQuestion ?? ai.title ?? "")
        .accessibilityAddTraits(ai.isPicked ? .isSelected : [])
        .accessibilityActions { AIListActions(list: list, id: ai.id, isPinned: ai.isPinned, isInside: !ai.groups.isEmpty) }
    }
}

struct PeoplePresenceActions {
    let bring: ([ActorSeen]) -> Void
    let hasScreen: (ActorSeen) -> Bool
    let showScreens: ([ActorSeen]) -> Void
    let keysForDrop: ([String]) -> [String]

    func screenActions(for actors: [ActorSeen]) -> [(String, () -> Void)] {
        let live = actors.filter(hasScreen)
        return live.isEmpty ? [] : [("Screen", { showScreens(live) })]
    }
}

private struct PeoplePresenceKey: EnvironmentKey {
    static let defaultValue: PeoplePresenceActions? = nil
}

struct PresenceRowLabel<Mark: View>: View {
    let name: String
    let activity: String?
    @ViewBuilder let mark: () -> Mark

    var body: some View {
        HStack(spacing: Theme.Space.s8) {
            mark().frame(width: AIRoomsMeasure.post)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(Theme.Typography.headline).foregroundStyle(P.ink).lineLimit(1)
                if let activity {
                    Text(activity).font(Theme.Typography.callout).foregroundStyle(P.ink2).lineLimit(1)
                }
            }
        }
        .padding(.leading, Theme.Space.s4)
        .frame(maxWidth: .infinity, minHeight: AIRoomsMeasure.plate, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct PresenceActionRow<Label: View>: View {
    var isSelected = false
    let actions: [(String, () -> Void)]
    @ViewBuilder let label: () -> Label
    @ViewState private var hovered = false
    @FocusState private var focusedAction: String?

    var body: some View {
        HStack(spacing: Theme.Space.s4) {
            label()
            if hovered || focusedAction != nil {
                ForEach(actions, id: \.0) { title, action in
                    ScreenLookTactileButton(title: title, variant: .subtle, action: action)
                        .fixedSize()
                        .focused($focusedAction, equals: title)
                }
            }
        }
        .padding(.trailing, Theme.Space.s4)
        .contentShape(Rectangle())
        .background { AIGround(stands: isSelected ? .chosen : .free, hovered: hovered) }
        .screenLookScreenHover { inside, _ in hovered = inside }
        .accessibilityActions {
            ForEach(actions, id: \.0) { title, action in Button(title, action: action) }
        }
    }
}

private struct PeopleCascadeKey: EnvironmentKey {
    static let defaultValue: ScreenLookHoverPopoverGroup? = nil
}

extension EnvironmentValues {
    var peoplePresence: PeoplePresenceActions? {
        get { self[PeoplePresenceKey.self] }
        set { self[PeoplePresenceKey.self] = newValue }
    }

    var peopleCascade: ScreenLookHoverPopoverGroup? {
        get { self[PeopleCascadeKey.self] }
        set { self[PeopleCascadeKey.self] = newValue }
    }
}

/// Browsing a folder is a preview. Only pressing a person or group changes the audience.
private struct GroupPreview: View {
    let group: AIGroupHere
    let list: AIList
    let hands: AIHands
    let level: ScreenLookHoverPopoverGroup
    @Namespace private var walk
    var body: some View {
        MenuCard(group.name) {
            MenuCardLines(high: 360) {
                ForEach(group.things) { thing in
                    let row = AIRoomsRow(thing: thing, side: .line, measure: AIRoomsMeasure(width: 460))
                    AIRoomsRowView(row: row, list: list, hands: hands, walk: walk, into: group.id)
                }
                Color.clear.frame(height: Theme.Space.s16).accessibilityHidden(true)
            }
        }
        .environment(\.peopleCascade, level.submenu)
    }
}

/// A group, wherever its name stands. One press goes in, and everybody in it hears you. The same press goes out.
private struct AIGroupButton<Label: View>: View {
    let group: AIGroupHere
    let list: AIList
    let hands: AIHands
    let choices: [GroupChoice]
    let isChosen: Bool
    var cascade: Bool = true
    @Environment(\.peopleCascade) private var level
    @Environment(\.peoplePresence) private var presence
    @Environment(\.popoverShotStatic) private var shotStatic
    @ViewBuilder let label: (Bool) -> Label
    @ViewState private var hovered = false
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    var body: some View {
        #if DEBUG
        probe?.built.append(group.id)
        #endif
        let button = Button { hands.enter(group.id) } label: { label(hovered) }
            .buttonStyle(TactilePressStyle())
            .onHover { hovered = $0 }
            .contextMenu { AIGroupMenu(list: list, group: group, groups: list.choices(for: group.row, of: choices)) }
            .accessibilityLabel(group.name)
            .accessibilityValue("\(group.everybody.count) AIs\(group.everybody.contains(where: \.needs) ? ", one needs you" : "")")
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            .accessibilityActions { AIListActions(list: list, id: group.id, isPinned: group.row.isPinned, isInside: group.row.parent != nil) }
        return Group {
            if cascade, let level, !group.things.isEmpty {
                button.screenLookHoverPopover(id: group.id, group: level, arrowEdge: .leading,
                                              enabled: !shotStatic, handlesTap: false, contentStamp: group.everybody.map(\.id)) {
                    GroupPreview(group: group, list: list, hands: hands, level: level)
                        .environment(\.peoplePresence, presence)
                }
            } else { button }
        }
    }
}

/// What an AI asks, whole, and the answers to press.
struct AIQuestion: View {
    let ai: AIInList
    let question: CoordinatorDecisionItem
    let width: CGFloat
    /// Its face and its name stand here too: it isn't in a row of its own.
    let showsWho: Bool
    /// It stands under its own line, where the name already is.
    var isUnder = false
    var press: () -> Void = {}
    var answer: ((CoordinatorDecisionItem, String) -> Void)?
    @Environment(\.macLook) private var look
    @Environment(\.openURL) private var openURL

    static let face: CGFloat = 40

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.s8) {
            if showsWho { Button(action: press) { AIFace(ai: ai, size: Self.face) }.buttonStyle(TactilePressStyle()).accessibilityLabel(ai.name) }
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                VStack(alignment: .leading, spacing: 2) {
                    if showsWho { Text(ai.name).font(Theme.Typography.headline).lineLimit(1) }
                    Text(question.displayQuestion).font(Theme.Typography.body.weight(.semibold))
                    if let more = question.distinctSummary { Text(more).font(Theme.Typography.callout).foregroundStyle(P.ink2) }
                }
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
                WrapLayout(look: look, spacing: Double(Theme.Space.s6)) {
                    ForEach(question.quickActions) { choice in
                        ScreenLookTactileButton(title: choice.label, variant: choice.isPrimaryAction ? .primary : .subtle) { answer?(question, choice.id) }
                            .accessibilityLabel("\(choice.label): \(question.title)")
                    }
                    if let proof = question.proofURL {
                        ScreenLookTactileButton(title: Self.proof, symbol: "arrow.up.right.square", variant: .subtle) { openURL(proof) }
                    }
                }
            }
        }
        .padding(.top, isUnder ? 0 : showsWho ? Theme.Space.s4 : Theme.Space.s12)
        .padding(.bottom, Theme.Space.s8)
        .padding(.leading, isUnder ? AIRoomsMeasure.words : 0)
        .frame(width: width, alignment: .leading)
    }

    private static let proof = "Proof"

    /// How tall it will be, so that every row's place is known before one is built.
    static func height(_ ai: AIInList, width: CGFloat, showsWho: Bool, isUnder: Bool) -> CGFloat {
        guard let question = ai.question else { return 0 }
        // A little less than there is: SwiftUI may break a line a point earlier.
        let wide = width - (isUnder ? AIRoomsMeasure.words : showsWho ? face + Theme.Space.s8 : 0) - 4
        var words = TextWidth.height(of: question.displayQuestion, size: 13, weight: .semibold, width: wide)
        if showsWho { words += 16 + 2 }
        if let more = question.distinctSummary { words += 2 + TextWidth.height(of: more, size: 12, width: wide) }
        var lines = 1, at: CGFloat = 0
        for (title, isProof) in question.quickActions.map({ ($0.label, false) }) + (question.proofURL == nil ? [] : [(proof, true)]) {
            let button = TextWidth.of(title, size: ScreenLookControlMetrics.fontSize, weight: .medium) + 2 * ScreenLookControlMetrics.horizontalPadding + (isProof ? 18 : 0)
            if at > 0, at + button > wide { (lines, at) = (lines + 1, 0) }
            at += button + Theme.Space.s6
        }
        let answers = CGFloat(lines) * (ScreenLookControlMetrics.height + Theme.Space.s6) - Theme.Space.s6
        let top = isUnder ? 0 : showsWho ? Theme.Space.s4 : Theme.Space.s12
        return top + max(showsWho ? face : 0, words + Theme.Space.s8 + answers) + Theme.Space.s8
    }
}

/// A search found nobody.
struct AINobody: View {
    var body: some View {
        Text("Nobody found")
            .font(Theme.Typography.callout)
            .foregroundStyle(P.ink3)
            .frame(maxWidth: .infinity, minHeight: AIRoomsMeasure.row, alignment: .leading)
    }
}
