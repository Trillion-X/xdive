import AppKit
import ScreenLookMacChrome
import XdiveCore

/// Everything you can do with cursors besides writing to one: the menu of a right click, and the list behind the number of the
/// others. A size, a part or a motion you only move over shows itself on the cursor at once, and is gone when you move on.
@MainActor
final class CursorMenu: NSMenu, NSMenuDelegate {
    private let cursors: LiveCursors
    private let settings: CursorSettings
    private static let laid = "menu"

    private init(_ cursors: LiveCursors) {
        self.cursors = cursors
        settings = cursors.settings
        super.init(title: "")
        autoenablesItems = false
        delegate = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("made in code only") }

    // MARK: One cursor

    static func of(_ cursor: LiveCursor, in cursors: LiveCursors) -> CursorMenu {
        let menu = CursorMenu(cursors), name = cursor.name
        cursors.menuOf = cursor.id
        menu.add("Write to \(name)", "square.and.pencil") { cursors.onTouch?(cursor, .write) }
        menu.addItem(.separator())
        menu.add("Hide \(name)", "eye.slash") {
            cursors.change("\(name) is hidden", at: cursor) { $0.change(cursor.key) { $0.show = CursorSettings.Show.none } }
        }
        menu.add("Hide more", "person.2.slash", menu.hideMore(cursor))
        menu.add("Character…", "face.smiling") { cursors.onTouch?(cursor, .character) }
        menu.add("Size", "arrow.up.left.and.arrow.down.right", menu.sizes(cursor))
        menu.add("Show", "eye", menu.parts(cursor))
        menu.add("Motions", "figure.wave", menu.motions(cursor))
        if let its = cursors.things?.of(cursor.actor) {
            let things = CursorMenu(cursors)
            for item in cursors.things?.menu(its, at: cursor) ?? [] { things.add(item.title, item.symbol, item.choose) }
            menu.add("What \(name) put here", "scribble.variable", things)
        }
        menu.add("Everyone like \(name)", "person.2") {
            // Also those who had their own size, parts and motions.
            let like = CursorSettings.Choice(parts: cursor.parts, size: cursor.size, moves: cursors.settings.now(for: cursors.names(of: cursor)).moves)
            cursors.change("Everyone looks like \(name)", at: cursor) {
                $0.choose(like, forget: .init(moves: cursors.usual.moves), for: [CursorSettings.everybody])
            }
        }
        if menu.settings.choices[cursor.key]?.place != nil {
            menu.add("Let \(name) move again", "arrow.uturn.backward") { cursors.settings.change(cursor.key) { $0.place = nil } }
        }
        menu.addShowAgain(at: cursor)
        menu.addItem(.separator())
        menu.addEverybody()
        menu.add("Everything about \(name)…", "info.circle") { cursors.onTouch?(cursor, .everything) }
        return menu
    }

    private func hideMore(_ cursor: LiveCursor) -> NSMenu {
        let more = CursorMenu(cursors), me = cursor.key, all = CursorSettings.everybody, name = cursor.name
        func hide(_ title: String, _ words: String, _ change: @escaping (CursorSettings) -> Void) {
            more.add(title) { [cursors] in cursors.change(words, at: cursor, change) }
        }
        hide("Everyone but \(name)", "Only \(name) is here") { $0.show([all: .none, me: .all]) }
        if let app = cursor.app {
            hide("Everyone in \(app)", "Everyone in \(app) is hidden") { $0.change(CursorSettings.app(app)) { $0.show = CursorSettings.Show.none } }
        }
        hide("Everyone, until they need you", "Hidden until they need you") { $0.show([all: .needsMe]) }
        hide("Everyone", "Everyone is hidden") { $0.show([all: .none]) }
        return more
    }

    private func sizes(_ cursor: LiveCursor) -> NSMenu {
        let sizes = CursorMenu(cursors), me = cursor.key
        for choice in cursors.look.sizes.choices {
            sizes.add(choice.name, isOn: abs(cursor.size - choice.size) < 0.05, try: [me: .init(size: choice.size)]) { [settings] in
                settings.change(me) { $0.size = choice.size }
            }
        }
        return sizes
    }

    private static let partNames: [(part: CursorSettings.Part, name: String)] = [
        (.arrow, "Its arrow"), (.face, "Its face"), (.name, "Its name"), (.news, "What it does, when that changes"),
        (.words, "What it does, all the time"), (.past, "What it did before"),
    ]

    private func parts(_ cursor: LiveCursor) -> NSMenu {
        let parts = CursorMenu(cursors), me = cursor.key, now = cursor.parts
        for (part, name) in Self.partNames {
            let next = now.symmetricDifference([part])
            // Something of it is always there. To have nothing, hide it.
            let isLast = next.isDisjoint(with: [.arrow, .face, .name])
            let item = parts.add(name, isOn: now.contains(part), try: [me: .init(parts: next)]) { [settings] in settings.change(me) { $0.parts = next } }
            item.isEnabled = !isLast
        }
        return parts
    }

    private func motions(_ cursor: LiveCursor) -> NSMenu {
        let whens = CursorMenu(cursors), me = cursor.key, names = cursors.names(of: cursor), rows = MacLook.current.rows(MotionsLook.self).rows
        let every = rows.filter { $0.value.for == "do" }.sorted { $0.value.words < $1.value.words }
        for (what, move) in cursors.look.moves.filter({ $0.value.when != nil }).sorted(by: { $0.value.when! < $1.value.when! }) {
            let choices = CursorMenu(cursors), chosen = settings.motion(for: what, who: names)
            let choose = { [settings] (motion: String?) in
                settings.change(me) {
                    var moves = $0.moves ?? [:]
                    moves[what] = motion
                    $0.moves = moves.nonEmpty
                }
            }
            let play = { [cursors] (motion: String?) in { if let motion { cursors.play(motion, on: me, as: what) } } }
            choices.add("As usual", isOn: chosen == nil, preview: play(move.move)) { choose(nil) }
            choices.add("Nothing", isOn: chosen == LiveCursors.noMotion) { choose(LiveCursors.noMotion) }
            choices.addItem(.separator())
            for (motion, row) in every { choices.add(row.words, isOn: chosen == motion, preview: play(motion)) { choose(motion) } }
            whens.add(move.when!, nil, choices)
        }
        return whens
    }

    // MARK: The others

    /// Everybody at work who has no cursor on the screen now. Choose one, and it comes to you.
    static func ofOthers(in cursors: LiveCursors) -> CursorMenu {
        let menu = CursorMenu(cursors), others = cursors.others()
        for one in others where !one.isHidden { menu.add(one.title) { cursors.call(one.id) } }
        let hidden = others.filter(\.isHidden)
        if !hidden.isEmpty {
            menu.addItem(.sectionHeader(title: "Hidden"))
            for one in hidden {
                menu.add(one.title) {
                    cursors.settings.change(one.actor) { $0.show = .all }
                    cursors.call(one.id)
                }
            }
        }
        let names = menu.items.count
        if cursors.settings.choices[CursorSettings.everybody]?.place != nil {
            menu.add("Everyone back to where they work", "arrow.uturn.backward") { cursors.settings.change(CursorSettings.everybody) { $0.place = nil } }
        }
        menu.addShowAgain(at: nil)
        menu.addEverybody()
        if names > 0, menu.items.count > names { menu.insertItem(.separator(), at: names) }
        return menu
    }

    // MARK: Items

    /// Steps back into the room where everybody is, and says which keys do that.
    private func addEverybody() {
        guard let see = cursors.onEverybody else { return }
        add("See everybody", "person.3") { see() }.badge = NSMenuItemBadge(string: "⌃⌥⌘")
    }

    private func addShowAgain(at cursor: LiveCursor?) {
        guard settings.choices.values.contains(where: { $0.show != nil && $0.show != .all }) else { return }
        add("Show everyone again", "eye") { [settings] in settings.show([:]) }
    }

    @discardableResult
    private func add(_ title: String, _ symbol: String? = nil, isOn: Bool = false, try choices: [String: CursorSettings.Choice]? = nil,
                     preview: (() -> Void)? = nil, _ choose: @escaping () -> Void) -> NSMenuItem {
        let item = CursorMenuItem(title, choose)
        item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        item.state = isOn ? .on : .off
        item.preview = preview ?? choices.map { choices in { [settings] in settings.lay(choices, by: Self.laid) } }
        addItem(item)
        return item
    }

    private func add(_ title: String, _ symbol: String?, _ submenu: NSMenu) {
        add(title, symbol) {}.submenu = submenu
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        settings.lift(Self.laid)
        (item as? CursorMenuItem)?.preview?()
    }

    func menuDidClose(_ menu: NSMenu) {
        settings.lift(Self.laid)
        if supermenu == nil { cursors.menuOf = nil }
    }
}

private final class CursorMenuItem: NSMenuItem {
    private let choose: () -> Void
    var preview: (() -> Void)?

    init(_ title: String, _ choose: @escaping () -> Void) {
        self.choose = choose
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("made in code only") }

    @objc private func chosen() { choose() }
}
