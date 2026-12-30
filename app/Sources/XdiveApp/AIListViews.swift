import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// What belongs to the list of the person's AIs beside its rows: the menus of a right click, the search, and the line that
// says what was done. The rows are in `AIRooms.swift` and `AIRoomsRow.swift`.

/// What can be done with an AI, or with everybody who was picked when it is one of them. The groups come first: a check mark
/// says where it is, and one press puts it there or takes it out.
struct AIMenu: View {
    let list: AIList
    let ai: AIInList
    let groups: [GroupChoice]
    let hands: AIHands

    private var ids: [String] { list.goingAlong(with: ai.id) }
    private var keys: [String] { list.picked.contains(ai.key) ? list.picked : [ai.key] }

    var body: some View {
        ForEach(groups) { group in
            Toggle(group.name, isOn: Binding(get: { list.are(ids, in: group.id) }, set: { list.put(ids, in: group.id, $0) }))
        }
        newGroup
        let others = groups.filter { !ai.groups.contains($0.id) }
        if !ai.groups.isEmpty, !others.isEmpty {
            Menu {
                ForEach(others) { group in Button(group.name) { for id in ids { list.also(id, in: group.id) } } }
            } label: {
                Label("Also in", systemImage: "plus.square.on.square")
            }
        }
        if let back = list.wayBack(ai.id) {
            Button { list.goBack(ids, to: back.id) } label: { Label("Back to \(back.name)", systemImage: "arrow.uturn.backward") }
        }
        Divider()
        there
        Divider()
        itself
    }

    @ViewBuilder private var newGroup: some View {
        let offers = list.offers
        if offers.isEmpty { Button { list.group(ids) } label: { Label("New group…", systemImage: "folder.badge.plus") } } else {
            Menu {
                Button("New group…") { list.group(ids) }
                Divider()
                ForEach(offers) { ready in Button(ready.name) { list.use(ready.id, for: ids) } }
            } label: {
                Label("New group", systemImage: "folder.badge.plus")
            }
        }
    }

    /// Where it works, and the call.
    @ViewBuilder private var there: some View {
        if let openIn = hands.openIn { Button { openIn(ai.actor) } label: { Label("Open in…", systemImage: "arrow.up.forward.app") } }
        if let view = hands.viewSurface { Button { view(ai.actor) } label: { Label("View live surface", systemImage: "rectangle.inset.filled.on.rectangle") } }
        if let viewAll = hands.viewAllSurfaces { Button(action: viewAll) { Label("View all surfaces", systemImage: "square.grid.2x2") } }
        if let drop = hands.dropNote { Button { drop(ai.actor) } label: { Label("Drop note…", systemImage: "tray.and.arrow.down") } }
        if !ai.canBeTakenOut, let invite = hands.invite { Button { invite(ai.actor) } label: { Label("Invite to call", systemImage: "person.badge.plus") } }
        if ai.canBeTakenOut, let leave = hands.leave { Button(role: .destructive) { leave(ai.actor) } label: { Label("Kick from call", systemImage: "phone.down") } }
    }

    @ViewBuilder private var itself: some View {
        PinButton(list: list, isPinned: ai.isPinned) { ids }
        Button { list.fitting = .character(keys) } label: { Label("Character…", systemImage: "theatermasks") }
        if let rename = hands.rename { Button { rename(ai.actor) } label: { Label("Rename…", systemImage: "pencil") } }
        if let setRole = hands.setRole { Button { setRole(ai.actor) } label: { Label("Set role…", systemImage: "tag") } }
        if let clearRole = hands.clearRole, ai.actor.ephemeralRole?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            Button { clearRole(ai.actor) } label: { Label("Clear role", systemImage: "tag.slash") }
        }
        StepButtons(list: list, id: ai.id)
    }
}

/// What can be done with a group.
struct AIGroupMenu: View {
    let list: AIList
    let group: AIGroupHere
    /// The ones it can go into.
    let groups: [GroupChoice]

    var body: some View {
        let id = group.id
        Button { list.naming = id } label: { Label("Rename…", systemImage: "pencil") }
        Button { list.fitting = .look(id) } label: { Label("Color and icon…", systemImage: "paintpalette") }
        Toggle("Open to new AIs", isOn: Binding(get: { !group.row.isClosed }, set: { list.close(id, !$0) }))
        Divider()
        PinButton(list: list, isPinned: group.row.isPinned) { [id] }
        StepButtons(list: list, id: id)
        if !groups.isEmpty {
            Menu {
                ForEach(groups) { other in Button(other.name) { list.dropped([id], at: .into(other.id)) } }
            } label: {
                Label("Move to group", systemImage: "folder")
            }
        }
        if group.row.parent != nil { Button { list.takeOut([id]) } label: { Label("Take out of the group", systemImage: "arrow.up.forward.square") } }
        Divider()
        Button { list.takeApart(id) } label: { Label("Take the group apart", systemImage: "square.on.square.dashed") }
    }
}

private struct PinButton: View {
    let list: AIList
    let isPinned: Bool
    let ids: () -> [String]

    var body: some View {
        Button { list.pin(ids(), !isPinned) } label: { Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") }
    }
}

private struct StepButtons: View {
    let list: AIList
    let id: String

    var body: some View {
        Button { list.step(id, by: -1) } label: { Label("Move up", systemImage: "arrow.up") }
        Button { list.step(id, by: 1) } label: { Label("Move down", systemImage: "arrow.down") }
    }
}

/// What a drag does, for VoiceOver, which reads actions one by one and has no submenus.
struct AIListActions: View {
    let list: AIList
    let id: String
    let isPinned: Bool
    let isInside: Bool

    var body: some View {
        Button("Move up") { list.step(id, by: -1) }
        Button("Move down") { list.step(id, by: 1) }
        Button("Move into the group above") { if let group = list.groupAbove(id) { list.move([id], to: .into(group)) } }
        if isInside { Button("Take out of the group") { list.takeOut([id]) } }
        Button(isPinned ? "Unpin" : "Pin") { list.pin([id], !isPinned) }
    }
}

/// The magnifier, and the full-width field it turns into. ⌘F opens it, Escape closes it, Return takes the first one found.
struct AISearch: View {
    @ObservedObject var list: AIList
    @FocusState private var isTyping: Bool
    @Environment(\.popoverShotStatic) private var shotStatic

    private static let says = "Find an AI, room, or task"

    var body: some View {
        if let search = list.search {
            ScreenLookSearchField(
                prompt: Self.says,
                // The field says goodbye with an empty word, which must not open the search again.
                text: Binding(get: { search }, set: { if list.search != nil { list.search = $0 } }),
                isStatic: shotStatic, height: ScreenLookControlMetrics.height, isTyping: $isTyping,
                onSubmit: { list.takeFirst() },
                onClose: {
                    if !search.isEmpty {
                        list.search = ""
                        focusField()
                    } else {
                        look(for: nil)
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .onAppear { focusField() }
            .onKeyPress(.escape) {
                look(for: nil)
                return .handled
            }
            .transition(.opacity)
        } else {
            ScreenLookTactileButton(symbol: "magnifyingglass", variant: .subtle, accessibilityLabelText: "Find an AI") {
                look(for: "")
            }
            .keyboardShortcut("f")
            .xdiveTooltip("Find an AI", shortcut: "⌘F")
        }
    }

    private func focusField() {
        guard !shotStatic else { return }
        if let panel = NSApp.windows.first(where: { $0 is PopoverPanel && $0.isVisible }) {
            NSApp.activate(ignoringOtherApps: false)
            panel.makeKey()
        }
        DispatchQueue.main.async {
            isTyping = true
        }
    }

    private func look(for words: String?) {
        withAnimation(Theme.Motion.reduce ? nil : Theme.Motion.snappy) { list.search = words }
        if words != nil { focusField() }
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

/// Under the list: what letting go will do while somebody drags, then what was done, with the way back. It goes when the menu
/// closes or something else is done.
struct AIListLine: View {
    @ObservedObject private var list: AIList
    @ObservedObject private var names: ReorderDrag<String>
    @ObservedObject private var lines: ReorderDrag<String>

    init(_ list: AIList) {
        self.list = list
        names = list.names
        lines = list.lines
    }

    var body: some View {
        let landing = list.landing
        if let says = landing ?? list.lastStep?.says {
            HStack(spacing: Theme.Space.s8) {
                Text(says)
                    .font(Theme.Typography.callout)
                    .foregroundStyle(P.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                // It keeps its room while something is dragged, so nothing jumps when it is let go.
                ScreenLookTactileButton(title: "Undo", symbol: "arrow.uturn.backward", variant: .secondary) { list.undoLastStep() }
                    .xdiveTooltip("Undo", shortcut: "⌘Z")
                    .opacity(landing == nil ? 1 : 0)
                    .disabled(landing != nil)
                    .accessibilityHidden(landing != nil)
            }
            .accessibilityElement(children: .contain)
            .transition(.opacity)
        } else if let unsortedSays = list.unsortedLine {
            let unsortedID = list.unsortedID
            let isOpen = unsortedID != nil && list.inside == unsortedID
            HStack(spacing: Theme.Space.s8) {
                Image(systemName: "tray")
                    .font(Theme.Typography.callout)
                    .foregroundStyle(P.ink2)
                    .accessibilityHidden(true)
                Text(unsortedSays)
                    .font(Theme.Typography.callout)
                    .foregroundStyle(P.ink2)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let unsortedID {
                    ScreenLookTactileButton(
                        title: isOpen ? "Back" : "Show",
                        symbol: isOpen ? "chevron.left" : "tray",
                        variant: .secondary
                    ) {
                        list.press(group: unsortedID)
                    }
                    .accessibilityLabel(isOpen ? "Back" : "Show chats that aren't sorted yet")
                }
            }
            .accessibilityElement(children: .contain)
            .transition(.opacity)
        }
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
