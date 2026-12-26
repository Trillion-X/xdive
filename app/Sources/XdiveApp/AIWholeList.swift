import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// What a line of the whole list shows. A line is drawn again only when this changes.
struct AILineLook: Identifiable, Equatable {
    var item: AIListItem
    var depth = 0
    /// The face of an AI, or the first faces of a group.
    var faces: [String] = []
    var room: RoomSummary?
    var isChosen = false
    var isNaming = false
    var isLit = false
    /// Only its place: it is in the air.
    var isHeld = false
    var needs = false
    var choices: [GroupChoice] = []

    var id: String { item.id }

    var length: CGFloat {
        if case .end = item { return 0 }
        return AIWholeList.rowHeight
    }
}

/// Every AI on a line of its own, for tidying up: folding groups, any depth, a search, and several at once.
struct AIWholeList: View {
    static let rowHeight: CGFloat = 36
    static let gap: CGFloat = 2
    static let indent: CGFloat = 16
    static let maxHeight: CGFloat = 396
    /// When something else needs the room, at least four lines stay.
    static let leastHeight: CGFloat = 4 * rowHeight + 3 * gap

    @ObservedObject var list: AIList
    let ais: [(key: String, actor: ActorSeen)]
    let faces: [String: String]
    var needing: Set<String> = []
    /// Set while all rooms are shown, by their ids.
    var rooms: [String: RoomSummary] = [:]
    var hidesEmpty = false
    var onMessage: (([ActorSeen]) -> Void)?
    var onRename: ((ActorSeen) -> Void)?
    var onGoToRoom: ((RoomSummary) -> Void)?
    @ViewState private var search = ""
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        let lines = lines
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack(spacing: Theme.Space.s6) {
                WholeListButton(list: list)
                ScreenLookSearchField(prompt: "Search", text: $search, isStatic: shotStatic)
            }
            LinesInMotion(drag: list.inList, lines: lines, resting: lines.map { $0.item.forDragging(length: $0.length) }, isOn: words.isEmpty) { line($0, order: lines) } inTheAir: { floating($0) }
            if !list.chosen.isEmpty { chosenBar.transition(.opacity) }
        }
    }

    // MARK: Lines

    private var lines: [AILineLook] {
        let groups = list.groups
        let isSearching = !words.isEmpty
        let items = AIListItem.all(list.arrangement, ais: isSearching ? found : ais, needing: needing, hidesEmpty: hidesEmpty || isSearching, opensAll: isSearching)
        var depth = 0
        var lines = items.map { item -> AILineLook in
            var line = AILineLook(item: item)
            switch item {
            case .ai(let key, let actor, let row):
                line.depth = depth
                line.faces = [face(of: actor)]
                line.room = rooms[actor.roomID ?? "main"]
                line.needs = needing.contains(actor.id)
                line.isChosen = list.chosen.contains(key)
                line.choices = list.choices(for: row, of: groups)
            case .group(let group):
                line.depth = depth
                line.faces = group.members.prefix(3).map(face)
                line.isChosen = list.chosen.contains(item.id)
                line.isNaming = list.naming == item.id
                line.choices = list.choices(for: group.row, of: groups)
                if group.isOpen { depth += 1 }
            case .end: depth -= 1
            case .offer: break
            }
            return line
        }
        if !isSearching, !hidesEmpty { lines += list.offers.map { AILineLook(item: .offer($0)) } }
        return lines
    }

    private func face(of actor: ActorSeen) -> String { faces[actor.id] ?? PopoverView.avatarIdentityKey(for: actor) }

    // MARK: Search

    private var words: [String] { search.lowercased().split(separator: " ").map(String.init) }

    /// Who has every word in the name, the chat, the app or the room.
    private var found: [(key: String, actor: ActorSeen)] {
        ais.filter { one in
            let all = Self.words(of: one.actor, room: rooms[one.actor.roomID ?? "main"]?.name)
            return words.allSatisfy(all.contains)
        }
    }

    static func words(of actor: ActorSeen, room: String?) -> String {
        [actor.name, actor.sessionTitle, actor.harnessId, actor.harnessKind, actor.provider, actor.model, room]
            .compactMap { $0?.lowercased().replacingOccurrences(of: "-", with: " ") }.joined(separator: "\n")
    }

    // MARK: Lines on the screen

    @ViewBuilder
    private func line(_ line: AILineLook, order: [AILineLook]) -> some View {
        if line.isHeld { KeptPlace(cornerRadius: Theme.Radius.button)
                .frame(height: Self.rowHeight)
                .padding(.leading, CGFloat(line.depth) * Self.indent)
        } else {
            AILine(line: line, list: list, onGoToRoom: onGoToRoom, onPress: { press(line, order: order) }, onMessage: onMessage, onRename: onRename)
        }
    }

    private func floating(_ line: AILineLook) -> some View {
        AILine(line: line, list: list, isInTheAir: true, onPress: {})
    }

    private func press(_ line: AILineLook, order: [AILineLook]) {
        let keys = NSEvent.modifierFlags
        if case .group(let group) = line.item, keys.intersection([.shift, .command]).isEmpty { return list.fold(line.id, group.isOpen) }
        let shown = order.filter { if case .end = $0.item { return false } else if case .offer = $0.item { return false } else { return true } }
        list.choose(line.id, adding: keys.contains(.command), through: keys.contains(.shift), of: shown.map(\.id))
    }

    // MARK: Several at once

    private var chosenBar: some View {
        let ids = list.arrangement.rows.map(\.id).filter(list.chosen.contains)
        let allPinned = ids.allSatisfy { list.arrangement.row($0)?.isPinned == true }
        let isInside = ids.contains { list.arrangement.row($0)?.parent != nil }
        return HStack(spacing: Theme.Space.s6) {
            ScreenLookTactileButton(title: "Group", symbol: "folder.badge.plus", variant: .subtle) { list.group(ids) }
            ScreenLookTactileButton(title: allPinned ? "Unpin" : "Pin", symbol: allPinned ? "pin.slash" : "pin", variant: .subtle) { list.pin(ids, !allPinned) }
            ScreenLookTactileButton(title: "Character", symbol: "theatermasks", variant: .subtle) { list.fitting = .character(list.chosenAIs) }
                .disabled(list.chosenAIs.isEmpty)
            if let onMessage {
                ScreenLookTactileButton(title: "Message", symbol: "bubble.left", variant: .subtle) { onMessage(actors(list.chosenAIs)) }
                    .disabled(list.chosenAIs.isEmpty)
            }
            ScreenLookTactileButton(title: "Take out", symbol: "arrow.up.forward.square", variant: .subtle) { list.takeOut(ids) }
                .disabled(!isInside)
            Spacer(minLength: 0)
            ScreenLookTactileButton(symbol: "xmark", variant: .subtle) { list.chooseNone() }
                .accessibilityLabel("Choose none")
        }
    }

    private func actors(_ keys: [String]) -> [ActorSeen] {
        ais.filter { keys.contains($0.key) }.map(\.actor)
    }
}

/// As tall as what is in it wants to be, and never taller than there is room. Then the list in it gives way, so whatever
/// stands above and below it can still be seen.
struct GivesWay: Layout {
    let most: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let wants = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return wants.height > most ? subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: most)) : wants
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// The lines in their order, or making room for the ones in the air.
private struct LinesInMotion<Line: View, Floating: View>: View {
    @ObservedObject var drag: ReorderDrag<String>
    let lines: [AILineLook]
    let resting: [ReorderRow<String>]
    /// What a search found isn't in an order anybody made.
    let isOn: Bool
    @ViewBuilder let line: (AILineLook) -> Line
    @ViewBuilder let inTheAir: (AILineLook) -> Floating
    @Environment(\.popoverShotStatic) private var shotStatic

    private var shown: [AILineLook] {
        guard let now = drag.now else { return lines }
        let around = ReorderDrag.around(now, tiles: lines, rows: resting)
        var depth = 0
        return around.tiles.map { one in
            var one = one
            one.isHeld = around.held.contains(one.id)
            one.isLit = now.lit == one.id
            // The place that is kept shows how deep it would be there.
            if one.isHeld { one.depth = depth } else if case .end = one.item { depth -= 1 } else if case .group(let group) = one.item, group.isOpen { depth += 1 }
            return one
        }
    }

    var body: some View {
        let shown = shown
        let length = min(AIWholeList.maxHeight, max(0, shown.reduce(-AIWholeList.gap) { $0 + $1.length + AIWholeList.gap }))
        Group {
            if shotStatic {
                Color.clear.overlay(alignment: .top) { rows(shown) }.clipped()
            } else {
                ScrollView(.vertical) { rows(shown) }.scrollBounceBehavior(.basedOnSize).scrollIndicators(.never).modifier(ChatStreamScrollFadeModifier())
            }
        }
        .frame(minHeight: min(AIWholeList.leastHeight, length), idealHeight: length, maxHeight: length)
        .overlay(alignment: .topLeading) {
            ReorderFloat(drag, axis: .vertical) { id in
                if let one = lines.first(where: { $0.id == id }) {
                    inTheAir(one).overlay(alignment: .topTrailing) { if let now = drag.now, now.ids.count > 1 { CountBadge(count: now.ids.count) } }
                }
            }
        }
    }

    private func rows(_ shown: [AILineLook]) -> some View {
        SeenRows(
            shown, axis: .vertical, spacing: AIWholeList.gap, length: { $0.length }, keepsPlace: drag.now == nil,
            comes: .opacity.combined(with: .offset(y: -Theme.Space.s8)),
            under: { places in
                GroupGrounds(spans: GroupGrounds.spans(shown.map { $0.isHeld ? nil : $0.item.ground }, places: places, lit: drag.now?.lit), axis: .vertical)
            },
            content: line
        )
        .background { if !shotStatic { ReorderSight(drag, axis: .vertical, rows: resting, spacing: AIWholeList.gap, isOn: isOn) } }
    }
}

/// Opens the whole list in place of the strip, and closes it again.
struct WholeListButton: View {
    @ObservedObject var list: AIList

    var body: some View {
        ScreenLookTactileButton(symbol: "list.bullet", variant: .subtle, isOpen: list.isWhole, tooltip: list.isWhole ? "Close the list" : "Whole list") {
            withAnimation(Theme.Motion.snappy) {
                list.isWhole.toggle()
                list.chooseNone()
            }
        }
    }
}

/// Where the dragged one will land.
struct KeptPlace: View {
    let cornerRadius: CGFloat
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(look.colour(look.rows(ReorderLook.self).place, scheme: scheme))
            .accessibilityHidden(true)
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

/// One line: an AI, a group, the end of one, or a group that isn't there yet.
private struct AILine: View {
    let line: AILineLook
    let list: AIList
    var isInTheAir = false
    var onGoToRoom: ((RoomSummary) -> Void)?
    let onPress: () -> Void
    var onMessage: (([ActorSeen]) -> Void)?
    var onRename: ((ActorSeen) -> Void)?
    @ViewState private var hovered = false

    var body: some View {
        switch line.item {
        case .end: Color.clear.frame(height: 0)
        case .offer(let ready): OfferLine(ready: ready, isLit: line.isLit, hovered: hovered) { list.putAway(ready.id) }.onHover { hovered = $0 }
        case .ai(_, let actor, let row): whole(row, name: actor.name) { ofAI(actor, row) }
        case .group(let group): whole(group.row, name: list.name(of: group.row)) { ofGroup(group) }
        }
    }

    private func whole(_ row: ListRow, name: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: Theme.Space.s8, content: content)
            .padding(.leading, Theme.Space.s6)
            .padding(.trailing, Theme.Space.s8)
            .frame(height: AIWholeList.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { ground }
            .contentShape(Rectangle())
            .onTapGesture(perform: onPress)
            .overlay(alignment: .trailing) { if hovered, !line.isNaming { more(row, name).padding(.trailing, Theme.Space.s8) } }
            .padding(.leading, CGFloat(line.depth) * AIWholeList.indent)
            .onHover { hovered = $0 }
            .contextMenu { menu(row) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(name)
            .accessibilityAddTraits(line.isChosen ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, onPress)
            .accessibilityActions { AIListActions(list: list, row: row) }
    }

    private func more(_ row: ListRow, _ name: String) -> some View {
        MoreButton(name: name) { menu(row) }
    }

    @ViewBuilder
    private func menu(_ row: ListRow) -> some View {
        AIListMenu(list, row, groups: line.choices)
        if case .ai(_, let actor, _) = line.item {
            if let onRename { Button { onRename(actor) } label: { Label("Rename…", systemImage: "pencil") } }
            if let onMessage { Button { onMessage([actor]) } label: { Label("Message \(ActiveActors.shortName(for: actor.name))…", systemImage: "bubble.left") } }
        }
    }

    @ViewBuilder private var ground: some View {
        // The whole ground of an open group lights up, so its line doesn't.
        if line.isLit, line.item.ground == nil { GroupGround(tint: litTint, isLit: true, cornerRadius: Theme.Radius.button) } else if line.isChosen || isInTheAir {
            GlassSurfaceBackground(elevated: true, cornerRadius: Theme.Radius.button)
        } else if hovered { GlassSurfaceBackground(hovered: true, cornerRadius: Theme.Radius.button) } else if case .group(let group) = line.item, !group.isOpen {
            GroupGround(tint: group.tint, cornerRadius: Theme.Radius.button)
        }
    }

    private var litTint: Color? {
        if case .group(let group) = line.item { return group.tint }
        return list.nextColour.map { Theme.color(hex: $0) }
    }

    // MARK: An AI

    @ViewBuilder
    private func ofAI(_ actor: ActorSeen, _ row: ListRow) -> some View {
        let brands = ActiveActors.harnessAndModel(for: actor)
        ActorIdentityStack(actorId: line.faces.first ?? actor.id, size: 24, status: ActiveActors.status(for: actor, needsAttention: line.needs), showsLogos: false)
        Text(ActiveActors.shortName(for: actor.name))
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(P.ink)
            .lineLimit(1)
            .layoutPriority(2)
        if row.isPinned { PinMark() }
        Text(ActiveActors.cleanedSessionTitle(for: actor) ?? "")
            .font(Theme.Typography.callout)
            .foregroundStyle(P.ink2)
            .lineLimit(1)
        Spacer(minLength: Theme.Space.s8)
        Group {
            if let doing = actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines), !doing.isEmpty {
                Text(doing).foregroundStyle(P.landed).lineLimit(1).frame(maxWidth: 130, alignment: .trailing)
            }
            if let room = line.room { RoomLink(name: room.name) { onGoToRoom?(room) }.frame(maxWidth: 90) }
            if let app = brands.harness { ProviderLogoView(provider: app, size: 16) }
        }
        .font(Theme.Typography.caption)
        .opacity(hovered && !isInTheAir ? 0 : 1)
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: A group

    @ViewBuilder
    private func ofGroup(_ group: GroupInside) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(P.ink3)
            .rotationEffect(.degrees(group.isOpen ? 90 : 0))
            .frame(width: 24)
        if let icon = group.row.icon { GroupSign(icon: icon, tint: group.tint, size: 15) }
        name(group)
        if group.row.isPinned { PinMark() }
        if group.row.starter == nil {
            Text("\(group.members.count)")
                .font(Theme.Typography.mono)
                .foregroundStyle(P.ink2)
        }
        if group.needs, !group.isOpen { NeedsDot() }
        Spacer(minLength: Theme.Space.s8)
        if !group.isOpen { someFaces.opacity(hovered && !isInTheAir ? 0 : 1) }
    }

    @ViewBuilder
    private func name(_ group: GroupInside) -> some View {
        Group {
            if line.isNaming { GroupNameField(list, id: group.row.id, name: list.name(of: group.row)) } else {
                Text(list.name(of: group.row)).lineLimit(1)
            }
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(P.ink)
    }

    private var someFaces: some View {
        HStack(spacing: -7) {
            ForEach(Array(line.faces.enumerated()), id: \.offset) { _, face in
                ActorIdentityStack(actorId: face, size: 20, showsLogos: false)
            }
        }
    }
}

/// A ready-made group, faint until something is held over it.
private struct OfferLine: View {
    let ready: ReadyMadeGroup
    let isLit: Bool
    let hovered: Bool
    let putAway: () -> Void

    var body: some View {
        let tint = ready.colour.map { Theme.color(hex: $0) }
        HStack(spacing: Theme.Space.s8) {
            if let icon = ready.icon { GroupSign(icon: icon, tint: tint, size: 16).frame(width: 24) }
            Text(ready.name)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(P.ink)
            Text(ready.says ?? "")
                .font(Theme.Typography.callout)
                .foregroundStyle(P.ink2)
                .lineLimit(1)
            Spacer(minLength: Theme.Space.s8)
            if hovered {
                ScreenLookTactileButton(symbol: "xmark", variant: .subtle, tooltip: "Put away", action: putAway)
            }
        }
        .padding(.leading, Theme.Space.s6)
        .padding(.trailing, Theme.Space.s4)
        .frame(height: AIWholeList.rowHeight)
        .background {
            GroupGround(tint: tint, isLit: isLit, hovered: hovered, cornerRadius: Theme.Radius.button)
        }
        // Faint until somebody comes near: it isn't there yet.
        .opacity(isLit || hovered ? 1 : 0.55)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ready.name)
        .accessibilityAction(named: "Put away", putAway)
    }
}
