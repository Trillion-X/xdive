import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XdiveCore

/// Every set of pictures there is, one row each, for giving an AI the face the person likes. It unfolds inside the AI's
/// card, under its face: that face shows whichever one the pointer rests on, and keeps the one that is clicked.
public struct AvatarCharacterPicker: View {
    public static let faceSize: CGFloat = 44
    public static let listHeight: CGFloat = 268

    let actor: ActorSeen
    /// More AIs that get the same picture. "Surprise me" gives each of them one of its own.
    let others: [ActorSeen]
    let width: CGFloat
    let done: () -> Void
    @ObservedObject private var store: AvatarStyleStore
    @ViewState private var search = ""
    /// Listed when the search or the sets change, not each time the card is drawn: it can be thousands.
    @ViewState private var rows: [Row] = []
    @Environment(\.colorScheme) private var colorScheme

    public init(actor: ActorSeen, others: [ActorSeen] = [], width: CGFloat, store: AvatarStyleStore = .shared, done: @escaping () -> Void) {
        self.actor = actor
        self.others = others
        self.width = width
        self.done = done
        self._store = ObservedObject(wrappedValue: store)
    }

    /// One set as the panel lists it.
    public struct Row: Identifiable, Equatable {
        public let id: String
        public let title: String
        public let characters: [AvatarCharacter]
        /// The ones the set has a picture of. "Surprise me" picks among these.
        public let drawn: [AvatarCharacter]
    }

    /// The sets of pictures, and only what `search` asks for: a set by its name, or pictures by theirs. An emoji is
    /// found by what it is called, and any emoji typed or pasted is offered as it is.
    public static func rows(of styles: [AvatarStyleDefinition], matching search: String) -> [Row] {
        func plain(_ text: String) -> String { text.lowercased().replacingOccurrences(of: "-", with: " ") }
        let wanted = plain(search.trimmingCharacters(in: .whitespaces))
        return styles.compactMap { style in
            var names = style.packAvatarURLs.map { $0.deletingPathExtension().lastPathComponent }
            var own = Set(names)
            if style.everyEmoji {
                let pictured = names.compactMap { AvatarEmoji.named($0) }
                own = Set(pictured)
                names = pictured + AvatarEmoji.all.filter { !own.contains($0) }
            }
            let whole = wanted.isEmpty || plain(style.title).contains(wanted) || plain(style.id).contains(wanted)
            var found = whole ? names : names.filter {
                style.everyEmoji ? " \(AvatarEmoji.words($0))".contains(" \(wanted)") : plain($0).contains(wanted)
            }
            if style.everyEmoji {
                let typed = search.map { String($0) }.filter { AvatarEmoji.isOne($0) }
                found = typed + found.filter { !typed.contains($0) }
            }
            guard !found.isEmpty else { return nil }
            func characters(_ names: [String]) -> [AvatarCharacter] { names.map { AvatarCharacter(set: style.id, name: $0) } }
            return Row(id: style.id, title: style.title, characters: characters(found), drawn: characters(found.filter { own.contains($0) }))
        }
    }

    public var body: some View {
        // The card's row is from when it opened. The store hears of every new list.
        let worn: AvatarCharacter? = store.characters[actor.id.lowercased()]
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            searchField
            list(worn: worn)
            actions(worn: worn)
        }
        .frame(width: width)
        .onChange(of: search, initial: true) { listAgain() }
        .onChange(of: store.availableStyles) { listAgain() }
        .onDisappear { store.tryOn(nil, for: actor) }
    }

    private func listAgain() {
        rows = Self.rows(of: store.availableStyles, matching: search)
    }

    private var searchField: some View {
        HStack(spacing: Theme.Space.s6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.Palette.ink3)
                .accessibilityHidden(true)
            TextField("Search", text: $search)
                .textFieldStyle(.plain)
                .font(Theme.Typography.callout)
                .foregroundStyle(Theme.Palette.ink)
        }
        .padding(.horizontal, Theme.Space.s8)
        .frame(height: ScreenLookControlMetrics.height)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).fill(Theme.Palette.glassWell))
    }

    private func list(worn: AvatarCharacter?) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: Theme.Space.s8) {
                ForEach(rows) { row in line(row, worn: worn) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 120, idealHeight: Self.listHeight, maxHeight: Self.listHeight)
    }

    /// One set: its name, and its faces beside each other.
    private func line(_ row: Row, worn: AvatarCharacter?) -> some View {
        let definition = store.registry.definition(for: AvatarStylePreference(rawValue: row.id))
        return VStack(alignment: .leading, spacing: Theme.Space.s4) {
            Text(row.title)
                .font(Theme.Typography.caption.weight(.semibold))
                .foregroundStyle(Theme.Palette.ink2)
                .lineLimit(1)
            ScrollView(.horizontal) {
                LazyHStack(spacing: Theme.Space.s4) {
                    ForEach(row.characters, id: \.self) { face($0, of: definition, chosen: $0 == worn) }
                }
            }
            .scrollIndicators(.never)
            .frame(height: Self.faceSize + 4)
        }
    }

    private func actions(worn: AvatarCharacter?) -> some View {
        HStack(spacing: Theme.Space.s6) {
            ScreenLookTactileButton(title: "Surprise me", symbol: "dice", variant: .subtle) { surprise(besides: worn) }
            ScreenLookTactileButton(title: "Your picture", symbol: "photo", variant: .subtle) { askForTheirOwn() }
            Spacer(minLength: 0)
            if let worn { send(store.itemToPassOn(worn)) }
        }
    }

    public static let mayNotBeShared = "Its maker hasn’t said yes to sharing it."

    /// A chosen face can be sent on. One that can't has a dead button, which says why.
    private func send(_ item: Any?) -> some View {
        ScreenLookTactileButton(symbol: "square.and.arrow.up", variant: .subtle) {
            if let item { store.passOn(item) }
        }
        .disabled(item == nil)
        .iconTooltip(item == nil ? Self.mayNotBeShared : "Send to a friend")
    }

    private func surprise(besides worn: AvatarCharacter?) {
        // A set first, so a set of thousands doesn't win every time.
        let pools: [[AvatarCharacter]] = rows.map { $0.drawn.isEmpty ? $0.characters : $0.drawn }
        for one in [actor] + others {
            if let picked = pools.randomElement()?.filter({ $0 != worn }).randomElement() { store.choose(picked, for: one) }
        }
    }

    private func askForTheirOwn() {
        // The answer comes after the card may have closed, so it holds on to what it needs.
        let (store, all) = (store, [actor] + others)
        store.askForPicture { file in
            if let added = store.addOwnPicture(file) { all.forEach { store.choose(added, for: $0) } }
        }
        done()
    }

    /// Drawn by what draws it on the AI, so a face in the list is the face it gets. The chosen one has a ring, and a
    /// click on it takes it back.
    @ViewBuilder
    private func face(_ character: AvatarCharacter, of definition: AvatarStyleDefinition, chosen: Bool) -> some View {
        let isDark = colorScheme == .dark
        Canvas { context, size in
            ImagePackAvatarRenderer.drawImagePackPortrait(
                in: &context, size: size, actorId: character.name, definition: definition, isDark: isDark,
                look: .zero, blink: 0, mouthOpen: 0, speaking: false
            )
        }
        .frame(width: Self.faceSize, height: Self.faceSize)
        .padding(2)
        .overlay { if chosen { Circle().strokeBorder(Theme.Palette.canopy, lineWidth: 2) } }
        .contentShape(Circle())
        .onHover { inside in
            if inside { store.tryOn(character, for: actor) } else { store.stopTrying(character) }
        }
        .onTapGesture { pick(character, chosen: chosen) }
        .accessibilityElement()
        .accessibilityLabel(character.name.replacingOccurrences(of: "-", with: " "))
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { pick(character, chosen: chosen) }
    }

    private func pick(_ character: AvatarCharacter, chosen: Bool) {
        ([actor] + others).forEach { store.choose(chosen ? nil : character, for: $0) }
        done()
    }
}

/// The Mac's own window for choosing a picture file, above the card that asked for it.
@MainActor func askThePersonForAPicture(_ answer: @escaping (URL) -> Void) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 3)
    NSApp.activate()
    panel.begin { response in
        if response == .OK, let file = panel.url { MainActor.assumeIsolated { answer(file) } }
    }
}

/// The Mac's own share menu, where the pointer is.
@MainActor func showTheMacsShareMenu(_ item: Any) {
    guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.frame.contains(NSEvent.mouseLocation) }),
          let view = window.contentView else { return }
    let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    NSSharingServicePicker(items: [item]).show(relativeTo: CGRect(origin: point, size: CGSize(width: 1, height: 1)), of: view,
                                               preferredEdge: .minY)
}
