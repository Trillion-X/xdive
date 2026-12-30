import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// The person's AIs in their groups. On the left is who, or which group. On the right is what is there: a group's faces, and
// a line for each of its people once somebody went in. The left side never moves, and the menu keeps its size.
// What one row looks like is in `AIRoomsRow.swift`.

/// An AI that is here, and the helpers it started.
struct AIInList: Identifiable, Equatable {
    /// What the list moves: its own tile, or the one it shares with its helpers.
    var id: String
    let key: String
    let actor: ActorSeen
    let face: String
    var isPinned = false
    /// The groups it has a place in.
    var groups: Set<String> = []
    var helpers: [AIInList] = []
    /// It waits for the person. `question` is what it asked.
    var needs = false
    var question: CoordinatorDecisionItem?
    var isPicked = false
    /// What the person says right now is for this one.
    var hears = false
    /// Live is on, and it can't hear that.
    var isDeaf = false
    var isOnCall = false
    var speechLevel: Double?
    /// Set while the AIs of all rooms are shown.
    var room: RoomSummary?
    /// Its program and its model, each only where not all of those around it have the same.
    var marks: [String] = []

    init(key: String, actor: ActorSeen, face: String) {
        (id, self.key, self.face) = (key, key, face)
        // How long somebody has been quiet changes all the time, and nothing here says it.
        var actor = actor
        actor.idleSeconds = nil
        self.actor = actor
    }

    var name: String { Self.name(for: actor) }

    static func name(for actor: ActorSeen) -> String {
        let rows = ActiveActors.tileRows(for: actor)
        return rows.label ?? rows.title ?? ActiveActors.shortName(for: actor.name)
    }

    var activityLine: String? { hears && !needs ? "Hears you" : ActiveActors.activityLine(for: actor, needsAttention: needs) }

    /// The question has its own answers directly below the name in an open group.
    var title: String? {
        if question != nil { return nil }
        if let activityLine { return activityLine }
        let rows = ActiveActors.tileRows(for: actor)
        return rows.label == nil ? nil : rows.title
    }

    /// One that sleeps has the same way out as one on the call.
    var canBeTakenOut: Bool { isOnCall || actor.rests == true }

    /// Nothing goes on there, as far as anybody can tell. One whose program is closed sleeps when it is picked, too, and opens its eyes as soon
    /// as it hears them.
    var rests: Bool { !actor.speaking && !needs && (actor.rests == true ? !hears : actor.atWork == false && !isPicked) }

}

/// A group with what is in it, and everybody who is there, however deep, each once.
struct AIGroupHere: Identifiable, Equatable {
    let row: ListRow
    let name: String
    let things: [AIThing]
    let everybody: [AIInList]

    var id: String { row.id }
    var tint: Color? { row.colour.map { Theme.color(hex: $0) } }

    init(row: ListRow, name: String, things: [AIThing]) {
        (self.row, self.name, self.things) = (row, name, things)
        var seen = Set<String>()
        everybody = things.flatMap(\.everybody).filter { seen.insert($0.key).inserted }
    }
}

/// What a list holds: an AI, or a group.
enum AIThing: Identifiable, Equatable {
    case ai(AIInList)
    case group(AIGroupHere)

    var id: String {
        switch self {
        case .ai(let ai): return ai.id
        case .group(let group): return group.id
        }
    }

    var everybody: [AIInList] {
        switch self {
        case .ai(let ai): return [ai]
        case .group(let group): return group.everybody
        }
    }

    /// The person's order with who is here now. Whoever isn't here has no face and keeps the place.
    static func read(_ arrangement: AIArrangement, ais: [AIInList], name: (ListRow) -> String, hidesEmpty: Bool = false) -> [AIThing] {
        let here = Dictionary(ais.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = arrangement.seating(ais.map(\.key)).rows
        var at = 0
        func level(_ parent: String?) -> [AIThing] {
            var out: [AIThing] = []
            while at < rows.count, rows[at].parent == parent {
                let row = rows[at]
                at += 1
                guard row.isGroup else {
                    if var ai = here[row.key] {
                        (ai.id, ai.isPinned) = (row.id, row.isPinned)
                        out.append(.ai(ai))
                    }
                    continue
                }
                let things = level(row.id)
                guard row.starter != nil else {
                    let group = AIGroupHere(row: row, name: name(row), things: things)
                    if !hidesEmpty || !group.everybody.isEmpty { out.append(.group(group)) }
                    continue
                }
                // An AI and the helpers it started are one.
                let all = things.flatMap(\.everybody)
                guard var starter = all.first, starter.key == row.starter else {
                    out += things
                    continue
                }
                (starter.id, starter.isPinned) = (row.id, row.isPinned)
                starter.helpers = all.dropFirst().flatMap { helper -> [AIInList] in
                    var alone = helper
                    alone.helpers = []
                    return [alone] + helper.helpers
                }
                out.append(.ai(starter))
            }
            return out
        }
        return level(nil)
    }

    /// The group with this id, however deep it is.
    static func group(_ id: String, in things: [AIThing]) -> AIGroupHere? {
        for case .group(let group) in things {
            if let found = group.id == id ? group : self.group(id, in: group.things) { return found }
        }
        return nil
    }
}

/// What the list measures in a menu that is this wide.
struct AIRoomsMeasure: Equatable {
    /// A name or a line, and the air above and below it, where the lifted one's shadow falls.
    static let plate: CGFloat = 40
    static let air: CGFloat = 2
    static let row: CGFloat = plate + 2 * air
    static let face: CGFloat = 32
    /// Every face, and every sign of a group, stands in the middle of this.
    static let post: CGFloat = 34
    /// Where words begin on a plate.
    static let words: CGFloat = Theme.Space.s4 + post + Theme.Space.s8
    /// Between the AIs in no group and the groups.
    static let gap: CGFloat = Theme.Space.s8
    /// Twelve rows fit, and half of the next one (reclaiming the space freed by the single-row header),
    /// so a longer list shows that it goes on while staying locked at the popover ceiling during drag.
    static let most: CGFloat = 12.5 * row
    static let least: CGFloat = 4 * row

    let width: CGFloat

    var left: CGFloat { min(200, max(148, (width * 0.302).rounded())) }
    var right: CGFloat { max(0, width - left - Theme.Space.s12) }
}

/// Where the faces of a group stand: side by side, closer together when there are many, and in more lines when even that
/// isn't enough.
struct AICrowd: Equatable {
    static let line: CGFloat = 38
    /// This much of a face can always be seen.
    static let least: CGFloat = 26

    let count: Int
    let step: CGFloat
    private let perLine: Int

    init(_ count: Int, width: CGFloat) {
        let face = AIRoomsMeasure.face, free = face + Theme.Space.s6
        func fit(_ step: CGFloat) -> Int { max(1, Int((width - face) / step) + 1) }
        // As few lines as it takes, and in them as much room for each as there is.
        let lines = max(1, (count + fit(Self.least) - 1) / fit(Self.least))
        self.count = count
        perLine = max(fit(free), (count + lines - 1) / lines)
        step = perLine > 1 ? min(free, (width - face) / CGFloat(perLine - 1)) : face
    }

    var isClose: Bool { step < AIRoomsMeasure.face }
    var height: CGFloat { CGFloat(max(1, (count + perLine - 1) / perLine)) * Self.line }

    func place(_ index: Int) -> CGPoint { CGPoint(x: CGFloat(index % perLine) * step, y: CGFloat(index / perLine) * Self.line) }

    /// The face at this point. The next one stands in front of it.
    func face(at point: CGPoint) -> Int? {
        (0..<count).last { CGRect(origin: place($0), size: CGSize(width: AIRoomsMeasure.face, height: Self.line)).contains(point) }
    }
}

/// What can be done with an AI besides giving it a place. A menu offers what is there.
struct AIHands {
    var press: (AIInList) -> Void = { _ in }
    var enter: (String) -> Void = { _ in }
    /// The pointer came to an AI, or left it.
    var point: (AIInList, Bool, ActorHoverAnchorBox) -> Void = { _, _, _ in }
    var answer: ((CoordinatorDecisionItem, String) -> Void)?
    var goToRoom: ((RoomSummary) -> Void)?
    var openIn: ((ActorSeen) -> Void)?
    var viewSurface: ((ActorSeen) -> Void)?
    var viewAllSurfaces: (() -> Void)?
    var dropNote: ((ActorSeen) -> Void)?
    var invite: ((ActorSeen) -> Void)?
    var leave: ((ActorSeen) -> Void)?
    var rename: ((ActorSeen) -> Void)?
    var setRole: ((ActorSeen) -> Void)?
    var clearRole: ((ActorSeen) -> Void)?
}

/// The list in the menu.
struct AIRooms: View {
    @ObservedObject var list: AIList
    let ais: [AIInList]
    let width: CGFloat
    /// Only some are shown, so a group without any of them isn't.
    var hidesEmpty = false
    let memory: ListMemory
    let hands: AIHands
    var browsing: Binding<String?>? = nil
    @Namespace private var walk
    @Environment(\.peoplePresence) private var presence
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        let measure = AIRoomsMeasure(width: width)
        let things = AIThing.read(list.arrangement, ais: ais, name: list.name(of:), hidesEmpty: hidesEmpty)
        let open = presence != nil ? nil : (browsing == nil ? list.inside : browsing?.wrappedValue).flatMap { AIThing.group($0, in: things) }
        let found = (browsing == nil ? list.search : nil).map { self.found($0, in: things) }
        let names = self.names(things, open: found == nil ? open : nil, measure: measure)
        let lines = open.map { self.lines(of: $0, measure: measure) } ?? []
        let beside = length(lines) + (open?.row.parent == nil ? 0 : AIRoomsMeasure.row)
        let bottom = presence == nil ? 0 : Theme.Space.s16
        let height = min(AIRoomsMeasure.most, max(AIRoomsMeasure.row, max(length(names), beside) + bottom))
        let _ = memory.reads(found ?? open?.things ?? things)
        ZStack(alignment: .topLeading) {
            if let found { results(found, measure: measure).transition(.opacity) } else {
                if presence != nil {
                    AIRowsScroll {
                        VStack(spacing: 0) {
                            ForEach(names, id: \.id) { row(for: $0) }
                        }
                        .padding(.bottom, 16)
                    }
                } else {
                    overview(names, isOpen: open != nil, measure: measure).transition(.opacity)
                }
                if let open {
                    inside(open, lines, measure: measure)
                        .frame(width: measure.right)
                        .padding(.leading, measure.left + Theme.Space.s12)
                        .transition(.opacity)
                }
            }
        }
        .frame(minHeight: min(AIRoomsMeasure.least, height), idealHeight: height, maxHeight: height, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your AIs")
    }

    private func length(_ rows: [AIRoomsRow]) -> CGFloat { rows.reduce(0) { $0 + $1.length } }

    // MARK: Rows

    /// Everything that stands in no group, and every group.
    private func names(_ things: [AIThing], open: AIGroupHere?, measure: AIRoomsMeasure) -> [AIRoomsRow] {
        let way = open.map { [$0.id] + list.arrangement.above($0.id) } ?? []
        let choices = list.groups
        func isGroup(_ thing: AIThing) -> Bool { if case .group = thing { return true } else { return false } }
        return things.enumerated().map { at, thing in
            let startsAKind = at > 0 && isGroup(things[at - 1]) != isGroup(thing)
            var row = AIRoomsRow(thing: thing, side: open == nil ? .whole : .name, measure: measure, gap: startsAKind ? AIRoomsMeasure.gap : 0)
            (row.isNaming, row.choices) = (list.naming == thing.id, choices)
            guard case .group(let group) = thing else { return row }
            row.stands = way.first == group.id && list.picked.isEmpty ? .chosen : way.contains(group.id) ? .open : .free
            // While the other side shows one group, who waits in the others can't be seen there.
            row.hasNews = open != nil && !way.contains(group.id) && group.everybody.contains(where: \.needs)
            return row
        }
    }

    private func lines(of group: AIGroupHere, measure: AIRoomsMeasure) -> [AIRoomsRow] {
        let choices = list.groups
        return marked(group.things).map { thing in
            var row = AIRoomsRow(thing: thing, side: .line, measure: measure)
            (row.isNaming, row.choices) = (list.naming == thing.id, choices)
            return row
        }
    }

    /// Program and model are shown only where they tell two apart.
    private func marked(_ things: [AIThing]) -> [AIThing] {
        let brands = things.map { thing in
            if case .ai(let ai) = thing { return ActiveActors.harnessAndModel(for: ai.actor) } else { return (harness: String?.none, model: String?.none) }
        }
        let programs = Set(brands.compactMap(\.harness)).count > 1, models = Set(brands.compactMap(\.model)).count > 1
        guard programs || models else { return things }
        return zip(things, brands).map { thing, brand in
            guard case .ai(var ai) = thing else { return thing }
            ai.marks = [programs ? brand.harness : nil, models ? brand.model : nil].compactMap { $0 }
            return .ai(ai)
        }
    }

    // MARK: Who, or which group

    private func overview(_ rows: [AIRoomsRow], isOpen: Bool, measure: AIRoomsMeasure) -> some View {
        let resting = rows.map(\.forDragging)
        return AIRowsScroll {
            AIRowsInMotion(drag: list.names, beside: list.lines, rows: rows, resting: resting, ended: { memory.scrolling(false) }) { row(for: $0) }
                .background(alignment: .leading) {
                    if !shotStatic {
                        ReorderSight(list.names, axis: .vertical, rows: resting, spacing: 0, isOn: list.naming == nil, grabs: { face(at: $0, in: rows) }) { memory.scrolling(true) }
                            .frame(width: isOpen ? measure.left : nil)
                    }
                }
        }
        .overlay(alignment: .topLeading) {
            ReorderFloat(list.names, axis: .vertical) { id in
                if let row = rows.first(where: { $0.id == id }) { floating(row, width: measure.left) } else if let ai = rows.lazy.flatMap(\.thing.everybody).first(where: { $0.id == id }) {
                    AIFace(ai: ai)
                }
            }
        }
    }

    private func row(for row: AIRoomsRow, into group: String? = nil) -> some View { AIRoomsRowView(row: row, list: list, hands: hands, walk: walk, into: group) }

    private func floating(_ row: AIRoomsRow, width: CGFloat) -> some View {
        var row = row
        row.side = row.side == .whole ? .name : row.side
        return AIRoomsRowView(row: row, list: list, hands: hands, walk: walk, isInTheAir: true)
            .frame(width: width)
            .overlay(alignment: .topTrailing) {
                if let now = list.names.now ?? list.lines.now, now.ids.count > 1 { CountBadge(count: now.ids.count) }
            }
    }

    /// The face of a group under this point of the list: along it first, then across.
    private func face(at point: CGPoint, in rows: [AIRoomsRow]) -> (id: String, place: CGRect)? {
        var start: CGFloat = 0
        for row in rows {
            guard point.x >= start + row.length else {
                guard let faces = row.faces else { return nil }
                let corner = CGPoint(x: faces.corner.x, y: start + faces.corner.y)
                guard let index = faces.crowd.face(at: CGPoint(x: point.y - corner.x, y: point.x - corner.y)) else { return nil }
                let place = faces.crowd.place(index), side = AIRoomsMeasure.face
                return (faces.ais[index].id, CGRect(x: corner.y + place.y, y: corner.x + place.x, width: side, height: side))
            }
            start += row.length
        }
        return nil
    }

    // MARK: The open group

    @ViewBuilder
    private func inside(_ group: AIGroupHere, _ lines: [AIRoomsRow], measure: AIRoomsMeasure) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // A group in another one isn't on the left, so its name stands here, and the way out with it.
            if group.row.parent != nil { row(for: head(group, measure: measure)) }
            // The field says that nobody is there.
            if !lines.isEmpty {
                let resting = lines.map(\.forDragging)
                AIRowsScroll {
                    AIRowsInMotion(drag: list.lines, rows: lines, resting: resting, ended: { memory.scrolling(false) }) { row(for: $0, into: group.id) }
                        .background {
                            if !shotStatic {
                                ReorderSight(list.lines, axis: .vertical, rows: resting, spacing: 0, isOn: list.naming == nil, grabs: { face(at: $0, in: lines) }) { memory.scrolling(true) }
                            }
                        }
                }
                .overlay(alignment: .topLeading) {
                    ReorderFloat(list.lines, axis: .vertical) { id in
                        if let row = lines.first(where: { $0.id == id }) { floating(row, width: measure.right) } else if let ai = lines.lazy.flatMap(\.thing.everybody).first(where: { $0.id == id }) {
                            AIFace(ai: ai)
                        }
                    }
                }
            }
        }
        .id(group.id)
    }

    private func head(_ group: AIGroupHere, measure: AIRoomsMeasure) -> AIRoomsRow {
        var row = AIRoomsRow(thing: .group(group), side: .head, measure: measure)
        (row.isNaming, row.choices) = (list.naming == group.id, list.groups)
        row.stands = list.picked.isEmpty ? .chosen : .open
        return row
    }

    // MARK: Looking for somebody

    /// Everybody with all these words in the name, the chat, the program, the room or the group.
    private func found(_ search: String, in things: [AIThing]) -> [AIThing] {
        let words = search.lowercased().split(separator: " ").map(String.init)
        let groups = Dictionary(list.groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let all = things.flatMap(\.everybody).flatMap { [$0] + $0.helpers }.filter { seen.insert($0.key).inserted }
        return marked(all.filter { ai in
            let says = Self.words(of: ai, groups: ai.groups.compactMap { groups[$0] })
            return words.allSatisfy(says.contains)
        }.map(AIThing.ai))
    }

    static func words(of ai: AIInList, groups: [String] = []) -> String {
        let actor = ai.actor
        return ([actor.name, actor.sessionTitle, actor.harnessId, actor.harnessKind, actor.provider, actor.model, ai.room?.name] + groups)
            .compactMap { $0?.lowercased().replacingOccurrences(of: "-", with: " ") }.joined(separator: "\n")
    }

    @ViewBuilder
    private func results(_ found: [AIThing], measure: AIRoomsMeasure) -> some View {
        if found.isEmpty { AINobody() } else {
            let choices = list.groups
            let rows = found.map { thing in
                var row = AIRoomsRow(thing: thing, side: .found, measure: measure)
                row.choices = choices
                return row
            }
            AIRowsScroll { SeenRows(rows, axis: .vertical, length: { $0.length }) { row(for: $0) } }
        }
    }
}

/// Scrolls when it has to at locked 60fps (zero per-frame animated `.mask()` recomposition).
/// Static captures size tightly to content when short and soften the bottom overflow edge cleanly.
private struct AIRowsScroll<Rows: View>: View {
    @ViewBuilder let rows: Rows
    @Environment(\.popoverShotStatic) private var shotStatic

    /// Room for the shadow of what is lifted, which a scroll view would cut off.
    private static var edge: CGFloat { Theme.Space.s6 }

    var body: some View {
        if shotStatic {
            StaticClampedRows {
                rows.padding(.horizontal, Self.edge)
            }
            .clipped()
            .mask {
                GeometryReader { geo in
                    let h = geo.size.height
                    // Soften bottom edge only when tall enough to overflow; short search results stay 100% crisp.
                    let fadeHeight: CGFloat = h > 300 ? 28 : 0
                    VStack(spacing: 0) {
                        Color.black
                        if fadeHeight > 0 {
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: fadeHeight)
                        }
                    }
                }
            }
            .padding(.horizontal, -Self.edge)
        } else {
            softEdge(
                ScrollView(.vertical) { rows.padding(.horizontal, Self.edge) }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.never)
            )
            .padding(.horizontal, -Self.edge)
        }
    }

    @ViewBuilder
    private func softEdge<V: View>(_ view: V) -> some View {
        if #available(macOS 26.0, *) {
            view.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            view
        }
    }
}

/// Sizes tightly to its child's natural height up to the proposed bound so static captures
/// neither stretch 1 search match into a blank void nor push headers/composer off-screen.
private struct StaticClampedRows: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let w = proposal.width ?? natural.width
        let h = proposal.height.map { min($0, natural.height) } ?? natural.height
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let natural = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        child.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: natural.height))
    }
}

/// The rows in their order, or making room for the one in the air. Something held over one of them lights it up, from this
/// list or from the one beside it.
private struct AIRowsInMotion<Content: View>: View {
    @ObservedObject var drag: ReorderDrag<String>
    @ObservedObject var beside: ReorderDrag<String>
    let rows: [AIRoomsRow]
    let resting: [ReorderRow<String>]
    let ended: () -> Void
    @ViewBuilder let content: (AIRoomsRow) -> Content

    init(
        drag: ReorderDrag<String>, beside: ReorderDrag<String>? = nil, rows: [AIRoomsRow], resting: [ReorderRow<String>], ended: @escaping () -> Void,
        @ViewBuilder content: @escaping (AIRoomsRow) -> Content
    ) {
        (_drag, _beside) = (ObservedObject(wrappedValue: drag), ObservedObject(wrappedValue: beside ?? drag))
        (self.rows, self.resting, self.ended, self.content) = (rows, resting, ended, content)
    }

    private var shown: [AIRoomsRow] {
        guard let now = drag.now ?? beside.now else { return rows }
        let around = ReorderDrag.around(drag.now, tiles: rows, rows: resting)
        return around.tiles.map { one in
            var one = one
            one.isLit = now.lit == one.id
            if around.held.contains(one.id) {
                one.isHeld = true
                one.length = AIRoomsMeasure.row
            }
            if let now = drag.now, now.isGuest { one.away = Set(now.ids) }
            return one
        }
    }

    var body: some View {
        SeenRows(shown, axis: .vertical, length: { $0.length }, keepsPlace: drag.now == nil, comes: .opacity, under: { _ in EmptyView() }, content: content)
            .onChange(of: drag.now == nil) { _, isOver in if isOver { ended() } }
    }
}

/// How many go along with the one in the air.
private struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(Theme.Typography.monoStrong)
            .foregroundStyle(P.buttonPrimaryText)
            .padding(.horizontal, Theme.Space.s6)
            .frame(minWidth: 18, minHeight: 18)
            .background(Capsule().fill(P.canopy))
            .offset(x: Theme.Space.s4, y: -Theme.Space.s6)
    }
}

/// As tall as what is in it wants to be, and never taller than there is room. Then the list in it gives way, so whatever
/// stands above and below it can still be seen.
struct GivesWay: Layout {
    let most: CGFloat

    // The last AI may just have gone, and then there is nothing inside.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let inside = subviews.first else { return .zero }
        let wants = inside.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return wants.height > most ? inside.sizeThatFits(ProposedViewSize(width: proposal.width, height: most)) : wants
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
