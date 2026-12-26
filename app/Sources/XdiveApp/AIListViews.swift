import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// The person's list of AIs on the screen: what both the strip and the whole list show, and the parts they share.
// The strip itself is in `TeammatesView.swift`.

/// One tile or line of the list as it reads.
enum AIListItem: Identifiable, Equatable {
    case ai(String, ActorSeen, ListRow)
    case group(GroupInside)
    /// The end of an open group. It has no picture: it is where "inside" becomes "outside" for a drag.
    case end(of: String, isPinned: Bool)
    case offer(ReadyMadeGroup)

    var id: String {
        switch self {
        case .ai(let key, _, _): return key
        case .group(let group): return group.row.id
        case .end(let group, _): return Self.endMark + group
        case .offer(let ready): return AIList.offerID(ready)
        }
    }

    static let endMark = "end:"

    /// The person's order with who is here now. Whoever isn't here has no tile and keeps the place.
    static func all(
        _ arrangement: AIArrangement, ais: [(key: String, actor: ActorSeen)], needing: Set<String> = [], hidesEmpty: Bool = false, opensAll: Bool = false
    ) -> [AIListItem] {
        let here = Dictionary(ais.map { ($0.key, $0.actor) }, uniquingKeysWith: { first, _ in first })
        let rows = arrangement.seating(ais.map(\.key)).rows
        var out: [AIListItem] = []
        var at = 0
        /// The rows in `parent`, starting where the last ones ended.
        func add(_ parent: String?, depth: Int, isShown: Bool) -> [ActorSeen] {
            var members: [ActorSeen] = []
            while at < rows.count, rows[at].parent == parent {
                let row = rows[at]
                at += 1
                guard row.isGroup else {
                    guard let actor = here[row.key] else { continue }
                    members.append(actor)
                    if isShown { out.append(.ai(row.id, actor, row)) }
                    continue
                }
                let place = out.count
                let isOpen = opensAll || !row.isFolded
                let inside = add(row.id, depth: depth + 1, isShown: isShown && isOpen)
                members += inside
                guard isShown, !(hidesEmpty && inside.isEmpty) else { continue }
                let needs = inside.contains { needing.contains($0.id) }
                out.insert(.group(GroupInside(row: row, members: inside, needs: needs, isOpen: isOpen, depth: depth)), at: place)
                if isOpen { out.append(.end(of: row.id, isPinned: row.isPinned)) }
            }
            return AIArrangement.distinctMembers(members)
        }
        _ = add(nil, depth: 0, isShown: true)
        return out
    }

    /// The same as the drag knows it.
    func forDragging(length: CGFloat, inTheAir: CGFloat? = nil) -> ReorderRow<String> {
        switch self {
        case .ai(let key, _, let row): return ReorderRow(id: key, kind: .thing, parent: row.parent, isPinned: row.isPinned, length: length)
        case .group(let group):
            return ReorderRow(id: id, kind: .group, parent: group.row.parent, isPinned: group.row.isPinned, length: length, lengthInTheAir: inTheAir)
        case .end(let group, let isPinned): return ReorderRow(id: id, kind: .end, parent: group, isPinned: isPinned, length: length)
        case .offer: return ReorderRow(id: id, kind: .offer, length: length)
        }
    }
}

/// Where the ground of an open group starts or ends.
enum GroundMark: Equatable {
    case start(GroupInside)
    case end(String)
}

extension AIListItem {
    var ground: GroundMark? {
        switch self {
        case .group(let group) where group.isOpen: return .start(group)
        case .end(let id, _): return .end(id)
        default: return nil
        }
    }
}

/// A group with who is in it and here, however deep.
struct GroupInside: Equatable {
    let row: ListRow
    let members: [ActorSeen]
    /// One of them waits for the person.
    let needs: Bool
    let isOpen: Bool
    let depth: Int

    var tint: Color? { row.colour.map { Theme.color(hex: $0) } }

    static func == (lhs: GroupInside, rhs: GroupInside) -> Bool {
        // Nothing here shows how long somebody has been quiet, or what a member is called.
        lhs.row == rhs.row && lhs.members.map(\.id) == rhs.members.map(\.id) && lhs.needs == rhs.needs && lhs.isOpen == rhs.isOpen && lhs.depth == rhs.depth
    }
}

/// The grounds of all open groups, one under the other where one is in another.
struct GroupGrounds: View {
    let spans: [Span]
    let axis: Axis

    struct Span: Identifiable, Equatable {
        let id: String
        let start: CGFloat
        let length: CGFloat
        let depth: Int
        let tint: Color?
        let isLit: Bool
    }

    /// How far the ground of a group inside another one stays from its edge.
    static let step: CGFloat = 2

    static func spans(_ marks: [GroundMark?], places: RowPlaces<String>, lit: String?) -> [Span] {
        var starts: [String: (CGFloat, GroupInside)] = [:]
        var out: [Span] = []
        for (mark, start) in zip(marks, places.starts) {
            switch mark {
            case .start(let group): starts[group.row.id] = (start, group)
            case .end(let id):
                guard let (from, group) = starts[id] else { continue }
                out.append(Span(id: id, start: from, length: start - from, depth: group.depth, tint: group.tint, isLit: lit == id))
            case nil: break
            }
        }
        return out.sorted { $0.depth < $1.depth }
    }

    var body: some View {
        ForEach(spans) { span in
            let inset = CGFloat(span.depth) * Self.step
            GroupGround(tint: span.tint, isLit: span.isLit, cornerRadius: Theme.Radius.concentricOuter(inner: Theme.Radius.card, inset: Theme.Space.s4 - inset))
                .frame(width: axis == .horizontal ? span.length : nil, height: axis == .horizontal ? nil : span.length)
                .padding(axis == .horizontal ? .vertical : .trailing, inset)
                .padding(axis == .horizontal ? .leading : .top, span.start)
                .padding(axis == .horizontal ? [] : .leading, CGFloat(span.depth) * AIWholeList.indent)
                .transition(.opacity)
        }
    }
}

/// Everything a drag does, and what else can be done with one AI or group: for a right click, the "…" and VoiceOver.
struct AIListMenu: View {
    let list: AIList
    let id: String
    let isGroup: Bool
    let isPinned: Bool
    let isInGroup: Bool
    /// An AI with its helpers. It has no name, colour or sign of its own.
    let isNest: Bool
    let wayBack: GroupChoice?
    let groups: [GroupChoice]

    init(_ list: AIList, _ row: ListRow, groups: [GroupChoice]) {
        self.list = list
        id = row.id
        isGroup = row.isGroup
        isPinned = row.isPinned
        isInGroup = row.parent != nil && row.parent != AIArrangement.nest + row.id
        isNest = row.starter != nil
        wayBack = list.wayBack(row.id)
        self.groups = groups
    }

    var body: some View {
        pin
        Menu {
            ForEach(groups) { group in
                Button(group.name) { list.dropped([id], at: .into(group.id)) }
            }
            if !groups.isEmpty { Divider() }
            Button("New group…") { list.group([id]) }
        } label: {
            Label("Move to group", systemImage: "folder")
        }
        if let wayBack {
            Button { list.goBack([id], to: wayBack.id) } label: { Label("Back to \(wayBack.name)", systemImage: "arrow.uturn.backward") }
        }
        if isInGroup {
            Button { list.takeOut([id]) } label: { Label("Take out of the group", systemImage: "arrow.up.forward.square") }
        }
        steps
        Divider()
        if isGroup { ofAGroup } else {
            Button { list.fitting = .character([id]) } label: { Label("Character…", systemImage: "theatermasks") }
        }
    }

    private var pin: some View {
        Button { list.pin([id], !isPinned) } label: { Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") }
    }

    @ViewBuilder private var steps: some View {
        Button { list.step(id, by: -1) } label: { Label("Move up", systemImage: "arrow.up") }
        Button { list.step(id, by: 1) } label: { Label("Move down", systemImage: "arrow.down") }
    }

    @ViewBuilder private var ofAGroup: some View {
        if !isNest {
            Button { list.naming = id } label: { Label("Rename…", systemImage: "pencil") }
            Button { list.fitting = .look(id) } label: { Label("Color and icon…", systemImage: "paintpalette") }
        }
        Button { list.takeApart(id) } label: { Label("Take the group apart", systemImage: "square.on.square.dashed") }
    }
}

/// The same for VoiceOver, which reads actions one by one and has no submenus.
struct AIListActions: View {
    let list: AIList
    let row: ListRow

    var body: some View {
        Button("Move up") { list.step(row.id, by: -1) }
        Button("Move down") { list.step(row.id, by: 1) }
        Button("Move into the group above") { if let group = list.groupAbove(row.id) { list.move([row.id], to: .into(group)) } }
        if row.parent != nil { Button("Take out of the group") { list.takeOut([row.id]) } }
        Button(row.isPinned ? "Unpin" : "Pin") { list.pin([row.id], !row.isPinned) }
    }
}

/// The "…" that comes with the pointer.
struct MoreButton<Items: View>: View {
    let name: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(P.ink)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .frame(width: 22, height: 20)
        .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
        .accessibilityLabel("More for \(name)")
    }
}

/// The small pin on what is pinned.
struct PinMark: View {
    var body: some View {
        Image(systemName: "pin.fill")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(P.ink3)
            .rotationEffect(.degrees(40))
            .accessibilityHidden(true)
    }
}

/// A group's name while it is typed. All of it is chosen, so the first key replaces it.
struct GroupNameField: View {
    let list: AIList
    let id: String
    @ViewState private var text: String
    @FocusState private var isTyping: Bool

    init(_ list: AIList, id: String, name: String) {
        self.list = list
        self.id = id
        _text = ViewState(initialValue: name)
    }

    var body: some View {
        TextField("Name", text: $text)
            .textFieldStyle(.plain)
            .focused($isTyping)
            .onSubmit { list.rename(id, text) }
            .onChange(of: isTyping) { _, now in if !now, list.naming == id { list.rename(id, text) } }
            .onAppear { isTyping = true }
            .accessibilityLabel("Group name")
    }
}

/// What somebody else did to the list, until the menu closes or something else is done.
struct TheirStepLine: View {
    let says: String
    let undo: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.s8) {
            Text(says)
                .font(Theme.Typography.callout)
                .foregroundStyle(P.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            ScreenLookTactileButton(title: "Undo", symbol: "arrow.uturn.backward", variant: .secondary, action: undo)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
    }
}

/// The room somebody is in. A click goes there.
struct RoomLink: View {
    let name: String
    let go: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: go) {
            Text(name)
                .underline(hovered)
                .foregroundStyle(hovered ? P.ink : P.ink2)
                .lineLimit(1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("Go to \(name)")
    }
}
